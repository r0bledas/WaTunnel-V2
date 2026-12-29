#!/usr/bin/env python3
"""WaTunnel-V2 Exit Node (T450 / Home Fiber) speaking the WAH2 binary protocol.

Features:
- Accepts inline "W2:<b64url>" text frames AND "W2D" binary DocumentMessage attachments via WAHA webhook
- Dedicated group JID support (WATUNNEL_CHAT_JID, e.g., 24h disappearing group) with self-chat fallback
- Per-stream isolation (no shared mutable global context)
- 1-RTT split-HTTP (HTTP_REQ -> HTTP_RES) with built-in ad/tracker host blocklist & ETag/Cache-Control preservation
- Full-duplex multiplexed TCP CONNECT streams (OPEN / DATA / CLOSE) with ordered seq reassembly
- Outbound CoalesceQueue -> BATCH framing -> TokenBucketPacer -> WAHA /api/sendText or /api/sendFile
"""

from __future__ import annotations

import base64
import collections
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import select
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable, Dict, List, Optional, Tuple

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "python"))
import wah2  # noqa: E402

ADBLOCK_DOMAINS = (
    # Google / DoubleClick ads & analytics
    "doubleclick.net",
    "googlesyndication.com",
    "googleadservices.com",
    "google-analytics.com",
    "googletagmanager.com",
    "googletagservices.com",
    "adservice.google.com",
    "pagead2.googlesyndication.com",
    "tpc.googlesyndication.com",
    "fundingchoicesmessages.google.com",
    "analytics.google.com",
    "crashlytics.com",
    "app-measurement.com",
    "firebaseinstallations.googleapis.com",
    "firebaselogging.googleapis.com",
    "firebaselogging-pa.googleapis.com",
    # Social & cross-site trackers
    "connect.facebook.net",
    "pixel.facebook.com",
    "an.facebook.com",
    "analytics.tiktok.com",
    "log-va.tiktokv.com",
    "ads-twitter.com",
    "analytics.twitter.com",
    "ads-api.twitter.com",
    "static.ads-twitter.com",
    "px.ads.linkedin.com",
    "snap.licdn.com",
    "tr.snapchat.com",
    "sc-static.net",
    "ct.pinterest.com",
    "events.reddit.com",
    "events.redditmedia.com",
    # Ad networks & programmatic exchanges
    "adnxs.com",
    "adsrvr.org",
    "adsystem.com",
    "amazon-adsystem.com",
    "aax-us-east.amazon-adsystem.com",
    "scorecardresearch.com",
    "taboola.com",
    "outbrain.com",
    "criteo.com",
    "criteo.net",
    "pubmatic.com",
    "rubiconproject.com",
    "openx.net",
    "casalemedia.com",
    "indexww.com",
    "bidswitch.net",
    "smartadserver.com",
    "media.net",
    "yieldmo.com",
    "sharethrough.com",
    "triplelift.com",
    "3lift.com",
    "teads.tv",
    "zemanta.com",
    "mgid.com",
    "revcontent.com",
    "popads.net",
    "propellerads.com",
    "unityads.unity3d.com",
    "applovin.com",
    "vungle.com",
    "ironsrc.com",
    "chartboost.com",
    "mopub.com",
    "inmobi.com",
    # Mobile & web telemetry / analytics / session replay / attribution
    "sentry.io",
    "bugsnag.com",
    "datadoghq.com",
    "browser-intake-datadoghq.com",
    "newrelic.com",
    "bam.nr-data.net",
    "branch.io",
    "app.link",
    "appsflyer.com",
    "adjust.com",
    "kochava.com",
    "singular.net",
    "segment.io",
    "segment.com",
    "api.segment.io",
    "mixpanel.com",
    "amplitude.com",
    "heapanalytics.com",
    "hotjar.com",
    "fullstory.com",
    "clarity.ms",
    "mouseflow.com",
    "crazyegg.com",
    "braze.com",
    "onesignal.com",
    "quantserve.com",
    "omtrdc.net",
    "demdex.net",
    "everesttech.net",
    "krxd.net",
    "bluekai.com",
    "exelator.com",
    "chartbeat.com",
    "chartbeat.net",
    "parsely.com",
    "optimizely.com",
    "launchdarkly.com",
    "cookielaw.org",
    "onetrust.com",
    "trustarc.com",
    "quantcast.mgr.consensu.org",
)


def _load_dotenv(path: str = ".env") -> None:
    if not os.path.isfile(path):
        return
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


def is_blocked_host(host: str) -> bool:
    h = (host or "").strip().lower().split(":")[0].rstrip(".")
    if not h:
        return False
    for bad in ADBLOCK_DOMAINS:
        if h == bad or h.endswith("." + bad):
            return True
    return False


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class _TcpStream:
    def __init__(self, stream_id: int, chat_id: str, sock: Optional[socket.socket] = None):
        self.stream_id = stream_id
        self.chat_id = chat_id
        self.sock: Optional[socket.socket] = sock
        self.closed = False
        self.tx_seq = 0
        self.rx_next = 0
        self.rx_buf: Dict[int, bytes] = {}
        self.last_ack = 0
        self.lock = threading.Lock()
        self.last_active = time.time()

    def _flush_rx_locked(self) -> None:
        if self.sock is None or self.closed:
            return
        while self.rx_next in self.rx_buf:
            chunk = self.rx_buf.pop(self.rx_next)
            if chunk:
                try:
                    self.sock.sendall(chunk)
                except OSError:
                    self.closed = True
                    return
            self.last_ack = self.rx_next
            self.rx_next = (self.rx_next + 1) & 0xFFFF

    def attach_socket(self, sock: socket.socket) -> bool:
        with self.lock:
            if self.closed:
                try:
                    sock.close()
                except OSError:
                    pass
                return False
            self.sock = sock
            self.last_active = time.time()
            self._flush_rx_locked()
            return not self.closed

    def write_ordered(self, seq: int, data: bytes) -> None:
        with self.lock:
            if self.closed:
                return
            self.last_active = time.time()
            if seq < self.rx_next or seq in self.rx_buf:
                return
            self.rx_buf[seq] = data
            self._flush_rx_locked()

    def next_seq(self) -> int:
        with self.lock:
            s = self.tx_seq
            self.tx_seq = (self.tx_seq + 1) & 0xFFFF
            return s

    def close(self) -> None:
        with self.lock:
            if self.closed:
                return
            self.closed = True
            s = self.sock
            self.sock = None
        if s is not None:
            try:
                s.close()
            except OSError:
                pass


class _ChatOutQueue:
    """Drain-after-pace outbound queue: accumulates up to 2 MB / 128 frames while pacer sleeps."""

    MAX_BATCH_FRAMES = 128
    MAX_BATCH_BYTES = 2 * 1024 * 1024

    def __init__(
        self,
        chat_id: str,
        node: "ExitNodeV2",
        interactive_ms: int,
        bulk_ms: int,
    ):
        self.chat_id = chat_id
        self.node = node
        self.interactive_s = interactive_ms / 1000.0
        self.bulk_s = bulk_ms / 1000.0
        self._cond = threading.Condition()
        self._buf: collections.deque[wah2.Frame] = collections.deque()
        self._bytes = 0
        self._worker = threading.Thread(target=self._run, daemon=True)
        self._worker.start()

    def push(self, frame: wah2.Frame) -> None:
        with self._cond:
            self._buf.append(frame)
            self._bytes += len(frame.payload or b"")
            self._cond.notify()

    def clear(self) -> int:
        with self._cond:
            dropped = len(self._buf)
            self._buf.clear()
            self._bytes = 0
            return dropped

    def wake(self) -> None:
        with self._cond:
            self._cond.notify_all()

    def _run(self) -> None:
        while not self.node._stop.is_set():
            with self._cond:
                while not self._buf and not self.node._stop.is_set():
                    self._cond.wait(timeout=0.5)
                if self.node._stop.is_set():
                    return
                urgent = any(f.flags & wah2.FLAG_URGENT for f in self._buf)
                cur_bytes = self._bytes
                if cur_bytes < 512 * 1024:
                    delay = self.interactive_s if urgent else self.bulk_s
                    deadline = time.monotonic() + delay
                    while not self.node._stop.is_set() and self._bytes < 512 * 1024:
                        rem = deadline - time.monotonic()
                        if rem <= 0:
                            break
                        self._cond.wait(timeout=rem)

            if not self.node.pacer.wait(self.node._stop):
                return

            batch: List[wah2.Frame] = []
            batch_bytes = 0
            with self._cond:
                while self._buf and len(batch) < self.MAX_BATCH_FRAMES:
                    nxt = self._buf[0]
                    sz = len(nxt.payload or b"")
                    if batch and batch_bytes + sz > self.MAX_BATCH_BYTES:
                        break
                    self._buf.popleft()
                    self._bytes = max(0, self._bytes - sz)
                    batch.append(nxt)
                    batch_bytes += sz

            if batch:
                self.node._send_batch(self.chat_id, batch)


class ExitNodeV2:
    """Core WAH2 exit node engine (transport-agnostic for easy E2E loopback testing)."""

    def __init__(
        self,
        codec: wah2.Codec,
        send_text_fn: Callable[[str, str], None],
        send_doc_fn: Callable[[str, bytes, str], None],
        download_media_fn: Optional[Callable[[dict], bytes]] = None,
        allowed_chats: Optional[List[str]] = None,
        adblock: bool = True,
        interactive_ms: int = 50,
        bulk_ms: int = 220,
        pacer_burst: int = 5,
        pacer_interval_s: float = 0.6,
        stream_idle_s: float = 30.0,
    ):
        self.codec = codec
        self.send_text_fn = send_text_fn
        self.send_doc_fn = send_doc_fn
        self.download_media_fn = download_media_fn
        self.allowed_chats = {c.strip() for c in (allowed_chats or []) if c.strip()}
        self.adblock = adblock
        self.pacer = wah2.TokenBucketPacer(burst=pacer_burst, interval_s=pacer_interval_s)
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._streams: Dict[Tuple[str, int], _TcpStream] = {}
        self._out_queues: Dict[str, _ChatOutQueue] = {}
        self._seen_ids: List[str] = []
        self._seen_set = set()
        self._sent_hashes: Dict[str, float] = {}
        self._interactive_ms = interactive_ms
        self._bulk_ms = bulk_ms
        self._stream_idle_s = stream_idle_s
        self._opener = urllib.request.build_opener(_NoRedirectHandler)

        self._tx_seq = 0
        self.stats = {
            "frames_in": 0,
            "frames_out": 0,
            "messages_out": 0,
            "wire_bytes_out": 0,
            "http_reqs": 0,
            "blocked_ads": 0,
            "tcp_streams_opened": 0,
        }

    def close(self) -> None:
        self._stop.set()
        with self._lock:
            streams = list(self._streams.values())
            self._streams.clear()
            queues = list(self._out_queues.values())
        for st in streams:
            st.close()
        for q in queues:
            q.wake()

    def _get_out_queue(self, chat_id: str) -> _ChatOutQueue:
        with self._lock:
            q = self._out_queues.get(chat_id)
            if q is None:
                q = _ChatOutQueue(chat_id, self, self._interactive_ms, self._bulk_ms)
                self._out_queues[chat_id] = q
            return q

    def _enqueue_out(self, chat_id: str, frame: wah2.Frame) -> None:
        self._get_out_queue(chat_id).push(frame)

    def _send_batch(self, chat_id: str, frames: List[wah2.Frame]) -> None:
        if not frames or self._stop.is_set():
            return
        if len(frames) == 1:
            comp = not (frames[0].frame_type == wah2.TYPE_DATA and wah2.looks_incompressible(frames[0].payload))
            wire = self.codec.encode(frames[0], compress=comp)
        else:
            with self._lock:
                self._tx_seq = (self._tx_seq + 1) & 0xFFFF
                bseq = self._tx_seq
            wire = self.codec.encode_batch(frames, stream_id=0, seq=bseq, ack=0)

        kind, packed = wah2.pack_transport(wire)
        wire_hash = hashlib.sha256(wire).hexdigest()
        now = time.time()
        with self._lock:
            self._sent_hashes[wire_hash] = now + 120.0
            if len(self._sent_hashes) > 512:
                self._sent_hashes = {k: v for k, v in self._sent_hashes.items() if v > now}
        try:
            if kind == "text":
                self.send_text_fn(chat_id, packed)  # type: ignore[arg-type]
            else:
                fname = f"w2_{int(time.time() * 1000)}.bin"
                self.send_doc_fn(chat_id, packed, fname)  # type: ignore[arg-type]
            with self._lock:
                self.stats["frames_out"] += len(frames)
                self.stats["messages_out"] += 1
                self.stats["wire_bytes_out"] += len(wire)
        except Exception as exc:
            print(f"[ExitNodeV2] Send error ({kind}): {exc}", flush=True)

    def _mark_seen(self, msg_id: str) -> bool:
        if not msg_id:
            return True
        with self._lock:
            if msg_id in self._seen_set:
                return False
            self._seen_set.add(msg_id)
            self._seen_ids.append(msg_id)
            if len(self._seen_ids) > 512:
                old = self._seen_ids.pop(0)
                self._seen_set.discard(old)
            return True

    def handle_incoming(self, chat_id: str, kind: str, data: str | bytes, msg_id: str = "") -> None:
        if self.allowed_chats and chat_id not in self.allowed_chats:
            return
        if not self._mark_seen(msg_id):
            return
        try:
            wire = wah2.unpack_transport(kind, data)
            wire_hash = hashlib.sha256(wire).hexdigest()
            with self._lock:
                exp = self._sent_hashes.get(wire_hash)
                if exp and exp > time.time():
                    return
            frame = self.codec.decode(wire)
            frames = self.codec.decode_batch(frame)
        except Exception as exc:
            print(f"[ExitNodeV2] Drop invalid frame from {chat_id}: {exc}", flush=True)
            return

        with self._lock:
            self.stats["frames_in"] += len(frames)

        for sub in frames:
            if sub.frame_type == wah2.TYPE_HTTP_REQ:
                threading.Thread(target=self._handle_http_req, args=(chat_id, sub), daemon=True).start()
            elif sub.frame_type == wah2.TYPE_OPEN:
                # Register pending stream synchronously so 0-RTT DATA(seq=0) in the same batch buffers cleanly
                st = self._register_pending_stream(chat_id, sub.stream_id)
                threading.Thread(target=self._handle_open, args=(chat_id, sub, st), daemon=True).start()
            elif sub.frame_type == wah2.TYPE_DATA:
                self._handle_data(chat_id, sub)
            elif sub.frame_type == wah2.TYPE_CANCEL and sub.stream_id == 0:
                self._handle_reset_all(chat_id)
            elif sub.frame_type in (wah2.TYPE_CLOSE, wah2.TYPE_CANCEL):
                self._handle_close(chat_id, sub)

    def _handle_http_req(self, chat_id: str, frame: wah2.Frame) -> None:
        with self._lock:
            self.stats["http_reqs"] += 1
        try:
            req_obj = json.loads(frame.payload.decode("utf-8"))
            method = (req_obj.get("m") or "GET").upper()
            url = req_obj.get("u") or ""
            headers = dict(req_obj.get("h") or {})
            body_b64 = req_obj.get("b") or ""
            body = base64.b64decode(body_b64) if body_b64 else None
        except Exception as exc:
            payload = wah2.pack_http_res(400, {"Content-Type": "text/plain"}, str(exc).encode("utf-8"), "Bad Request")
            self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_HTTP_RES, payload, frame.stream_id, 1, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))
            return

        parsed = urllib.parse.urlparse(url)
        if parsed.scheme not in ("http", "https"):
            payload = wah2.pack_http_res(400, {"Content-Type": "text/plain"}, b"Unsupported scheme", "Bad Request")
            self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_HTTP_RES, payload, frame.stream_id, 1, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))
            return

        if self.adblock and is_blocked_host(parsed.hostname or ""):
            with self._lock:
                self.stats["blocked_ads"] += 1
            payload = wah2.pack_http_res(204, {"X-WaTunnel-Blocked": "adblock"}, b"", "No Content")
            self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_HTTP_RES, payload, frame.stream_id, 1, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))
            return

        # Strip hop-by-hop headers; request identity encoding so WAH2 Zstd compresses once cleanly
        clean_headers = {}
        for k, v in headers.items():
            kl = k.lower()
            if kl in ("host", "content-length", "connection", "proxy-connection", "accept-encoding", "transfer-encoding"):
                continue
            clean_headers[k] = v
        clean_headers["Accept-Encoding"] = "identity"

        req = urllib.request.Request(url, data=body, headers=clean_headers, method=method)
        try:
            with self._opener.open(req, timeout=25) as resp:
                status = resp.status
                reason = resp.reason or "OK"
                resp_headers = {k: v for k, v in resp.headers.items() if k.lower() not in ("transfer-encoding", "content-encoding", "connection")}
                resp_body = resp.read()
        except urllib.error.HTTPError as he:
            status = he.code
            reason = he.reason or "Error"
            resp_headers = {k: v for k, v in he.headers.items() if k.lower() not in ("transfer-encoding", "content-encoding", "connection")}
            resp_body = he.read() if he.fp else b""
        except Exception as exc:
            status = 502
            reason = "Bad Gateway"
            resp_headers = {"Content-Type": "text/plain"}
            resp_body = f"ExitNodeV2 upstream error: {exc}".encode("utf-8")

        resp_headers["Content-Length"] = str(len(resp_body))
        payload = wah2.pack_http_res(status, resp_headers, resp_body, reason)
        self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_HTTP_RES, payload, frame.stream_id, 1, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))

    def _register_pending_stream(self, chat_id: str, stream_id: int) -> _TcpStream:
        key = (chat_id, stream_id)
        st = _TcpStream(stream_id, chat_id, sock=None)
        with self._lock:
            old = self._streams.pop(key, None)
            self._streams[key] = st
        if old:
            old.close()
        return st

    def _handle_open(self, chat_id: str, frame: wah2.Frame, st: Optional[_TcpStream] = None) -> None:
        key = (chat_id, frame.stream_id)
        if st is None:
            st = self._register_pending_stream(chat_id, frame.stream_id)
        try:
            info = json.loads(frame.payload.decode("utf-8"))
            host = (info.get("host") or "").strip()
            port = int(info.get("port") or 443)
        except Exception:
            with self._lock:
                if self._streams.get(key) is st:
                    self._streams.pop(key, None)
            st.close()
            self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_CLOSE, b'{"reason":"bad_open"}', frame.stream_id, 0, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))
            return

        if self.adblock and is_blocked_host(host):
            with self._lock:
                if self._streams.get(key) is st:
                    self._streams.pop(key, None)
                self.stats["blocked_ads"] += 1
            st.close()
            self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_CLOSE, b'{"reason":"adblock"}', frame.stream_id, 0, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))
            return

        try:
            sock = socket.create_connection((host, port), timeout=15)
            sock.settimeout(None)
        except OSError as exc:
            with self._lock:
                if self._streams.get(key) is st:
                    self._streams.pop(key, None)
            st.close()
            err_b = json.dumps({"reason": f"connect_failed:{exc}"}, separators=(",", ":")).encode("utf-8")
            self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_CLOSE, err_b, frame.stream_id, 0, frame.seq, wah2.FLAG_FIN | wah2.FLAG_URGENT))
            return

        if not st.attach_socket(sock):
            with self._lock:
                if self._streams.get(key) is st:
                    self._streams.pop(key, None)
            return

        with self._lock:
            self.stats["tcp_streams_opened"] += 1

        # Ack OPEN with seq=0 WITHOUT consuming st.next_seq() so the first TYPE_DATA carries seq=0
        # (matching Go proxy.go writeOrderedStream which expects rxNext starting at 0).
        self._enqueue_out(chat_id, wah2.Frame(wah2.TYPE_OPEN, b'{"ok":true}', frame.stream_id, 0, frame.seq, wah2.FLAG_URGENT))
        threading.Thread(target=self._tcp_pump, args=(key, st), daemon=True).start()

    def _tcp_pump(self, key: Tuple[str, int], st: _TcpStream) -> None:
        suppress_close = False
        sock = st.sock
        if sock is None:
            return
        try:
            while not self._stop.is_set() and not st.closed:
                rlist, _, _ = select.select([sock], [], [], 0.5)
                if not rlist:
                    if self._stream_idle_s > 0 and (time.time() - st.last_active) > self._stream_idle_s:
                        break
                    continue
                first = sock.recv(65536)
                if not first:
                    break
                # Opportunistically drain any immediately ready bytes up to 256 KB into one DATA frame
                parts = [first]
                total = len(first)
                while total < 262144 and not st.closed:
                    r2, _, _ = select.select([sock], [], [], 0.0)
                    if not r2:
                        break
                    more = sock.recv(65536)
                    if not more:
                        st.close()
                        break
                    parts.append(more)
                    total += len(more)
                chunk = b"".join(parts) if len(parts) > 1 else first
                st.last_active = time.time()
                self._enqueue_out(
                    st.chat_id,
                    wah2.Frame(wah2.TYPE_DATA, chunk, st.stream_id, st.next_seq(), st.last_ack),
                )
        except OSError:
            pass
        finally:
            was_closed = st.closed
            st.close()
            with self._lock:
                if self._streams.get(key) is st:
                    self._streams.pop(key, None)
                else:
                    suppress_close = was_closed
            if not suppress_close and not self._stop.is_set():
                self._enqueue_out(
                    st.chat_id,
                    wah2.Frame(wah2.TYPE_CLOSE, b'{"reason":"eof"}', st.stream_id, st.next_seq(), st.last_ack, wah2.FLAG_FIN),
                )

    def _handle_data(self, chat_id: str, frame: wah2.Frame) -> None:
        with self._lock:
            st = self._streams.get((chat_id, frame.stream_id))
        if not st:
            return
        st.write_ordered(frame.seq, frame.payload)

    def _handle_close(self, chat_id: str, frame: wah2.Frame) -> None:
        with self._lock:
            st = self._streams.pop((chat_id, frame.stream_id), None)
        if st:
            st.close()

    def _handle_reset_all(self, chat_id: str) -> None:
        to_close: List[_TcpStream] = []
        with self._lock:
            keys = [k for k in self._streams.keys() if k[0] == chat_id]
            for k in keys:
                st = self._streams.pop(k, None)
                if st:
                    to_close.append(st)
            q = self._out_queues.get(chat_id)
        for st in to_close:
            st.close()
        dropped = q.clear() if q else 0
        print(f"[ExitNodeV2] RESET_ALL for {chat_id}: closed {len(to_close)} streams, dropped {dropped} queued frames", flush=True)


def _make_waha_senders(waha_url: str, api_key: str, session: str):
    waha_url = waha_url.rstrip("/")

    def send_text(chat_id: str, text: str) -> None:
        body = json.dumps({"session": session, "chatId": chat_id, "text": text}).encode("utf-8")
        req = urllib.request.Request(
            f"{waha_url}/api/sendText",
            data=body,
            headers={"Content-Type": "application/json", "X-Api-Key": api_key},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=20):
            pass

    def send_doc(chat_id: str, data: bytes, filename: str) -> None:
        body = json.dumps({
            "session": session,
            "chatId": chat_id,
            "caption": wah2.DOC_CAPTION,
            "file": {
                "mimetype": "application/octet-stream",
                "filename": filename,
                "data": base64.b64encode(data).decode("ascii"),
            },
        }).encode("utf-8")
        req = urllib.request.Request(
            f"{waha_url}/api/sendFile",
            data=body,
            headers={"Content-Type": "application/json", "X-Api-Key": api_key},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=45):
            pass

    def download_media(media_dict: dict) -> bytes:
        url = (media_dict.get("url") or "").strip()
        if not url:
            raise ValueError("Missing media URL")
        parsed = urllib.parse.urlsplit(url)
        if parsed.hostname in ("localhost", "127.0.0.1", "waha", "0.0.0.0"):
            path_q = parsed.path + (f"?{parsed.query}" if parsed.query else "")
            url = f"{waha_url}{path_q}"
        req = urllib.request.Request(url, headers={"X-Api-Key": api_key})
        with urllib.request.urlopen(req, timeout=45) as resp:
            return resp.read()

    return send_text, send_doc, download_media


def run_server() -> None:
    _load_dotenv(os.path.join(ROOT, ".env"))
    _load_dotenv(os.path.join(os.path.dirname(ROOT), ".env"))
    _load_dotenv()
    waha_url = os.environ.get("WAHA_URL", "http://localhost:3001")
    api_key = os.environ.get("WAHA_API_KEY", "")
    session = os.environ.get("WAHA_SESSION", "default")
    port = int(os.environ.get("WATUNNEL_PORT", "5066"))
    chat_jid = os.environ.get("WATUNNEL_CHAT_JID", "").strip()
    secret = os.environ.get("WAH2_SECRET", "").encode("utf-8")
    adblock = os.environ.get("WATUNNEL_ADBLOCK", "1").lower() not in ("0", "false", "no")

    send_text, send_doc, download_media = _make_waha_senders(waha_url, api_key, session)
    codec = wah2.Codec(secret=secret, dict_bytes=wah2.load_default_dict())
    allowed = [chat_jid] if chat_jid else []
    node = ExitNodeV2(
        codec=codec,
        send_text_fn=send_text,
        send_doc_fn=send_doc,
        download_media_fn=download_media,
        allowed_chats=allowed,
        adblock=adblock,
    )

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            body = json.dumps({"status": "running", "service": "WaTunnel-V2-ExitNode", "stats": node.stats}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"status":"ok"}')
            try:
                event = json.loads(raw.decode("utf-8", errors="replace"))
            except Exception:
                return
            payload = event.get("payload") or {}
            chat_id = payload.get("from") or payload.get("to") or ""
            msg_id = str(payload.get("id") or "")
            body_text = (payload.get("body") or "").strip()
            has_media = bool(payload.get("hasMedia"))
            media_dict = payload.get("media") if has_media else None

            if body_text.startswith(wah2.INLINE_PREFIX):
                threading.Thread(
                    target=node.handle_incoming,
                    args=(chat_id, "text", body_text, msg_id),
                    daemon=True,
                ).start()
            elif has_media and media_dict and body_text == wah2.DOC_CAPTION:
                def _dl_and_handle():
                    try:
                        blob = node.download_media_fn(media_dict)  # type: ignore[misc]
                        node.handle_incoming(chat_id, "doc", blob, msg_id)
                    except Exception as exc:
                        print(f"[ExitNodeV2] Media download failed: {exc}", flush=True)
                threading.Thread(target=_dl_and_handle, daemon=True).start()

        def log_message(self, format, *args):
            pass

    print(f"[ExitNodeV2] Listening on 127.0.0.1:{port} (adblock={adblock}, hmac={'on' if secret else 'off'})", flush=True)
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        node.close()


if __name__ == "__main__":
    run_server()
