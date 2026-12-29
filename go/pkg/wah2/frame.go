// Package wah2 implements the WAH2 binary framing protocol, embedded Zstd
// dictionary compression, HMAC-SHA256-128 integrity tags, and two-tier
// WhatsApp transport packing (inline text <= 2500 B, DocumentMessage CDN above).
//
// Byte-for-byte compatible with python/wah2.py.
package wah2

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"

	"github.com/klauspost/compress/zstd"
)

//go:embed wah2.zdict
var DefaultDictBytes []byte

const (
	Version        uint8 = 0x02
	HeaderLen            = 11
	MACLen               = 16
	InlineMaxBytes       = 2500
	InlinePrefix         = "W2:"
	DocCaption           = "W2D"

	TypeOpen    uint8 = 0x01
	TypeData    uint8 = 0x02
	TypeClose   uint8 = 0x03
	TypeBatch   uint8 = 0x04
	TypeHTTPReq uint8 = 0x05
	TypeHTTPRes uint8 = 0x06
	TypeRPCReq  uint8 = 0x07
	TypeRPCRes  uint8 = 0x08
	TypeCancel  uint8 = 0x09

	FlagZstd   uint8 = 0x01
	FlagDict   uint8 = 0x02
	FlagFin    uint8 = 0x04
	FlagUrgent uint8 = 0x08
)

var (
	ErrTooShort       = errors.New("wah2: frame too short")
	ErrBadMAC         = errors.New("wah2: invalid HMAC tag")
	ErrBadVersion     = errors.New("wah2: unsupported protocol version")
	ErrMissingDict    = errors.New("wah2: frame requires Zstd dictionary, none loaded")
	ErrBadBatch       = errors.New("wah2: malformed BATCH payload")
	ErrBadHTTPRes     = errors.New("wah2: malformed HTTP_RES payload")
	ErrBadInlineToken = errors.New("wah2: invalid inline text prefix")
)

var incompressibleMagics = [][]byte{
	{0xff, 0xd8, 0xff},
	{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'},
	[]byte("GIF87a"),
	[]byte("GIF89a"),
	{0x1f, 0x8b},
	{0x28, 0xb5, 0x2f, 0xfd},
	{'P', 'K', 0x03, 0x04},
	[]byte("BZh"),
	{0xfd, '7', 'z', 'X', 'Z', 0x00},
}

// LooksIncompressible reports whether data starts with a known compressed format or TLS record magic.
func LooksIncompressible(data []byte) bool {
	if len(data) < 8 {
		return false
	}
	// TLS record headers (ChangeCipherSpec 0x14 .. AppData 0x17, version 0x03 0x00..0x04)
	if data[0] >= 0x14 && data[0] <= 0x17 && data[1] == 0x03 && data[2] <= 0x04 {
		return true
	}
	for _, m := range incompressibleMagics {
		if bytes.HasPrefix(data, m) {
			return true
		}
	}
	if len(data) >= 12 && string(data[:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return true
	}
	if len(data) >= 12 && string(data[4:8]) == "ftyp" {
		return true
	}
	return false
}

// Frame is a decoded WAH2 protocol frame.
type Frame struct {
	Type     uint8
	Flags    uint8
	StreamID uint32
	Seq      uint16
	Ack      uint16
	Payload  []byte
}

// HTTPResMeta is the JSON metadata header of an HTTP_RES payload.
type HTTPResMeta struct {
	Status  int               `json:"s"`
	Reason  string            `json:"r,omitempty"`
	Headers map[string]string `json:"h"`
}

// HTTPReqEnvelope is the JSON payload of an HTTP_REQ frame.
type HTTPReqEnvelope struct {
	Method  string            `json:"m"`
	URL     string            `json:"u"`
	Headers map[string]string `json:"h"`
	BodyB64 string            `json:"b,omitempty"`
}

// PackHTTPRes encodes HTTP_RES as [4B meta_len][meta_json_utf8][raw_body_bytes].
func PackHTTPRes(status int, headers map[string]string, body []byte, reason string) ([]byte, error) {
	if headers == nil {
		headers = map[string]string{}
	}
	meta := HTTPResMeta{Status: status, Reason: reason, Headers: headers}
	mb, err := json.Marshal(meta)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 4+len(mb)+len(body))
	binary.BigEndian.PutUint32(out[:4], uint32(len(mb)))
	copy(out[4:], mb)
	copy(out[4+len(mb):], body)
	return out, nil
}

// UnpackHTTPRes decodes an HTTP_RES binary payload.
func UnpackHTTPRes(payload []byte) (HTTPResMeta, []byte, error) {
	var meta HTTPResMeta
	if len(payload) < 4 {
		return meta, nil, ErrBadHTTPRes
	}
	metaLen := int(binary.BigEndian.Uint32(payload[:4]))
	if metaLen < 0 || 4+metaLen > len(payload) {
		return meta, nil, ErrBadHTTPRes
	}
	if err := json.Unmarshal(payload[4:4+metaLen], &meta); err != nil {
		return meta, nil, err
	}
	body := make([]byte, len(payload)-4-metaLen)
	copy(body, payload[4+metaLen:])
	return meta, body, nil
}

// Codec encodes and decodes WAH2 frames with optional Zstd dictionary and HMAC.
type Codec struct {
	secret    []byte
	dictBytes []byte

	mu       sync.Mutex
	encPlain *zstd.Encoder
	decPlain *zstd.Decoder
	encDict  *zstd.Encoder
	decDict  *zstd.Decoder
}

// NewCodec creates a WAH2 codec. Pass DefaultDictBytes for the embedded dictionary.
func NewCodec(secret []byte, dictBytes []byte) (*Codec, error) {
	encPlain, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedDefault))
	if err != nil {
		return nil, err
	}
	decPlain, err := zstd.NewReader(nil)
	if err != nil {
		return nil, err
	}
	c := &Codec{
		secret:    append([]byte(nil), secret...),
		dictBytes: append([]byte(nil), dictBytes...),
		encPlain:  encPlain,
		decPlain:  decPlain,
	}
	if len(dictBytes) > 0 {
		encDict, err := zstd.NewWriter(nil, zstd.WithEncoderLevel(zstd.SpeedDefault), zstd.WithEncoderDict(dictBytes))
		if err != nil {
			return nil, fmt.Errorf("wah2: init dict encoder: %w", err)
		}
		decDict, err := zstd.NewReader(nil, zstd.WithDecoderDicts(dictBytes))
		if err != nil {
			return nil, fmt.Errorf("wah2: init dict decoder: %w", err)
		}
		c.encDict = encDict
		c.decDict = decDict
	}
	return c, nil
}

// Close releases underlying Zstd encoder/decoder resources.
func (c *Codec) Close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.encPlain != nil {
		_ = c.encPlain.Close()
	}
	if c.decPlain != nil {
		c.decPlain.Close()
	}
	if c.encDict != nil {
		_ = c.encDict.Close()
	}
	if c.decDict != nil {
		c.decDict.Close()
	}
}

func (c *Codec) computeMAC(body []byte) []byte {
	tag := make([]byte, MACLen)
	if len(c.secret) == 0 {
		return tag
	}
	mac := hmac.New(sha256.New, c.secret)
	mac.Write(body)
	sum := mac.Sum(nil)
	copy(tag, sum[:MACLen])
	return tag
}

// Encode serializes a Frame into WAH2 wire bytes.
func (c *Codec) Encode(f Frame, compress bool) []byte {
	flags := f.Flags & ^(FlagZstd | FlagDict)
	payload := f.Payload

	if compress && len(payload) > 0 && !LooksIncompressible(payload) {
		best := payload
		bestFlags := flags
		c.mu.Lock()
		if c.encDict != nil && len(payload) <= 65536 {
			compD := c.encDict.EncodeAll(payload, make([]byte, 0, len(payload)))
			if len(compD) < len(best) {
				best = compD
				bestFlags = flags | FlagZstd | FlagDict
			}
		}
		compP := c.encPlain.EncodeAll(payload, make([]byte, 0, len(payload)))
		c.mu.Unlock()
		if len(compP) < len(best) {
			best = compP
			bestFlags = flags | FlagZstd
		}
		payload = best
		flags = bestFlags
	}

	out := make([]byte, HeaderLen+len(payload)+MACLen)
	out[0] = Version
	out[1] = f.Type
	out[2] = flags
	binary.BigEndian.PutUint32(out[3:7], f.StreamID)
	binary.BigEndian.PutUint16(out[7:9], f.Seq)
	binary.BigEndian.PutUint16(out[9:11], f.Ack)
	copy(out[HeaderLen:], payload)
	mac := c.computeMAC(out[:HeaderLen+len(payload)])
	copy(out[HeaderLen+len(payload):], mac)
	return out
}

// Decode verifies HMAC and deserializes a WAH2 wire frame.
func (c *Codec) Decode(wire []byte) (Frame, error) {
	var f Frame
	if len(wire) < HeaderLen+MACLen {
		return f, ErrTooShort
	}
	body := wire[:len(wire)-MACLen]
	tag := wire[len(wire)-MACLen:]
	if !hmac.Equal(tag, c.computeMAC(body)) {
		return f, ErrBadMAC
	}
	if body[0] != Version {
		return f, fmt.Errorf("%w: %d", ErrBadVersion, body[0])
	}
	ftype := body[1]
	flags := body[2]
	sid := binary.BigEndian.Uint32(body[3:7])
	seq := binary.BigEndian.Uint16(body[7:9])
	ack := binary.BigEndian.Uint16(body[9:11])

	payload := body[HeaderLen:]
	if flags&FlagZstd != 0 {
		var err error
		c.mu.Lock()
		if flags&FlagDict != 0 {
			if c.decDict == nil {
				c.mu.Unlock()
				return f, ErrMissingDict
			}
			payload, err = c.decDict.DecodeAll(payload, nil)
		} else {
			payload, err = c.decPlain.DecodeAll(payload, nil)
		}
		c.mu.Unlock()
		if err != nil {
			return f, fmt.Errorf("wah2: zstd decode: %w", err)
		}
	} else {
		cp := make([]byte, len(payload))
		copy(cp, payload)
		payload = cp
	}

	return Frame{
		Type:     ftype,
		Flags:    flags & ^(FlagZstd | FlagDict),
		StreamID: sid,
		Seq:      seq,
		Ack:      ack,
		Payload:  payload,
	}, nil
}

// EncodeBatch packs multiple subframes into a single compressed BATCH frame.
func (c *Codec) EncodeBatch(frames []Frame, streamID uint32, seq, ack uint16, flags uint8) ([]byte, error) {
	if len(frames) > 0xFFFF {
		return nil, ErrBadBatch
	}
	var buf bytes.Buffer
	var hdr2 [2]byte
	binary.BigEndian.PutUint16(hdr2[:], uint16(len(frames)))
	buf.Write(hdr2[:])
	var len4 [4]byte
	allIncompressible := true
	for _, sub := range frames {
		subComp := !(sub.Type == TypeData && LooksIncompressible(sub.Payload))
		if subComp {
			allIncompressible = false
		}
		sw := c.Encode(sub, subComp)
		binary.BigEndian.PutUint32(len4[:], uint32(len(sw)))
		buf.Write(len4[:])
		buf.Write(sw)
	}
	outer := Frame{
		Type:     TypeBatch,
		Flags:    flags,
		StreamID: streamID,
		Seq:      seq,
		Ack:      ack,
		Payload:  buf.Bytes(),
	}
	return c.Encode(outer, !allIncompressible), nil
}

// DecodeBatch expands a BATCH frame (or returns a single-element slice for non-batch frames).
func (c *Codec) DecodeBatch(batch Frame) ([]Frame, error) {
	if batch.Type != TypeBatch {
		return []Frame{batch}, nil
	}
	data := batch.Payload
	if len(data) < 2 {
		return nil, ErrBadBatch
	}
	count := int(binary.BigEndian.Uint16(data[:2]))
	pos := 2
	out := make([]Frame, 0, count)
	for i := 0; i < count; i++ {
		if pos+4 > len(data) {
			return nil, ErrBadBatch
		}
		subLen := int(binary.BigEndian.Uint32(data[pos : pos+4]))
		pos += 4
		if subLen < 0 || pos+subLen > len(data) {
			return nil, ErrBadBatch
		}
		sub, err := c.Decode(data[pos : pos+subLen])
		if err != nil {
			return nil, err
		}
		pos += subLen
		out = append(out, sub)
	}
	return out, nil
}

// PackTransport selects inline text tier ("W2:<b64url>") or raw binary DocumentMessage tier.
func PackTransport(wire []byte) (kind string, text string, doc []byte) {
	if len(wire) <= InlineMaxBytes {
		return "text", InlinePrefix + base64.RawURLEncoding.EncodeToString(wire), nil
	}
	return "doc", "", wire
}

// UnpackInlineText decodes a "W2:<b64url>" inline message back into wire bytes.
func UnpackInlineText(text string) ([]byte, error) {
	if !strings.HasPrefix(text, InlinePrefix) {
		return nil, ErrBadInlineToken
	}
	b64 := strings.TrimSpace(text[len(InlinePrefix):])
	return base64.RawURLEncoding.DecodeString(b64)
}
