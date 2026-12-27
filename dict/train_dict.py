#!/usr/bin/env python3
"""Train a shared 24 KB Zstandard dictionary (wah2.zdict) on synthetic non-secret samples.

Covers HTTP headers/JSON REST envelopes, HTML/CSS/JS snippets, and WaHarness RPC shapes.
Never reads any .env, session, or private user files.
"""

import json
import os
import random
import zstandard as zstd

DICT_SIZE = 24 * 1024
OUT_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "wah2.zdict")


def build_samples():
    rng = random.Random(20261227)
    samples = []

    hosts = [
        "api.example.com", "cdn.example.org", "docs.github.com", "api.github.com",
        "portal.university.edu", "nexus.example.edu", "news.ycombinator.com",
        "httpbin.org", "jsonplaceholder.typicode.com", "assets.cloudflare.com",
    ]
    paths = [
        "/api/v1/users/me", "/api/v1/messages?limit=20&offset=0", "/api/v2/courses/450/tasks",
        "/static/app.bundle.js", "/static/main.css", "/index.html", "/api/health",
        "/api/v1/notifications?unread=true", "/v1/search?q=protocol&page=1",
        "/api/v1/items/98421/details", "/favicon.ico", "/api/auth/status",
    ]
    uas = [
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Mobile/15E148 Safari/604.1",
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        "WaTunnel-V2/2.0",
    ]
    ctypes = [
        "application/json; charset=utf-8",
        "text/html; charset=utf-8",
        "text/css; charset=utf-8",
        "application/javascript; charset=utf-8",
        "text/plain; charset=utf-8",
    ]
    cache_ctrls = [
        "public, max-age=3600",
        "public, max-age=86400, immutable",
        "private, max-age=60, must-revalidate",
        "no-cache, no-store, must-revalidate",
    ]

    # 1. HTTP_REQ JSON envelopes (90 samples)
    for i in range(90):
        host = rng.choice(hosts)
        path = rng.choice(paths)
        method = rng.choice(["GET", "GET", "GET", "POST", "HEAD"])
        req = {
            "m": method,
            "u": f"https://{host}{path}",
            "h": {
                "Host": host,
                "User-Agent": rng.choice(uas),
                "Accept": "application/json, text/plain, */*" if method == "POST" else "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                "Accept-Language": "en-US,en;q=0.9,es-MX;q=0.8",
                "Accept-Encoding": "gzip, deflate, br",
                "Connection": "keep-alive",
                "Cache-Control": "no-cache" if i % 4 == 0 else "max-age=0",
            },
        }
        if method == "POST":
            req["h"]["Content-Type"] = "application/json"
            req["b"] = json.dumps({"action": "sync", "client": "ios", "cursor": i * 17, "limit": 25}, separators=(",", ":"))
        samples.append(json.dumps(req, separators=(",", ":")).encode("utf-8"))

    # 2. HTTP_RES metadata + bodies (90 samples)
    for i in range(90):
        status = rng.choice([200, 200, 200, 201, 204, 304, 404])
        ct = rng.choice(ctypes)
        meta = {
            "s": status,
            "r": "OK" if status == 200 else ("Not Modified" if status == 304 else "Status"),
            "h": {
                "Content-Type": ct,
                "Cache-Control": rng.choice(cache_ctrls),
                "ETag": f'"v{i}-{rng.randint(10000,99999)}"',
                "Vary": "Accept-Encoding",
                "Server": rng.choice(["cloudflare", "nginx", "envoy"]),
                "X-Content-Type-Options": "nosniff",
            },
        }
        if "json" in ct:
            body = json.dumps({
                "ok": True,
                "status": "success",
                "page": i % 5 + 1,
                "total": 42,
                "items": [
                    {"id": i * 10 + j, "title": f"Item {j}", "updated_at": f"2026-12-27T17:{j:02d}:00Z", "unread": j == 0}
                    for j in range(rng.randint(2, 6))
                ],
            }, separators=(",", ":"))
        elif "html" in ct:
            body = (
                f'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
                f'<meta name="viewport" content="width=device-width,initial-scale=1">'
                f'<title>Page {i}</title><link rel="stylesheet" href="/static/main.css"></head>'
                f'<body><header class="nav"><a href="/">Home</a><a href="/about">About</a></header>'
                f'<main class="container"><h1>Document {i}</h1><p>Content section with structured text and metadata.</p>'
                f'<script src="/static/app.bundle.js" defer></script></main></body></html>'
            )
        elif "css" in ct:
            body = (
                "body{margin:0;padding:0;font-family:system-ui,-apple-system,sans-serif;background:#fff;color:#111}"
                ".container{max-width:960px;margin:0 auto;padding:16px;display:flex;flex-direction:column;gap:12px}"
                ".btn{display:inline-flex;align-items:center;padding:8px 14px;border:1px solid #222;border-radius:6px}"
            )
        elif "javascript" in ct:
            body = (
                'export async function fetchItems(url, opts = {}) {'
                ' const res = await fetch(url, { headers: { "Accept": "application/json", ...opts.headers } });'
                ' if (!res.ok) throw new Error(`HTTP ${res.status}`);'
                ' return await res.json();'
                '}'
            )
        else:
            body = f"status=ok\nstream_id={i}\ntimestamp=2026-12-27T17:48:00Z\nlatency_ms={rng.randint(15, 250)}\n"
        meta_bytes = json.dumps(meta, separators=(",", ":")).encode("utf-8")
        samples.append(len(meta_bytes).to_bytes(4, "big") + meta_bytes + body.encode("utf-8"))

    # 3. WaHarness RPC_REQ / RPC_RES shapes (80 samples)
    actions = ["bash", "read_file", "edit_file", "write_file", "list_dir", "grep"]
    for i in range(80):
        act = rng.choice(actions)
        req = {
            "id": f"req{i:04x}",
            "action": act,
            "cwd": rng.choice(["/Users/raudel/Projects/app", "/Users/raudel/Downloads", "C:\\waha"]),
            "cmd": rng.choice(["git status", "git diff --stat", "go test ./...", "ls -la", "python3 test.py"]) if act == "bash" else "",
            "path": rng.choice(["src/main.go", "cli/tui.js", "README.md", "pkg/proxy/proxy.go"]) if act != "bash" else "",
            "mode": rng.choice(["build", "plan"]),
        }
        samples.append(json.dumps(req, separators=(",", ":")).encode("utf-8"))
        res = {
            "id": f"req{i:04x}",
            "ok": i % 7 != 0,
            "exit_code": 0 if i % 7 != 0 else 1,
            "dur": round(rng.uniform(0.05, 3.2), 2),
            "stdout": f"PASS ok github.com/example/pkg {rng.uniform(0.01, 0.8):.3f}s\n" * rng.randint(1, 5),
            "stderr": "" if i % 7 != 0 else "Error: command exited with status 1\n",
        }
        samples.append(json.dumps(res, separators=(",", ":")).encode("utf-8"))

    # 4. OPEN / CLOSE / CANCEL control envelopes (40 samples)
    for i in range(40):
        host = rng.choice(hosts)
        port = rng.choice([443, 443, 443, 80, 22])
        samples.append(json.dumps({"host": host, "port": port, "mode": "connect"}, separators=(",", ":")).encode("utf-8"))
        samples.append(json.dumps({"reason": rng.choice(["eof", "reset", "timeout", "cancel"]), "bytes": i * 512}, separators=(",", ":")).encode("utf-8"))

    return samples


def main():
    samples = build_samples()
    zdict = zstd.train_dictionary(DICT_SIZE, samples)
    data = zdict.as_bytes()
    with open(OUT_PATH, "wb") as f:
        f.write(data)
    print(f"[OK] Trained WAH2 dictionary: {OUT_PATH} ({len(data)} bytes, id={zdict.dict_id()}, samples={len(samples)})")


if __name__ == "__main__":
    main()
