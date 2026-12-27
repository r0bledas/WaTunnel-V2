package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/r0bledas/WaTunnel-V2/go/pkg/cache"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/proxy"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/transport"
	"github.com/r0bledas/WaTunnel-V2/go/pkg/wah2"
)

func main() {
	listen := flag.String("listen", envOr("WATUNNEL_LISTEN", "127.0.0.1:8080"), "Local HTTP/CONNECT/SOCKS5 proxy address")
	dbDir := flag.String("db-dir", envOr("WATUNNEL_DB_DIR", "./watunnel_data"), "Directory for SQLite session & HTTP cache")
	target := flag.String("target", os.Getenv("WATUNNEL_CHAT_JID"), "Dedicated WhatsApp group JID (24h disappearing) or empty for self-chat")
	secret := flag.String("secret", os.Getenv("WAH2_SECRET"), "Shared WAH2 HMAC secret")
	phone := flag.String("pair-phone", "", "Optional phone number for link-code pairing (e.g. 5218112345678)")
	flag.Parse()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	codec, err := wah2.NewCodec([]byte(*secret), wah2.DefaultDictBytes)
	if err != nil {
		log.Fatalf("init WAH2 codec: %v", err)
	}
	defer codec.Close()

	tr, err := transport.NewWhatsmeowTransport(ctx, *dbDir, *target)
	if err != nil {
		log.Fatalf("init whatsmeow: %v", err)
	}

	httpCache := cache.New(filepath.Join(*dbDir, "http_cache"), 50*1024*1024)
	srv := proxy.NewServer(proxy.Config{
		ListenAddr:     *listen,
		Codec:          codec,
		Transport:      tr,
		Cache:          httpCache,
		InteractiveDur: 80 * time.Millisecond,
		BulkDur:        250 * time.Millisecond,
		PacerBurst:     2,
		PacerInterval:  1500 * time.Millisecond,
	})

	if err := srv.Start(); err != nil {
		log.Fatalf("start proxy: %v", err)
	}
	defer srv.Stop()
	log.Printf("[WaTunnel-V2] Local HTTP/CONNECT/SOCKS5 proxy listening on %s", srv.Addr())

	if err := tr.Connect(); err != nil {
		log.Fatalf("whatsapp connect: %v", err)
	}
	defer tr.Disconnect()

	st := tr.Status()
	if !st.LoggedIn {
		if *phone != "" {
			code, err := tr.RequestPairCode(ctx, *phone)
			if err != nil {
				log.Fatalf("pair code failed: %v", err)
			}
			fmt.Printf("WhatsApp link code: %s\n", code)
		} else {
			qrChan, err := tr.GetQRChannel(ctx)
			if err == nil {
				go func() {
					for evt := range qrChan {
						if evt.Event == "code" {
							fmt.Printf("[QR] %s\n", evt.Code)
						} else {
							log.Printf("[QR] event: %s", evt.Event)
						}
					}
				}()
			}
		}
	} else {
		log.Printf("[WaTunnel-V2] Connected as %s", st.JID)
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh
	log.Printf("[WaTunnel-V2] Shutting down...")
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
