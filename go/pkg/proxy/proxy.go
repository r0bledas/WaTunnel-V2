package proxy

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/r0bledas/WaTunnel-V2/go/pkg/cache"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/wah2"
)

// Transport abstracts the underlying message carrier (whatsmeow, WAHA, or loopback mock).
type Transport interface {
	SendText(text string) error
	SendDoc(data []byte, filename string) error
	SetReceiver(fn func(kind string, text string, doc []byte))
}

// Stats holds live proxy & tunnel telemetry.
type Stats struct {
	Running       bool    `json:"running"`
	BytesIn       int64   `json:"bytesIn"`
	BytesOut      int64   `json:"bytesOut"`
	WireBytes     int64   `json:"wireBytes"`
	MessagesSent  int64   `json:"messagesSent"`
	MessagesRecv  int64   `json:"messagesRecv"`
	CacheHits     int64   `json:"cacheHits"`
	ActiveStreams int     `json:"activeStreams"`
	ListenAddr    string  `json:"listenAddr"`
	RxKbps        float64 `json:"rxKbps"`
	TxKbps        float64 `json:"txKbps"`
}

type tcpStreamState struct {
	id     uint32
	conn   net.Conn
	txSeq  uint16
	rxNext uint16
	rxBuf  map[uint16][]byte
	openCh chan bool
	closed bool
	mu     sync.Mutex
}

// Server is a local HTTP/HTTPS CONNECT/SOCKS5 proxy that multiplexes traffic into WAH2 frames.
type Server struct {
	addr           string
	codec          *wah2.Codec
	transport      Transport
	cache          *cache.Cache
	pacer          *wah2.TokenBucketPacer
	interactiveDur time.Duration
	bulkDur        time.Duration

	outMu    sync.Mutex
	outQueue []wah2.Frame
	outBytes int
	outWake  chan struct{}

	mu          sync.Mutex
	listener    net.Listener
	running     bool
	stopCh      chan struct{}
	nextStream  uint32
	httpWaiters map[uint32]chan wah2.Frame
	tcpStreams  map[uint32]*tcpStreamState

	bytesIn      atomic.Int64
	bytesOut     atomic.Int64
	wireBytes    atomic.Int64
	messagesSent atomic.Int64
	messagesRecv atomic.Int64
	cacheHits    atomic.Int64
	rxBps        atomic.Int64
	txBps        atomic.Int64
}

// Config configures a local proxy Server.
type Config struct {
	ListenAddr     string
	Codec          *wah2.Codec
	Transport      Transport
	Cache          *cache.Cache
	InteractiveDur time.Duration
	BulkDur        time.Duration
	PacerBurst     int
	PacerInterval  time.Duration
}

// NewServer constructs a WAH2 proxy server.
func NewServer(cfg Config) *Server {
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = "127.0.0.1:8080"
	}
	if cfg.InteractiveDur <= 0 {
		cfg.InteractiveDur = 50 * time.Millisecond
	}
	if cfg.BulkDur <= 0 {
		cfg.BulkDur = 180 * time.Millisecond
	}
	s := &Server{
		addr:           cfg.ListenAddr,
		codec:          cfg.Codec,
		transport:      cfg.Transport,
		cache:          cfg.Cache,
		pacer:          wah2.NewTokenBucketPacer(cfg.PacerBurst, cfg.PacerInterval),
		interactiveDur: cfg.InteractiveDur,
		bulkDur:        cfg.BulkDur,
		outWake:        make(chan struct{}, 1),
		stopCh:         make(chan struct{}),
		nextStream:     1,
		httpWaiters:    make(map[uint32]chan wah2.Frame),
		tcpStreams:     make(map[uint32]*tcpStreamState),
	}
	s.transport.SetReceiver(s.onIncomingTransport)
	return s
}

// Start binds the TCP listener and begins serving proxy requests.
func (s *Server) Start() error {
	ln, err := net.Listen("tcp", s.addr)
	if err != nil {
		return err
	}
	s.mu.Lock()
	s.listener = ln
	s.addr = ln.Addr().String()
	s.running = true
	s.mu.Unlock()

	go s.outboundDrainLoop()
	go s.speedMeterLoop()
	go s.acceptLoop(ln)
	return nil
}

// Addr returns the bound listener address.
func (s *Server) Addr() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.addr
}

// Stop closes the listener, sends a RESET_ALL signal to the exit node, and closes all streams.
func (s *Server) Stop() {
	s.mu.Lock()
	if !s.running {
		s.mu.Unlock()
		return
	}
	s.running = false
	close(s.stopCh)
	ln := s.listener
	streams := make([]*tcpStreamState, 0, len(s.tcpStreams))
	for _, st := range s.tcpStreams {
		streams = append(streams, st)
	}
	s.tcpStreams = make(map[uint32]*tcpStreamState)
	s.mu.Unlock()

	// Drop queued outbound frames and tell T450 exit node to immediately kill all open streams
	s.outMu.Lock()
	s.outQueue = nil
	s.outBytes = 0
	s.outMu.Unlock()
	resetWire := s.codec.Encode(wah2.Frame{
		Type:     wah2.TypeCancel,
		Flags:    wah2.FlagFin | wah2.FlagUrgent,
		StreamID: 0,
		Payload:  []byte(`{"reason":"reset_all"}`),
	}, false)
	_, txt, _ := wah2.PackTransport(resetWire)
	if txt != "" {
		_ = s.transport.SendText(txt)
	}

	if ln != nil {
		_ = ln.Close()
	}
	for _, st := range streams {
		_ = st.conn.Close()
	}
}

// Stats returns a live snapshot of proxy counters and rolling throughput.
func (s *Server) Stats() Stats {
	s.mu.Lock()
	running := s.running
	active := len(s.tcpStreams) + len(s.httpWaiters)
	addr := s.addr
	s.mu.Unlock()
	return Stats{
		Running:       running,
		BytesIn:       s.bytesIn.Load(),
		BytesOut:      s.bytesOut.Load(),
		WireBytes:     s.wireBytes.Load(),
		MessagesSent:  s.messagesSent.Load(),
		MessagesRecv:  s.messagesRecv.Load(),
		CacheHits:     s.cacheHits.Load(),
		ActiveStreams: active,
		ListenAddr:    addr,
		RxKbps:        float64(s.rxBps.Load()*8) / 1000.0,
		TxKbps:        float64(s.txBps.Load()*8) / 1000.0,
	}
}

func (s *Server) speedMeterLoop() {
	type sample struct {
		in  int64
		out int64
		ts  time.Time
	}
	var ring [5]sample
	now := time.Now()
	initSample := sample{in: s.bytesIn.Load(), out: s.bytesOut.Load(), ts: now}
	for i := range ring {
		ring[i] = initSample
	}
	idx := 0
	ticker := time.NewTicker(500 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-s.stopCh:
			s.rxBps.Store(0)
			s.txBps.Store(0)
			return
		case t := <-ticker.C:
			oldest := ring[idx]
			cur := sample{in: s.bytesIn.Load(), out: s.bytesOut.Load(), ts: t}
			ring[idx] = cur
			idx = (idx + 1) % len(ring)
			dt := cur.ts.Sub(oldest.ts).Seconds()
			if dt > 0.1 {
				rx := int64(float64(cur.in-oldest.in) / dt)
				tx := int64(float64(cur.out-oldest.out) / dt)
				if rx < 0 {
					rx = 0
				}
				if tx < 0 {
					tx = 0
				}
				s.rxBps.Store(rx)
				s.txBps.Store(tx)
			}
		}
	}
}

func (s *Server) allocStreamID() uint32 {
	s.mu.Lock()
	defer s.mu.Unlock()
	id := s.nextStream
	s.nextStream++
	if s.nextStream == 0 {
		s.nextStream = 1
	}
	return id
}

func (s *Server) enqueueOut(f wah2.Frame) {
	s.outMu.Lock()
	s.outQueue = append(s.outQueue, f)
	s.outBytes += len(f.Payload)
	s.outMu.Unlock()
	select {
	case s.outWake <- struct{}{}:
	default:
	}
}

// outboundDrainLoop implements drain-after-pace batching: waits adaptive coalesce window,
// acquires a pacer token, then drains ALL queued frames up to 2 MB (128 frames) into one WAH2 message.
func (s *Server) outboundDrainLoop() {
	const maxBatchFrames = 128
	const maxBatchBytes = 2 * 1024 * 1024

	for {
		s.outMu.Lock()
		empty := len(s.outQueue) == 0
		urgent := false
		for _, f := range s.outQueue {
			if f.Flags&wah2.FlagUrgent != 0 {
				urgent = true
				break
			}
		}
		curBytes := s.outBytes
		s.outMu.Unlock()

		if empty {
			select {
			case <-s.stopCh:
				return
			case <-s.outWake:
				continue
			}
		}

		// Short adaptive coalesce window unless buffer already large
		if curBytes < 512*1024 {
			delay := s.bulkDur
			if urgent {
				delay = s.interactiveDur
			}
			timer := time.NewTimer(delay)
			select {
			case <-s.stopCh:
				timer.Stop()
				return
			case <-timer.C:
			}
		}

		if !s.pacer.Wait(s.stopCh) {
			return
		}

		// Drain everything accumulated while pacing (up to 2 MB / 128 frames)
		s.outMu.Lock()
		n := 0
		totalB := 0
		for n < len(s.outQueue) && n < maxBatchFrames {
			sz := len(s.outQueue[n].Payload)
			if n > 0 && totalB+sz > maxBatchBytes {
				break
			}
			totalB += sz
			n++
		}
		batch := make([]wah2.Frame, n)
		copy(batch, s.outQueue[:n])
		s.outQueue = s.outQueue[n:]
		s.outBytes -= totalB
		if s.outBytes < 0 {
			s.outBytes = 0
		}
		s.outMu.Unlock()

		if len(batch) > 0 {
			s.sendBatch(batch)
		}
	}
}

func (s *Server) sendBatch(frames []wah2.Frame) {
	var wire []byte
	if len(frames) == 1 {
		comp := !(frames[0].Type == wah2.TypeData && wah2.LooksIncompressible(frames[0].Payload))
		wire = s.codec.Encode(frames[0], comp)
	} else {
		var err error
		wire, err = s.codec.EncodeBatch(frames, 0, 0, 0, 0)
		if err != nil {
			return
		}
	}
	kind, txt, doc := wah2.PackTransport(wire)
	var err error
	if kind == "text" {
		err = s.transport.SendText(txt)
	} else {
		err = s.transport.SendDoc(doc, fmt.Sprintf("w2_%d.bin", time.Now().UnixMilli()))
	}
	if err == nil {
		s.messagesSent.Add(1)
		s.wireBytes.Add(int64(len(wire)))
	}
}

func (s *Server) onIncomingTransport(kind, text string, doc []byte) {
	var wire []byte
	var err error
	if kind == "text" {
		wire, err = wah2.UnpackInlineText(text)
	} else {
		wire = doc
	}
	if err != nil || len(wire) == 0 {
		return
	}
	outer, err := s.codec.Decode(wire)
	if err != nil {
		return
	}
	subs, err := s.codec.DecodeBatch(outer)
	if err != nil {
		return
	}
	s.messagesRecv.Add(1)
	s.wireBytes.Add(int64(len(wire)))

	for _, f := range subs {
		switch f.Type {
		case wah2.TypeHTTPRes:
			s.mu.Lock()
			ch := s.httpWaiters[f.StreamID]
			delete(s.httpWaiters, f.StreamID)
			s.mu.Unlock()
			if ch != nil {
				ch <- f
			}
		case wah2.TypeOpen:
			s.mu.Lock()
			st := s.tcpStreams[f.StreamID]
			s.mu.Unlock()
			if st != nil {
				select {
				case st.openCh <- true:
				default:
				}
			}
		case wah2.TypeData:
			s.mu.Lock()
			st := s.tcpStreams[f.StreamID]
			s.mu.Unlock()
			if st != nil {
				s.writeOrderedStream(st, f.Seq, f.Payload)
			}
		case wah2.TypeClose, wah2.TypeCancel:
			s.mu.Lock()
			st := s.tcpStreams[f.StreamID]
			delete(s.tcpStreams, f.StreamID)
			s.mu.Unlock()
			if st != nil {
				select {
				case st.openCh <- false:
				default:
				}
				st.mu.Lock()
				st.closed = true
				st.mu.Unlock()
				_ = st.conn.Close()
			}
		}
	}
}

func (s *Server) writeOrderedStream(st *tcpStreamState, seq uint16, data []byte) {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.closed {
		return
	}
	if seq < st.rxNext {
		return
	}
	if _, exists := st.rxBuf[seq]; exists {
		return
	}
	st.rxBuf[seq] = data
	for {
		chunk, ok := st.rxBuf[st.rxNext]
		if !ok {
			break
		}
		delete(st.rxBuf, st.rxNext)
		if len(chunk) > 0 {
			if _, err := st.conn.Write(chunk); err != nil {
				st.closed = true
				_ = st.conn.Close()
				return
			}
			s.bytesIn.Add(int64(len(chunk)))
		}
		st.rxNext++
	}
}

func (s *Server) acceptLoop(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			select {
			case <-s.stopCh:
				return
			default:
				continue
			}
		}
		go s.handleConn(conn)
	}
}

func (s *Server) handleConn(conn net.Conn) {
	br := bufio.NewReader(conn)
	first, err := br.Peek(1)
	if err != nil {
		_ = conn.Close()
		return
	}
	// Detect SOCKS5 greeting (0x05) vs HTTP/CONNECT
	if first[0] == 0x05 {
		s.handleSOCKS5(conn, br)
		return
	}
	req, err := http.ReadRequest(br)
	if err != nil {
		_ = conn.Close()
		return
	}
	if strings.EqualFold(req.Method, http.MethodConnect) {
		s.handleConnect(conn, br, req.Host)
		return
	}
	s.handleHTTP(conn, req)
}

func (s *Server) handleHTTP(conn net.Conn, req *http.Request) {
	defer conn.Close()
	defer req.Body.Close()

	fullURL := req.URL.String()
	if req.URL.Scheme == "" {
		fullURL = "http://" + req.Host + req.URL.RequestURI()
	}

	// Serve from local cache when fresh (0 bytes over WhatsApp!)
	if s.cache != nil {
		if entry, ok := s.cache.Get(req.Method, fullURL); ok {
			s.cacheHits.Add(1)
			s.bytesIn.Add(int64(len(entry.Body)))
			writeHTTPResponse(conn, entry.Status, "OK", entry.Headers, entry.Body)
			return
		}
	}

	body, _ := io.ReadAll(io.LimitReader(req.Body, 4*1024*1024))
	s.bytesOut.Add(int64(len(body)))

	hdrs := make(map[string]string, len(req.Header))
	for k, vals := range req.Header {
		if len(vals) > 0 {
			hdrs[k] = strings.Join(vals, ", ")
		}
	}
	env := wah2.HTTPReqEnvelope{
		Method:  req.Method,
		URL:     fullURL,
		Headers: hdrs,
	}
	if len(body) > 0 {
		env.BodyB64 = base64.StdEncoding.EncodeToString(body)
	}
	payload, err := json.Marshal(env)
	if err != nil {
		writeHTTPResponse(conn, 500, "Internal Server Error", map[string]string{"Content-Type": "text/plain"}, []byte(err.Error()))
		return
	}

	sid := s.allocStreamID()
	ch := make(chan wah2.Frame, 1)
	s.mu.Lock()
	s.httpWaiters[sid] = ch
	s.mu.Unlock()

	s.enqueueOut(wah2.Frame{
		Type:     wah2.TypeHTTPReq,
		Flags:    wah2.FlagUrgent | wah2.FlagFin,
		StreamID: sid,
		Seq:      1,
		Payload:  payload,
	})

	select {
	case respFrame := <-ch:
		meta, respBody, err := wah2.UnpackHTTPRes(respFrame.Payload)
		if err != nil {
			writeHTTPResponse(conn, 502, "Bad Gateway", map[string]string{"Content-Type": "text/plain"}, []byte(err.Error()))
			return
		}
		s.bytesIn.Add(int64(len(respBody)))
		if s.cache != nil {
			s.cache.Put(req.Method, fullURL, meta.Status, meta.Headers, respBody)
		}
		reason := meta.Reason
		if reason == "" {
			reason = http.StatusText(meta.Status)
		}
		writeHTTPResponse(conn, meta.Status, reason, meta.Headers, respBody)
	case <-time.After(35 * time.Second):
		s.mu.Lock()
		delete(s.httpWaiters, sid)
		s.mu.Unlock()
		writeHTTPResponse(conn, 504, "Gateway Timeout", map[string]string{"Content-Type": "text/plain"}, []byte("WAH2 exit node timeout"))
	case <-s.stopCh:
	}
}

func (s *Server) handleConnect(conn net.Conn, br *bufio.Reader, hostPort string) {
	host, portStr, err := net.SplitHostPort(hostPort)
	if err != nil {
		host = hostPort
		portStr = "443"
	}
	port, _ := strconv.Atoi(portStr)
	if port <= 0 {
		port = 443
	}
	// 0-RTT Speculative CONNECT: register stream, enqueue OPEN, and reply 200 immediately
	// so the client's TLS ClientHello arrives ~1ms later and coalesces into the SAME WhatsApp
	// message as OPEN (eliminating 1 full WhatsApp round trip per HTTPS connection).
	st := s.registerTCPStreamSpeculative(conn, host, port)
	if _, err := conn.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n")); err != nil {
		_ = conn.Close()
		s.mu.Lock()
		delete(s.tcpStreams, st.id)
		s.mu.Unlock()
		return
	}
	s.pumpClientToTunnel(st, br)
}

func (s *Server) registerTCPStreamSpeculative(conn net.Conn, host string, port int) *tcpStreamState {
	sid := s.allocStreamID()
	st := &tcpStreamState{
		id:     sid,
		conn:   conn,
		rxBuf:  make(map[uint16][]byte),
		openCh: make(chan bool, 1),
	}
	s.mu.Lock()
	s.tcpStreams[sid] = st
	s.mu.Unlock()

	openPayload, _ := json.Marshal(map[string]any{"host": host, "port": port, "mode": "connect"})
	s.enqueueOut(wah2.Frame{
		Type:     wah2.TypeOpen,
		Flags:    wah2.FlagUrgent,
		StreamID: sid,
		Seq:      0,
		Payload:  openPayload,
	})
	return st
}

func (s *Server) handleSOCKS5(conn net.Conn, br *bufio.Reader) {
	defer conn.Close()
	hdr := make([]byte, 2)
	if _, err := io.ReadFull(br, hdr); err != nil || hdr[0] != 0x05 {
		return
	}
	methods := make([]byte, int(hdr[1]))
	if _, err := io.ReadFull(br, methods); err != nil {
		return
	}
	_, _ = conn.Write([]byte{0x05, 0x00}) // no auth

	req := make([]byte, 4)
	if _, err := io.ReadFull(br, req); err != nil || req[1] != 0x01 {
		_, _ = conn.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	var host string
	switch req[3] {
	case 0x01: // IPv4
		ip := make([]byte, 4)
		if _, err := io.ReadFull(br, ip); err != nil {
			return
		}
		host = net.IP(ip).String()
	case 0x03: // domain
		lnB, err := br.ReadByte()
		if err != nil {
			return
		}
		dom := make([]byte, int(lnB))
		if _, err := io.ReadFull(br, dom); err != nil {
			return
		}
		host = string(dom)
	case 0x04: // IPv6
		ip := make([]byte, 16)
		if _, err := io.ReadFull(br, ip); err != nil {
			return
		}
		host = net.IP(ip).String()
	default:
		return
	}
	portB := make([]byte, 2)
	if _, err := io.ReadFull(br, portB); err != nil {
		return
	}
	port := int(portB[0])<<8 | int(portB[1])

	st, ok := s.openTCPStream(conn, host, port)
	if !ok {
		_, _ = conn.Write([]byte{0x05, 0x04, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	_, _ = conn.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
	s.pumpClientToTunnel(st, br)
}

func (s *Server) openTCPStream(conn net.Conn, host string, port int) (*tcpStreamState, bool) {
	sid := s.allocStreamID()
	st := &tcpStreamState{
		id:     sid,
		conn:   conn,
		rxBuf:  make(map[uint16][]byte),
		openCh: make(chan bool, 1),
	}
	s.mu.Lock()
	s.tcpStreams[sid] = st
	s.mu.Unlock()

	openPayload, _ := json.Marshal(map[string]any{"host": host, "port": port, "mode": "connect"})
	s.enqueueOut(wah2.Frame{
		Type:     wah2.TypeOpen,
		Flags:    wah2.FlagUrgent,
		StreamID: sid,
		Seq:      0,
		Payload:  openPayload,
	})

	select {
	case ok := <-st.openCh:
		if !ok {
			return nil, false
		}
		return st, true
	case <-time.After(20 * time.Second):
		s.mu.Lock()
		delete(s.tcpStreams, sid)
		s.mu.Unlock()
		return nil, false
	case <-s.stopCh:
		return nil, false
	}
}

func (s *Server) pumpClientToTunnel(st *tcpStreamState, br *bufio.Reader) {
	buf := make([]byte, 65536)
	for {
		n, err := br.Read(buf)
		if n > 0 {
			chunk := make([]byte, n)
			copy(chunk, buf[:n])
			st.mu.Lock()
			seq := st.txSeq
			st.txSeq++
			st.mu.Unlock()
			s.bytesOut.Add(int64(n))
			flags := uint8(0)
			if seq == 0 {
				// First chunk (e.g. TLS ClientHello) is latency-critical for 0-RTT handshake
				flags = wah2.FlagUrgent
			}
			s.enqueueOut(wah2.Frame{
				Type:     wah2.TypeData,
				Flags:    flags,
				StreamID: st.id,
				Seq:      seq,
				Payload:  chunk,
			})
		}
		if err != nil {
			break
		}
	}
	st.mu.Lock()
	wasClosed := st.closed
	st.closed = true
	seq := st.txSeq
	st.mu.Unlock()
	s.mu.Lock()
	delete(s.tcpStreams, st.id)
	s.mu.Unlock()
	if !wasClosed {
		s.enqueueOut(wah2.Frame{
			Type:     wah2.TypeClose,
			Flags:    wah2.FlagFin,
			StreamID: st.id,
			Seq:      seq,
			Payload:  []byte(`{"reason":"eof"}`),
		})
	}
	_ = st.conn.Close()
}

func writeHTTPResponse(w io.Writer, status int, reason string, headers map[string]string, body []byte) {
	var buf bytes.Buffer
	fmt.Fprintf(&buf, "HTTP/1.1 %d %s\r\n", status, reason)
	hasCL := false
	for k, v := range headers {
		if strings.EqualFold(k, "transfer-encoding") || strings.EqualFold(k, "connection") {
			continue
		}
		if strings.EqualFold(k, "content-length") {
			hasCL = true
		}
		fmt.Fprintf(&buf, "%s: %s\r\n", k, v)
	}
	if !hasCL {
		fmt.Fprintf(&buf, "Content-Length: %d\r\n", len(body))
	}
	buf.WriteString("Connection: close\r\n\r\n")
	buf.Write(body)
	_, _ = w.Write(buf.Bytes())
}
