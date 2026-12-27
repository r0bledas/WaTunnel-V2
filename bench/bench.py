#!/usr/bin/env python3
"""Head-to-head benchmark: WaHarness v1 vs WaTunnel v1 vs WAH2 (WaTunnel-V2)."""

import base64
import gzip
import hashlib
import hmac
import json
import math
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "python"))
import wah2  # noqa: E402

SECRET = b"benchmark-shared-secret"
WA_TEXT_LIMIT = 4096
RTT_S = 1.0


def _wah_v1_measure(prefix: str, payload_obj, chunk_chars: int = 10000, extra_acks: int = 0):
    """Simulate WaHarness v1: JSON-in-JSON + 64-hex HMAC + 10k chunks + heartbeat ACKs."""
    dumped = json.dumps(payload_obj, ensure_ascii=False)
    sig = hmac.new(SECRET, dumped.encode("utf-8"), hashlib.sha256).hexdigest()
    if len(dumped) <= chunk_chars:
        msg = prefix + json.dumps({"p": dumped, "s": sig}, ensure_ascii=False)
        msgs = [msg]
    else:
        chunks = [dumped[i : i + chunk_chars] for i in range(0, len(dumped), chunk_chars)]
        msgs = [
            "!WAH_CHUNK:" + json.dumps({"id": "abcd1234", "prefix": prefix, "idx": i, "total": len(chunks), "data": ch}, ensure_ascii=False)
            for i, ch in enumerate(chunks)
        ]
    total_bytes = sum(len(m.encode("utf-8")) for m in msgs) + extra_acks * 78
    max_len = max(len(m) for m in msgs)
    return total_bytes, len(msgs) + extra_acks, max_len


def _wtun_v1_measure(payload_obj, max_inline_gz: int = 18000):
    """Simulate WaTunnel v1: gzip + Base64-in-JSON (18k inline threshold)."""
    gz = gzip.compress(json.dumps(payload_obj).encode("utf-8"), compresslevel=6)
    if len(gz) <= max_inline_gz:
        msg = "!WTUN_RES:" + json.dumps({"id": "abcd1234", "gz_b64": base64.b64encode(gz).decode("ascii")})
        return len(msg.encode("utf-8")), 1, len(msg)
    # DocumentMessage fallback (~250B metadata + raw gz)
    return len(gz) + 250, 1, 120


def _wah2_measure_single(codec: wah2.Codec, frame: wah2.Frame):
    wire = codec.encode(frame, compress=True)
    kind, packed = wah2.pack_transport(wire)
    if kind == "text":
        return len(packed.encode("utf-8")), 1, len(packed), "text"
    return len(packed) + 220, 1, 3, "doc"


def _wah2_measure_batch(codec: wah2.Codec, frames):
    wire = codec.encode_batch(frames, stream_id=0, seq=1, ack=0)
    kind, packed = wah2.pack_transport(wire)
    if kind == "text":
        return len(packed.encode("utf-8")), 1, len(packed), "text"
    return len(packed) + 220, 1, 3, "doc"


def main():
    zdict = wah2.load_default_dict()
    codec = wah2.Codec(secret=SECRET, dict_bytes=zdict)

    # 1. Small RPC tool call (~500 B JSON)
    rpc_obj = {
        "id": "a1b2c3d4",
        "action": "read_file",
        "cwd": "/Users/raudel/Projects/WaHarness",
        "path": "cli/transport.js",
        "mode": "build",
        "cmd": "",
        "meta": {"client": "macos", "version": "1.3.5", "note": "check chunking and HMAC overhead"},
    }
    rpc_bytes = json.dumps(rpc_obj, separators=(",", ":")).encode("utf-8")

    # 2. Medium code file (~12 KB Python/JS)
    code_text = (
        "import json, socket, threading\n"
        "def forward_request(host, port, headers, body=b''):\n"
        "    with socket.create_connection((host, port), timeout=15) as sock:\n"
        "        sock.sendall(f'GET / HTTP/1.1\\r\\nHost: {host}\\r\\nConnection: close\\r\\n\\r\\n'.encode())\n"
        "        chunks = []\n"
        "        while (buf := sock.recv(8192)):\n"
        "            chunks.append(buf)\n"
        "        return b''.join(chunks)\n\n"
    ) * 34
    code_obj = {"id": "code01", "ok": True, "exit_code": 0, "stdout": code_text, "stderr": ""}
    code_bytes = json.dumps(code_obj, separators=(",", ":")).encode("utf-8")

    # 3. Webpage bundle (~150 KB HTML + CSS + JS)
    web_html = (
        "<!DOCTYPE html><html lang='en'><head><meta charset='utf-8'><title>App</title>"
        "<style>body{font-family:system-ui;margin:0;padding:16px}.card{border:1px solid #ddd;padding:12px;margin:8px 0}</style>"
        "</head><body>"
        + "".join(f"<article class='card'><h2>Article {i}</h2><p>Summary text about networking, compression, and caching for item {i}.</p><a href='/p/{i}'>Read more</a></article>" for i in range(900))
        + "<script>async function load(){const r=await fetch('/api/items');return r.json();}</script></body></html>"
    )
    web_obj = {"status": 200, "headers": {"Content-Type": "text/html; charset=utf-8", "Cache-Control": "public, max-age=300"}, "body": web_html}
    web_res_bytes = wah2.pack_http_res(200, web_obj["headers"], web_html.encode("utf-8"), "OK")

    # 4. 10 concurrent mobile API requests
    api_reqs = [
        {
            "m": "GET",
            "u": f"https://api.example.com/api/v1/items/{i}?limit=20&offset=0",
            "h": {
                "Host": "api.example.com",
                "User-Agent": "WaTunnel-V2/2.0",
                "Accept": "application/json",
                "Accept-Encoding": "gzip, deflate, br",
                "Connection": "keep-alive",
            },
        }
        for i in range(10)
    ]

    # 5. 50 KB incompressible JPEG
    jpg_bytes = b"\xff\xd8\xff\xe0\x00\x10JFIF" + os.urandom(50 * 1024 - 10)
    jpg_obj = {"status": 200, "ct": "image/jpeg", "body_b64": base64.b64encode(jpg_bytes).decode("ascii")}

    workloads = [
        ("1. Small RPC (350B JSON + 2 ACKs)", _wah_v1_measure("!WAH_RPC_REQ:", rpc_obj, extra_acks=2), _wtun_v1_measure(rpc_obj), _wah2_measure_single(codec, wah2.Frame(wah2.TYPE_RPC_REQ, rpc_bytes, 1, 1, 0))),
        ("2. Code file read (12KB)", _wah_v1_measure("!WAH_TOOL_RES:", code_obj, extra_acks=1), _wtun_v1_measure(code_obj), _wah2_measure_single(codec, wah2.Frame(wah2.TYPE_RPC_RES, code_bytes, 2, 1, 1))),
        ("3. Webpage bundle (150KB HTML)", _wah_v1_measure("!WAH_DONE:", web_obj, extra_acks=6), _wtun_v1_measure(web_obj), _wah2_measure_single(codec, wah2.Frame(wah2.TYPE_HTTP_RES, web_res_bytes, 3, 1, 1))),
        (
            "4. 10 concurrent API calls",
            (
                sum(_wah_v1_measure("!WAH_PROMPT:", r)[0] for r in api_reqs),
                sum(_wah_v1_measure("!WAH_PROMPT:", r)[1] for r in api_reqs),
                max(_wah_v1_measure("!WAH_PROMPT:", r)[2] for r in api_reqs),
            ),
            (
                sum(_wtun_v1_measure(r)[0] for r in api_reqs),
                sum(_wtun_v1_measure(r)[1] for r in api_reqs),
                max(_wtun_v1_measure(r)[2] for r in api_reqs),
            ),
            _wah2_measure_batch(
                codec,
                [wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps(r, separators=(",", ":")).encode("utf-8"), i + 1, 1, 0) for i, r in enumerate(api_reqs)],
            ),
        ),
        ("5. 50KB JPEG (already compressed)", _wah_v1_measure("!WAH_DONE:", jpg_obj), _wtun_v1_measure(jpg_obj), _wah2_measure_single(codec, wah2.Frame(wah2.TYPE_HTTP_RES, wah2.pack_http_res(200, {"Content-Type": "image/jpeg"}, jpg_bytes, "OK"), 5, 1, 1))),
    ]

    print(f"{'Workload':<34} | {'WAH1 bytes/msgs/max':<22} | {'WTUN1 bytes/msgs/max':<22} | {'WAH2 bytes/msgs/max/tier':<26} | {'vs WAH1':<10}")
    print("-" * 124)
    for name, w1, wt1, w2 in workloads:
        w1_b, w1_m, w1_max = w1
        wt_b, wt_m, wt_max = wt1
        w2_b, w2_m, w2_max, w2_tier = w2
        ratio = w1_b / max(1, w2_b)
        assert w2_tier == "doc" or w2_max <= WA_TEXT_LIMIT, f"WAH2 exceeded 4096 chars: {w2_max}"
        print(
            f"{name:<34} | {w1_b:>6}B / {w1_m:>2}m / {w1_max:>6}c | "
            f"{wt_b:>6}B / {wt_m:>2}m / {wt_max:>6}c | "
            f"{w2_b:>6}B / {w2_m:>2}m / {w2_max:>4}c ({w2_tier:<4}) | "
            f"{ratio:>5.1f}x smaller"
        )
    print("\nAll WAH2 inline text frames strictly <= 4,096 chars. Large frames use raw binary CDN DocumentMessage.")
    # Note estimated wall time for workload 4 (10 concurrent calls at 1.0s RTT + 1.5s pacer)
    print(f"Estimated time for 10 concurrent API calls (1.5s anti-ban pacer): WAH1/WTUN1 ~{10 * 1.5:.1f}s vs WAH2 ~{1 * RTT_S:.1f}s (1 batched message).")


if __name__ == "__main__":
    main()
