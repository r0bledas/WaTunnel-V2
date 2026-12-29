#!/usr/bin/env python3
"""In-process E2E loopback test for ExitNodeV2 (zero real WhatsApp traffic)."""

import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import socket
import sys
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "python"))
sys.path.insert(0, os.path.join(ROOT, "server"))
import wah2  # noqa: E402
import exit_node_v2  # noqa: E402


def _start_http_fixture():
    large_body = ("WAH2 large payload line for CDN DocumentMessage tier test!\n" * 400).encode("utf-8")

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/small":
                b = json.dumps({"ok": True, "path": "/small"}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("ETag", '"small-v1"')
                self.send_header("Cache-Control", "public, max-age=300")
                self.end_headers()
                self.wfile.write(b)
            elif self.path == "/large":
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.end_headers()
                self.wfile.write(large_body)
            elif self.path.startswith("/item/"):
                b = json.dumps({"item": self.path.rsplit("/", 1)[-1]}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b)
            else:
                self.send_response(404)
                self.end_headers()

        def do_POST(self):
            n = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(n)
            self.send_response(201)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"echo": body.decode("utf-8")}).encode("utf-8"))

        def log_message(self, format, *args):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, port, large_body


def _start_tcp_echo():
    ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    ls.bind(("127.0.0.1", 0))
    ls.listen(5)
    port = ls.getsockname()[1]

    def _serve():
        while True:
            try:
                conn, _ = ls.accept()
            except OSError:
                return
            def _handle(c):
                try:
                    while True:
                        d = c.recv(4096)
                        if not d:
                            break
                        c.sendall(b"ECHO:" + d)
                except OSError:
                    pass
                finally:
                    c.close()
            threading.Thread(target=_handle, args=(conn,), daemon=True).start()

    threading.Thread(target=_serve, daemon=True).start()
    return ls, port


def main():
    http_srv, http_port, large_body = _start_http_fixture()
    echo_sock, echo_port = _start_tcp_echo()

    codec = wah2.Codec(secret=b"e2e-test-secret", dict_bytes=wah2.load_default_dict())
    chat = "120363000000000000@g.us"
    got_lock = threading.Lock()
    got_frames = []
    got_tiers = []
    got_event = threading.Event()

    def _capture(kind, payload):
        wire = wah2.unpack_transport(kind, payload)
        outer = codec.decode(wire)
        subs = codec.decode_batch(outer)
        with got_lock:
            got_tiers.append(kind)
            got_frames.extend(subs)
        got_event.set()

    node = exit_node_v2.ExitNodeV2(
        codec=codec,
        send_text_fn=lambda cid, txt: _capture("text", txt),
        send_doc_fn=lambda cid, data, _fn: _capture("doc", data),
        allowed_chats=[chat],
        adblock=True,
        interactive_ms=30,
        bulk_ms=50,
        pacer_burst=10,
        pacer_interval_s=0.05,
    )

    try:
        # 1. Batch of 5 concurrent HTTP requests + 1 ad-block request + 1 POST
        reqs = [
            wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps({"m": "GET", "u": f"http://127.0.0.1:{http_port}/small", "h": {}}).encode(), stream_id=1, seq=1),
            wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps({"m": "GET", "u": f"http://127.0.0.1:{http_port}/item/1", "h": {}}).encode(), stream_id=2, seq=1),
            wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps({"m": "GET", "u": f"http://127.0.0.1:{http_port}/item/2", "h": {}}).encode(), stream_id=3, seq=1),
            wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps({"m": "POST", "u": f"http://127.0.0.1:{http_port}/echo", "h": {"Content-Type": "text/plain"}, "b": base64.b64encode(b"hola").decode()}).encode(), stream_id=4, seq=1),
            wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps({"m": "GET", "u": "https://doubleclick.net/ad.js", "h": {}}).encode(), stream_id=5, seq=1),
        ]
        batch_wire = codec.encode_batch(reqs, stream_id=0, seq=1, ack=0)
        kind, packed = wah2.pack_transport(batch_wire)
        node.handle_incoming(chat, kind, packed, msg_id="m1")

        deadline = time.time() + 5.0
        while time.time() < deadline:
            with got_lock:
                if len({f.stream_id for f in got_frames}) >= 5:
                    break
            time.sleep(0.05)

        by_sid = {f.stream_id: f for f in got_frames}
        assert len(by_sid) == 5, f"Expected 5 HTTP responses, got {by_sid.keys()}"

        m1, b1 = wah2.unpack_http_res(by_sid[1].payload)
        assert m1["s"] == 200 and m1["h"].get("ETag") == '"small-v1"' and json.loads(b1)["ok"] is True
        m4, b4 = wah2.unpack_http_res(by_sid[4].payload)
        assert m4["s"] == 201 and json.loads(b4)["echo"] == "hola"
        m5, _ = wah2.unpack_http_res(by_sid[5].payload)
        assert m5["s"] == 204 and m5["h"].get("X-WaTunnel-Blocked") == "adblock"
        print("[OK] BATCH 1-RTT HTTP GET/POST/ETag/AdBlock passed")

        # 2. Large incompressible-ish payload triggering DocumentMessage CDN tier (>2500B wire)
        with got_lock:
            got_frames.clear()
            got_tiers.clear()
        # Use pseudo-random text so compressed wire size exceeds 2500 bytes
        import random
        rng = random.Random(42)
        incomp_text = "".join(rng.choice("abcdef0123456789") for _ in range(10000))
        # Test real /large endpoint first
        big_req = wah2.Frame(wah2.TYPE_HTTP_REQ, json.dumps({"m": "GET", "u": f"http://127.0.0.1:{http_port}/large", "h": {}}).encode(), stream_id=10, seq=1, flags=wah2.FLAG_URGENT)
        bw = codec.encode(big_req)
        bk, bp = wah2.pack_transport(bw)
        node.handle_incoming(chat, bk, bp, msg_id="m2")
        deadline = time.time() + 5.0
        while time.time() < deadline:
            with got_lock:
                if any(f.stream_id == 10 for f in got_frames):
                    break
            time.sleep(0.05)
        f10 = next(f for f in got_frames if f.stream_id == 10)
        m10, b10 = wah2.unpack_http_res(f10.payload)
        assert m10["s"] == 200 and b10 == large_body, f"Large body mismatch: {len(b10)} vs {len(large_body)}"
        print(f"[OK] Large HTTP response ({len(b10)} bytes raw) passed via tier={got_tiers[-1]}")

        # 3. Full-duplex TCP CONNECT echo stream (OPEN -> DATA -> ECHO -> CLOSE)
        with got_lock:
            got_frames.clear()
        open_f = wah2.Frame(wah2.TYPE_OPEN, json.dumps({"host": "127.0.0.1", "port": echo_port, "mode": "connect"}).encode(), stream_id=20, seq=0, flags=wah2.FLAG_URGENT)
        ok_k, ok_p = wah2.pack_transport(codec.encode(open_f))
        node.handle_incoming(chat, ok_k, ok_p, msg_id="m3")
        time.sleep(0.15)
        data_f = wah2.Frame(wah2.TYPE_DATA, b"ping-wah2", stream_id=20, seq=0)
        dk, dp = wah2.pack_transport(codec.encode(data_f))
        node.handle_incoming(chat, dk, dp, msg_id="m4")
        deadline = time.time() + 4.0
        echoed = b""
        while time.time() < deadline:
            with got_lock:
                for f in got_frames:
                    if f.stream_id == 20 and f.frame_type == wah2.TYPE_DATA:
                        echoed += f.payload
                if b"ECHO:ping-wah2" in echoed:
                    break
            time.sleep(0.05)
        assert b"ECHO:ping-wah2" in echoed, f"Expected TCP echo, got {echoed!r}"
        close_f = wah2.Frame(wah2.TYPE_CLOSE, b"{}", stream_id=20, seq=1)
        ck, cp = wah2.pack_transport(codec.encode(close_f))
        node.handle_incoming(chat, ck, cp, msg_id="m5")
        print("[OK] Multiplexed TCP CONNECT OPEN/DATA/CLOSE echo passed")

        # 4. 0-RTT single-batch OPEN + DATA(seq=0) arriving together
        with got_lock:
            got_frames.clear()
        z_open = wah2.Frame(wah2.TYPE_OPEN, json.dumps({"host": "127.0.0.1", "port": echo_port, "mode": "connect"}).encode(), stream_id=21, seq=0, flags=wah2.FLAG_URGENT)
        z_data = wah2.Frame(wah2.TYPE_DATA, b"zero-rtt-clienthello", stream_id=21, seq=0, flags=wah2.FLAG_URGENT)
        zk, zp = wah2.pack_transport(codec.encode_batch([z_open, z_data], stream_id=0, seq=2, ack=0))
        node.handle_incoming(chat, zk, zp, msg_id="m6")
        deadline = time.time() + 4.0
        z_echoed = b""
        while time.time() < deadline:
            with got_lock:
                for f in got_frames:
                    if f.stream_id == 21 and f.frame_type == wah2.TYPE_DATA:
                        z_echoed += f.payload
                if b"ECHO:zero-rtt-clienthello" in z_echoed:
                    break
            time.sleep(0.05)
        assert b"ECHO:zero-rtt-clienthello" in z_echoed, f"Expected 0-RTT echo, got {z_echoed!r}"
        z_close = wah2.Frame(wah2.TYPE_CLOSE, b"{}", stream_id=21, seq=1)
        zck, zcp = wah2.pack_transport(codec.encode(z_close))
        node.handle_incoming(chat, zck, zcp, msg_id="m7")
        print("[OK] 0-RTT single-batch OPEN + DATA(seq=0) echo passed")
        print("[OK] ExitNodeV2 stats:", node.stats)
    finally:
        node.close()
        http_srv.shutdown()
        echo_sock.close()


if __name__ == "__main__":
    main()
