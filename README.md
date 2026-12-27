# WaTunnel-V2

**WAH2 zero-rated multiplexed binary tunnel over WhatsApp** — compact Zstd dictionary framing, adaptive inline/Media-CDN transport, pure-Go `whatsmeow` client engine, Python home exit node, and a pure Objective-C LiveContainer iOS proxy hook (`WaProxyHook.dylib`).

## Why V2 Exists

Auditing v1 (`WaHarness` `!WAH_` and `WaTunnel` `!WTUN_`) uncovered major protocol inefficiencies:
- Text chunks of 10,000–24,000 chars exceeded WhatsApp's 4,096-char single-message limit.
- Uncompressed JSON-in-JSON double escaping + 64-char hex HMAC tags bloated every frame.
- 15-second heartbeat spam and 0.15s chunk bursts risked anti-spam throttling.
- Single global session state caused collisions under concurrent requests.

**WAH2 fixes all of these** while keeping zero external runtime bloat (zero Node.js on client, zero CGO).

## Measured Benchmark (Real Output from `bench/bench.py`)

| Workload | WaHarness v1 (`!WAH_`) | WaTunnel v1 (`!WTUN_`) | **WAH2 (WaTunnel-V2)** | Reduction vs WAH1 |
| --- | ---: | ---: | ---: | ---: |
| 1. Small RPC (350B JSON + 2 ACKs) | 522 B / 3 msgs | 290 B / 1 msg | **215 B / 1 msg (text)** | **2.4x smaller** |
| 2. Code file read (12KB) | 14,356 B / 3 msgs | 570 B / 1 msg | **459 B / 1 msg (text)** | **31.3x smaller** |
| 3. Webpage bundle (150KB HTML) | 144,115 B / 21 msgs | 11,170 B / 1 msg | **3,971 B / 1 msg (CDN doc)** | **36.3x smaller** |
| 4. 10 concurrent API calls | 3,660 B / 10 msgs (~15.0s) | 2,980 B / 10 msgs (~15.0s) | **457 B / 1 msg (~1.0s)** | **8.0x smaller (10x fewer msgs)** |
| 5. 50KB JPEG (already compressed) | 68,938 B / 7 msgs | 52,048 B / 1 msg | **51,503 B / 1 msg (CDN doc)** | **1.3x smaller** |

Every WAH2 inline text bubble is strictly `<= 3,337 chars` (under WhatsApp's `4,096` limit). Anything above `2,500` wire bytes automatically switches to raw binary encrypted `DocumentMessage` attachments (0% Base64 overhead).

## Architecture

```text
  iPhone (LiveContainer, 0 MB general data)                Home Server (T450 Fiber)
┌───────────────────────────────────────────┐           ┌──────────────────────────────────────┐
│ Guest App + WaProxyHook.dylib (pure ObjC) │           │ server/exit_node_v2.py (WAHA webhook)│
│  ├─ NSURLSessionConfiguration -> :8080    │           │  ├─ W2: inline + W2D DocumentMessage │
│  ├─ WKWebsiteDataStore (iOS 17+) -> :8080 │           │  ├─ BATCH demux + per-stream isolation│
│  └─ QUIC / HTTP3 disabled                 │           │  ├─ 1-RTT HTTP_REQ + ad/tracker block│
│                    │                      │ WhatsApp  │  └─ OPEN/DATA/CLOSE TCP CONNECT mux  │
│                    ▼                      │ (24h grp) │                                      │
│ WaTunnelApp (Go whatsmeow + modernc sqlite│ <=======> │  Zstd + 10KB shared wah2.zdict       │
│  ├─ HTTP/CONNECT/SOCKS5 on 127.0.0.1:8080 │   WAH2    │  HMAC-SHA256-128 + TokenBucketPacer  │
│  ├─ Local ETag/max-age LRU cache          │           └──────────────────────────────────────┘
│  └─ BatchCoalescer + TokenBucketPacer     │
└───────────────────────────────────────────┘
```

Splitting `WaProxyHook.dylib` (pure Objective-C, zero Go runtime, zero `SIGURG` signal conflicts) from `WaTunnelApp` (one persistent `whatsmeow` WebSocket) avoids per-app reconnect storms and runtime crashes inside LiveContainer.

## Repository Layout

- `spec/SPEC.md` — Formal WAH2 binary framing specification (11-byte header + Zstd dict + 16-byte HMAC-SHA256-128).
- `dict/` — `train_dict.py` and trained `wah2.zdict` (10,115 bytes, synthetic non-secret corpus).
- `python/wah2.py` — Reference Python WAH2 codec, pacer, and coalescer.
- `python/test_cross_lang.py` — Byte-level Python <-> Go cross-decode verification (including Zstd dict frames).
- `go/` — Pure-Go (zero CGO) implementation (`pkg/wah2`, `pkg/cache`, `pkg/proxy`, `pkg/transport` with `whatsmeow` + `modernc.org/sqlite`, `cmd/watunnel-client`, `mobile` for `gomobile`).
- `server/exit_node_v2.py` — Home exit node with 1-RTT HTTP, ad/tracker blocking, and multiplexed TCP CONNECT.
- `server/test_e2e_loopback.py` — Full in-process E2E loopback test suite.
- `ios/WaProxyHook/` — Pure Objective-C LiveContainer tweak (`WaProxyHook.m`, `build_dylib.sh`, `README.md`).
- `ios/WaTunnelApp/` — SwiftUI iOS 17+ companion app (XcodeGen `project.yml`, monochrome UI, live stats, link-code pairing).
- `bench/bench.py` — Reproducible head-to-head benchmark suite.
- `.github/workflows/ci.yml` — Runs Go/Python/E2E tests on Linux and compiles real arm64 `WaProxyHook.dylib` + `WaTunnelCore.xcframework` on macOS.

## Quickstart

### 1. Run Tests & Benchmark Locally
```bash
python -m pip install zstandard
cd go && go test -v ./... && go build ./... && cd ..
python python/test_cross_lang.py
python server/test_e2e_loopback.py
python bench/bench.py
```

### 2. Run Home Exit Node v2 (T450)
Copy `.env.example` to `.env`, set `WAHA_API_KEY`, `WATUNNEL_CHAT_JID` (recommended: a dedicated 1-person WhatsApp group with 24h disappearing messages), and `WAH2_SECRET`:
```bash
python server/exit_node_v2.py
```

### 3. Run Desktop/CLI Client (Windows / macOS / Linux)
```bash
cd go
go build -o watunnel-client ./cmd/watunnel-client
./watunnel-client -listen 127.0.0.1:8080 -target "120363...@g.us" -secret "$WAH2_SECRET"
```

### 4. iOS / LiveContainer
Download `WaProxyHook.dylib` and `WaTunnelCore.xcframework` from the GitHub Actions artifacts (or build on macOS via `ios/WaProxyHook/build_dylib.sh` and `gomobile bind`), then follow `ios/WaProxyHook/README.md`.

## Ecosystem
- [WaHarness](https://github.com/r0bledas/WaHarness)
- [WaTunnel (v1)](https://github.com/r0bledas/WaTunnel)
- [WAHA-AGY-Bridge](https://github.com/r0bledas/WAHA-AGY-Bridge)
- [WAHA-SSH](https://github.com/r0bledas/WAHA-SSH)
- [ArcSign](https://github.com/r0bledas/ArcSign)

## License
MIT — Raudel Alejandro (2026)
