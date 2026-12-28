// Package mobile exports a gomobile-compatible API for building WaTunnelCore.xcframework (iOS/macOS)
// and Android AAR libraries.
//
// When embedding inside iOS processes with competing signal handlers, set GODEBUG=asyncpreemptoff=1.
package mobile

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"time"

	"github.com/r0bledas/WaTunnel-V2/go/pkg/cache"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/proxy"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/transport"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/wah2"
)

var (
	mu     sync.Mutex
	engine *runningEngine
)

type runningEngine struct {
	codec     *wah2.Codec
	transport *transport.WhatsmeowTransport
	server    *proxy.Server
	cancel    context.CancelFunc
}

// StartEngine starts the WAH2 local proxy and pure-Go whatsmeow WhatsApp client.
func StartEngine(dbDir, listenAddr, targetJID, hmacSecret string) error {
	debug.SetGCPercent(50)
	StopEngine()

	ctx, cancel := context.WithCancel(context.Background())
	codec, err := wah2.NewCodec([]byte(hmacSecret), wah2.DefaultDictBytes)
	if err != nil {
		cancel()
		return err
	}
	tr, err := transport.NewWhatsmeowTransport(ctx, dbDir, targetJID)
	if err != nil {
		codec.Close()
		cancel()
		return err
	}
	httpCache := cache.New(filepath.Join(dbDir, "http_cache"), 30*1024*1024)
	srv := proxy.NewServer(proxy.Config{
		ListenAddr:     listenAddr,
		Codec:          codec,
		Transport:      tr,
		Cache:          httpCache,
		InteractiveDur: 80 * time.Millisecond,
		BulkDur:        250 * time.Millisecond,
		PacerBurst:     2,
		PacerInterval:  1500 * time.Millisecond,
	})
	if err := srv.Start(); err != nil {
		codec.Close()
		cancel()
		return err
	}
	if err := tr.Connect(); err != nil {
		srv.Stop()
		codec.Close()
		cancel()
		return err
	}

	mu.Lock()
	engine = &runningEngine{codec: codec, transport: tr, server: srv, cancel: cancel}
	mu.Unlock()
	return nil
}

// StopEngine gracefully stops the proxy and WhatsApp WebSocket.
func StopEngine() {
	mu.Lock()
	e := engine
	engine = nil
	mu.Unlock()
	if e == nil {
		return
	}
	e.server.Stop()
	e.transport.Disconnect()
	e.codec.Close()
	e.cancel()
}

// RequestPairCode requests a phone-number WhatsApp pairing code.
func RequestPairCode(phone string) (string, error) {
	mu.Lock()
	e := engine
	mu.Unlock()
	if e == nil {
		return "", nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	return e.transport.RequestPairCode(ctx, phone)
}

// StartEngineSafe starts the engine and returns "" on success or an error string (clean Swift FFI).
func StartEngineSafe(dbDir, listenAddr, targetJID, hmacSecret string) string {
	if err := StartEngine(dbDir, listenAddr, targetJID, hmacSecret); err != nil {
		return err.Error()
	}
	return ""
}

// RequestPairCodeJSON requests a pairing code and returns JSON {"code":"...","error":"..."}.
func RequestPairCodeJSON(phone string) string {
	code, err := RequestPairCode(phone)
	res := map[string]string{"code": code, "error": ""}
	if err != nil {
		res["error"] = err.Error()
	}
	b, _ := json.Marshal(res)
	return string(b)
}

// GetStatsJSON returns JSON-encoded proxy & tunnel telemetry.
func GetStatsJSON() string {
	mu.Lock()
	e := engine
	mu.Unlock()
	if e == nil {
		return `{"running":false}`
	}
	b, _ := json.Marshal(e.server.Stats())
	return string(b)
}

// GetPairingStatusJSON returns JSON-encoded WhatsApp link state.
func GetPairingStatusJSON() string {
	mu.Lock()
	e := engine
	mu.Unlock()
	if e == nil {
		return `{"connected":false,"loggedIn":false}`
	}
	b, _ := json.Marshal(e.transport.Status())
	return string(b)
}

// TestTunnelJSON executes a live 1-RTT HTTP GET through the local WAH2 proxy to httpbin.org/ip
// and returns JSON {"ok":bool,"status":int,"ms":int64,"body":string,"error":string}.
func TestTunnelJSON() string {
	type testRes struct {
		OK     bool   `json:"ok"`
		Status int    `json:"status"`
		MS     int64  `json:"ms"`
		Body   string `json:"body"`
		Error  string `json:"error"`
	}
	mu.Lock()
	e := engine
	mu.Unlock()
	if e == nil {
		b, _ := json.Marshal(testRes{OK: false, Error: "tunnel not running"})
		return string(b)
	}
	proxyURL, err := url.Parse("http://" + e.server.Addr())
	if err != nil {
		b, _ := json.Marshal(testRes{OK: false, Error: err.Error()})
		return string(b)
	}
	client := &http.Client{
		Timeout: 25 * time.Second,
		Transport: &http.Transport{
			Proxy:             http.ProxyURL(proxyURL),
			DisableKeepAlives: true,
		},
	}
	target := fmt.Sprintf("http://httpbin.org/ip?ts=%d", time.Now().UnixMilli())
	req, err := http.NewRequest(http.MethodGet, target, nil)
	if err != nil {
		b, _ := json.Marshal(testRes{OK: false, Error: err.Error()})
		return string(b)
	}
	req.Header.Set("Cache-Control", "no-cache")

	start := time.Now()
	resp, err := client.Do(req)
	elapsed := time.Since(start).Milliseconds()
	if err != nil {
		b, _ := json.Marshal(testRes{OK: false, MS: elapsed, Error: err.Error()})
		return string(b)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 256))
	bodyStr := strings.TrimSpace(string(raw))
	out := testRes{
		OK:     resp.StatusCode >= 200 && resp.StatusCode < 300,
		Status: resp.StatusCode,
		MS:     elapsed,
		Body:   bodyStr,
	}
	if !out.OK {
		out.Error = fmt.Sprintf("HTTP %d", resp.StatusCode)
	}
	b, _ := json.Marshal(out)
	return string(b)
}
