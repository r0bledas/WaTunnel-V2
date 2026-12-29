package proxy

import (
	"bufio"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/r0bledas/WaTunnel-V2/go/pkg/cache"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/wah2"
)

type mockLoopbackTransport struct {
	codec           *wah2.Codec
	mu              sync.Mutex
	recvFn          func(kind, text string, doc []byte)
	httpCalls       atomic.Int32
	zeroRTTBatches  atomic.Int32
	echoServer      net.Listener
}

func (m *mockLoopbackTransport) SetReceiver(fn func(kind, text string, doc []byte)) {
	m.mu.Lock()
	m.recvFn = fn
	m.mu.Unlock()
}

func (m *mockLoopbackTransport) deliver(wire []byte) {
	k, t, d := wah2.PackTransport(wire)
	m.mu.Lock()
	fn := m.recvFn
	m.mu.Unlock()
	if fn != nil {
		go fn(k, t, d)
	}
}

func (m *mockLoopbackTransport) handle(wire []byte) {
	outer, err := m.codec.Decode(wire)
	if err != nil {
		return
	}
	subs, err := m.codec.DecodeBatch(outer)
	if err != nil {
		return
	}
	hasOpen, hasData0 := false, false
	for _, f := range subs {
		if f.Type == wah2.TypeOpen {
			hasOpen = true
		}
		if f.Type == wah2.TypeData && f.Seq == 0 {
			hasData0 = true
		}
	}
	if hasOpen && hasData0 {
		m.zeroRTTBatches.Add(1)
	}
	for _, f := range subs {
		switch f.Type {
		case wah2.TypeHTTPReq:
			m.httpCalls.Add(1)
			res, _ := wah2.PackHTTPRes(
				200,
				map[string]string{
					"Content-Type":  "application/json",
					"Cache-Control": "public, max-age=120",
				},
				[]byte(`{"ok":true,"via":"wah2"}`),
				"OK",
			)
			rw := m.codec.Encode(wah2.Frame{Type: wah2.TypeHTTPRes, StreamID: f.StreamID, Seq: 1, Ack: f.Seq, Payload: res, Flags: wah2.FlagFin}, true)
			m.deliver(rw)
		case wah2.TypeOpen:
			rw := m.codec.Encode(wah2.Frame{Type: wah2.TypeOpen, StreamID: f.StreamID, Seq: 0, Ack: f.Seq, Payload: []byte(`{"ok":true}`)}, true)
			m.deliver(rw)
		case wah2.TypeData:
			echo := append([]byte("ECHO:"), f.Payload...)
			rw := m.codec.Encode(wah2.Frame{Type: wah2.TypeData, StreamID: f.StreamID, Seq: f.Seq, Payload: echo}, true)
			m.deliver(rw)
		}
	}
}

func (m *mockLoopbackTransport) SendText(text string) error {
	wire, err := wah2.UnpackInlineText(text)
	if err != nil {
		return err
	}
	go m.handle(wire)
	return nil
}

func (m *mockLoopbackTransport) SendDoc(data []byte, _ string) error {
	go m.handle(data)
	return nil
}

func TestProxyHTTPCacheAndConnect(t *testing.T) {
	codec, err := wah2.NewCodec([]byte("proxy-test-secret"), wah2.DefaultDictBytes)
	if err != nil {
		t.Fatalf("NewCodec: %v", err)
	}
	defer codec.Close()

	tr := &mockLoopbackTransport{codec: codec}
	srv := NewServer(Config{
		ListenAddr:     "127.0.0.1:0",
		Codec:          codec,
		Transport:      tr,
		Cache:          cache.New("", 1024*1024),
		InteractiveDur: 15 * time.Millisecond,
		BulkDur:        20 * time.Millisecond,
		PacerBurst:     10,
		PacerInterval:  10 * time.Millisecond,
	})
	if err := srv.Start(); err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer srv.Stop()

	proxyURL, _ := url.Parse("http://" + srv.Addr())
	client := &http.Client{
		Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)},
		Timeout:   5 * time.Second,
	}

	// 1. First HTTP GET hits tunnel
	resp, err := client.Get("http://example.test/api")
	if err != nil {
		t.Fatalf("GET 1: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	var parsed map[string]any
	if err := json.Unmarshal(body, &parsed); err != nil || parsed["ok"] != true {
		t.Fatalf("unexpected body: %s", string(body))
	}

	// 2. Second HTTP GET serves straight from local cache (0 extra tunnel calls!)
	resp2, err := client.Get("http://example.test/api")
	if err != nil {
		t.Fatalf("GET 2: %v", err)
	}
	resp2.Body.Close()
	if tr.httpCalls.Load() != 1 {
		t.Fatalf("expected 1 tunnel HTTP call (2nd cached), got %d", tr.httpCalls.Load())
	}

	// 3. HTTPS CONNECT stream echo
	conn, err := net.DialTimeout("tcp", srv.Addr(), 2*time.Second)
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer conn.Close()
	_, _ = conn.Write([]byte("CONNECT echo.test:443 HTTP/1.1\r\nHost: echo.test:443\r\n\r\n"))
	br := bufio.NewReader(conn)
	line, err := br.ReadString('\n')
	if err != nil || !strings.Contains(line, "200") {
		t.Fatalf("CONNECT failed: %q err=%v", line, err)
	}
	// consume blank header line
	_, _ = br.ReadString('\n')
	_, _ = conn.Write([]byte("hello-connect"))
	buf := make([]byte, 32)
	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	n, err := br.Read(buf)
	if err != nil || string(buf[:n]) != "ECHO:hello-connect" {
		t.Fatalf("expected ECHO:hello-connect, got %q err=%v", string(buf[:n]), err)
	}

	st := srv.Stats()
	if st.CacheHits != 1 {
		t.Fatalf("expected 1 cache hit, got %d", st.CacheHits)
	}
	if tr.zeroRTTBatches.Load() < 1 {
		t.Fatalf("expected OPEN + DATA(seq=0) to coalesce into a single 0-RTT batch, got 0")
	}
}
