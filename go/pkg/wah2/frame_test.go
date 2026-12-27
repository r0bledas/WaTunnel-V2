package wah2

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"os"
	"testing"
	"time"
)

func TestRoundTripAndDictCompression(t *testing.T) {
	secret := []byte("unit-test-hmac-secret")
	c, err := NewCodec(secret, DefaultDictBytes)
	if err != nil {
		t.Fatalf("NewCodec: %v", err)
	}
	defer c.Close()

	reqJSON := []byte(`{"m":"GET","u":"https://api.github.com/repos/r0bledas/WaTunnel-V2","h":{"Host":"api.github.com","Accept":"application/json","Accept-Encoding":"gzip, deflate, br","Connection":"keep-alive","User-Agent":"WaTunnel-V2/2.0"}}`)
	orig := Frame{
		Type:     TypeHTTPReq,
		Flags:    FlagUrgent,
		StreamID: 42,
		Seq:      7,
		Ack:      6,
		Payload:  reqJSON,
	}
	wire := c.Encode(orig, true)
	if len(wire) >= len(reqJSON) {
		t.Fatalf("expected compressed wire (%d) < raw (%d)", len(wire), len(reqJSON))
	}

	kind, txt, _ := PackTransport(wire)
	if kind != "text" || len(txt) > 4096 {
		t.Fatalf("unexpected transport tier: kind=%s len=%d", kind, len(txt))
	}
	wire2, err := UnpackInlineText(txt)
	if err != nil {
		t.Fatalf("UnpackInlineText: %v", err)
	}
	got, err := c.Decode(wire2)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if got.Type != orig.Type || got.StreamID != orig.StreamID || got.Seq != orig.Seq || got.Ack != orig.Ack || !bytes.Equal(got.Payload, orig.Payload) {
		t.Fatalf("roundtrip mismatch: got=%+v orig=%+v", got, orig)
	}
}

func TestInvalidHMACRejected(t *testing.T) {
	c1, _ := NewCodec([]byte("secret-a"), DefaultDictBytes)
	c2, _ := NewCodec([]byte("secret-b"), DefaultDictBytes)
	defer c1.Close()
	defer c2.Close()

	wire := c1.Encode(Frame{Type: TypeData, StreamID: 1, Payload: []byte("hello world")}, true)
	if _, err := c2.Decode(wire); err == nil {
		t.Fatal("expected HMAC error, got nil")
	}
}

func TestIncompressibleJPEGSKipsZstd(t *testing.T) {
	c, _ := NewCodec(nil, DefaultDictBytes)
	defer c.Close()

	jpg := make([]byte, 4096)
	copy(jpg, []byte{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F'})
	for i := 10; i < len(jpg); i++ {
		jpg[i] = byte((i*73 + 19) & 0xff)
	}
	wire := c.Encode(Frame{Type: TypeData, StreamID: 9, Payload: jpg}, true)
	if wire[2]&FlagZstd != 0 {
		t.Fatalf("expected FlagZstd cleared for JPEG, got flags=0x%x", wire[2])
	}
	kind, _, doc := PackTransport(wire)
	if kind != "doc" || len(doc) != len(wire) {
		t.Fatalf("expected doc CDN tier for 4KB JPEG, got kind=%s", kind)
	}
}

func TestBatchRoundTrip(t *testing.T) {
	c, _ := NewCodec([]byte("batch-key"), DefaultDictBytes)
	defer c.Close()

	subs := []Frame{
		{Type: TypeHTTPReq, StreamID: 1, Seq: 1, Payload: []byte(`{"m":"GET","u":"https://api.example.com/a","h":{"Accept":"application/json"}}`)},
		{Type: TypeHTTPReq, StreamID: 2, Seq: 1, Payload: []byte(`{"m":"GET","u":"https://api.example.com/b","h":{"Accept":"application/json"}}`)},
		{Type: TypeCancel, StreamID: 3, Seq: 2, Payload: []byte(`{"reason":"abort"}`)},
	}
	wire, err := c.EncodeBatch(subs, 0, 10, 9, FlagFin)
	if err != nil {
		t.Fatalf("EncodeBatch: %v", err)
	}
	outer, err := c.Decode(wire)
	if err != nil {
		t.Fatalf("Decode outer: %v", err)
	}
	got, err := c.DecodeBatch(outer)
	if err != nil {
		t.Fatalf("DecodeBatch: %v", err)
	}
	if len(got) != len(subs) {
		t.Fatalf("expected %d subframes, got %d", len(subs), len(got))
	}
	for i := range subs {
		if got[i].StreamID != subs[i].StreamID || !bytes.Equal(got[i].Payload, subs[i].Payload) {
			t.Fatalf("subframe %d mismatch", i)
		}
	}
}

func TestCrossLanguageGoldenVectors(t *testing.T) {
	vecPath := os.Getenv("WAH2_VECTORS_JSON")
	if vecPath == "" {
		t.Skip("WAH2_VECTORS_JSON not set")
	}
	raw, err := os.ReadFile(vecPath)
	if err != nil {
		t.Fatalf("read vectors: %v", err)
	}
	type Vector struct {
		Name        string `json:"name"`
		Secret      string `json:"secret"`
		WireB64     string `json:"wire_b64"`
		Type        uint8  `json:"type"`
		StreamID    uint32 `json:"stream_id"`
		Seq         uint16 `json:"seq"`
		Ack         uint16 `json:"ack"`
		ExpectedB64 string `json:"expected_b64"`
		IsBatch     bool   `json:"is_batch"`
		BatchCount  int    `json:"batch_count"`
	}
	var vecs []Vector
	if err := json.Unmarshal(raw, &vecs); err != nil {
		t.Fatalf("unmarshal vectors: %v", err)
	}
	outPath := os.Getenv("WAH2_GO_OUT_JSON")
	type GoOut struct {
		Name    string `json:"name"`
		Secret  string `json:"secret"`
		WireB64 string `json:"wire_b64"`
	}
	var outs []GoOut

	for _, v := range vecs {
		c, err := NewCodec([]byte(v.Secret), DefaultDictBytes)
		if err != nil {
			t.Fatalf("%s: NewCodec: %v", v.Name, err)
		}
		wire, err := base64.StdEncoding.DecodeString(v.WireB64)
		if err != nil {
			t.Fatalf("%s: decode wire_b64: %v", v.Name, err)
		}
		f, err := c.Decode(wire)
		if err != nil {
			t.Fatalf("%s: Go failed to decode Python frame: %v", v.Name, err)
		}
		if v.IsBatch {
			subs, err := c.DecodeBatch(f)
			if err != nil || len(subs) != v.BatchCount {
				t.Fatalf("%s: batch decode mismatch err=%v len=%d want=%d", v.Name, err, len(subs), v.BatchCount)
			}
			// Re-encode in Go for Python verification
			gw, err := c.EncodeBatch(subs, f.StreamID, f.Seq, f.Ack, f.Flags)
			if err != nil {
				t.Fatalf("%s: Go EncodeBatch: %v", v.Name, err)
			}
			outs = append(outs, GoOut{Name: v.Name, Secret: v.Secret, WireB64: base64.StdEncoding.EncodeToString(gw)})
		} else {
			want, _ := base64.StdEncoding.DecodeString(v.ExpectedB64)
			if f.Type != v.Type || f.StreamID != v.StreamID || f.Seq != v.Seq || f.Ack != v.Ack || !bytes.Equal(f.Payload, want) {
				t.Fatalf("%s: decoded mismatch", v.Name)
			}
			gw := c.Encode(f, true)
			outs = append(outs, GoOut{Name: v.Name, Secret: v.Secret, WireB64: base64.StdEncoding.EncodeToString(gw)})
		}
		c.Close()
	}

	if outPath != "" {
		b, _ := json.Marshal(outs)
		if err := os.WriteFile(outPath, b, 0644); err != nil {
			t.Fatalf("write go out vectors: %v", err)
		}
	}
}

func TestCoalescerAndPacer(t *testing.T) {
	ch := make(chan []Frame, 4)
	bc := NewBatchCoalescer(20*time.Millisecond, 60*time.Millisecond, 3, func(fs []Frame) {
		ch <- fs
	})
	bc.Push(Frame{Type: TypeHTTPReq, Flags: FlagUrgent, StreamID: 1})
	bc.Push(Frame{Type: TypeHTTPReq, Flags: FlagUrgent, StreamID: 2})
	select {
	case got := <-ch:
		if len(got) != 2 {
			t.Fatalf("expected 2 coalesced frames, got %d", len(got))
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("coalescer timed out")
	}

	p := NewTokenBucketPacer(2, 20*time.Millisecond)
	stop := make(chan struct{})
	defer close(stop)
	t0 := time.Now()
	p.Wait(stop)
	p.Wait(stop)
	p.Wait(stop)
	if time.Since(t0) < 10*time.Millisecond {
		t.Fatal("expected pacer to wait on 3rd token")
	}
}
