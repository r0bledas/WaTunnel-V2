#!/usr/bin/env python3
"""WAH2 binary framing codec, transport tier packer, rate pacer, and batch coalescer.

Byte-for-byte compatible with go/pkg/wah2/frame.go.
"""

from __future__ import annotations

import base64
import collections
from dataclasses import dataclass
import hashlib
import hmac
import io
import json
import os
import struct
import threading
import time
from typing import Callable, List, Optional, Tuple

import zstandard as zstd

VERSION = 0x02
HEADER_FMT = "!BBBIHH"
HEADER_LEN = struct.calcsize(HEADER_FMT)  # 11 bytes
MAC_LEN = 16
INLINE_MAX_BYTES = 2500
INLINE_PREFIX = "W2:"
DOC_CAPTION = "W2D"

# Frame types
TYPE_OPEN = 0x01
TYPE_DATA = 0x02
TYPE_CLOSE = 0x03
TYPE_BATCH = 0x04
TYPE_HTTP_REQ = 0x05
TYPE_HTTP_RES = 0x06
TYPE_RPC_REQ = 0x07
TYPE_RPC_RES = 0x08
TYPE_CANCEL = 0x09

TYPE_NAMES = {
    TYPE_OPEN: "OPEN",
    TYPE_DATA: "DATA",
    TYPE_CLOSE: "CLOSE",
    TYPE_BATCH: "BATCH",
    TYPE_HTTP_REQ: "HTTP_REQ",
    TYPE_HTTP_RES: "HTTP_RES",
    TYPE_RPC_REQ: "RPC_REQ",
    TYPE_RPC_RES: "RPC_RES",
    TYPE_CANCEL: "CANCEL",
}

# Header flags
FLAG_ZSTD = 0x01
FLAG_DICT = 0x02
FLAG_FIN = 0x04
FLAG_URGENT = 0x08

# Magic prefixes of already-compressed binary formats (skip Zstd CPU burn)
_INCOMPRESSIBLE_MAGIC = (
    b"\xff\xd8\xff",              # JPEG
    b"\x89PNG\r\n\x1a\n",         # PNG
    b"GIF87a", b"GIF89a",         # GIF
    b"\x1f\x8b",                  # GZIP
    b"\x28\xb5\x2f\xfd",          # ZSTD
    b"PK\x03\x04",                # ZIP / DOCX / APK
    b"BZh",                       # BZIP2
    b"\xfd7zXZ\x00",              # XZ
)

DEFAULT_DICT_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "dict",
    "wah2.zdict",
)


def looks_incompressible(data: bytes) -> bool:
    if len(data) < 8:
        return False
    # TLS record headers (ChangeCipherSpec 0x14, Alert 0x15, Handshake 0x16, AppData 0x17 + TLS 1.0-1.3 0x03 0x00..0x04)
    if data[0] in (0x14, 0x15, 0x16, 0x17) and data[1] == 0x03 and data[2] <= 0x04:
        return True
    for magic in _INCOMPRESSIBLE_MAGIC:
        if data.startswith(magic):
            return True
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return True
    if len(data) >= 12 and data[4:8] == b"ftyp":
        return True
    return False


def load_default_dict() -> Optional[bytes]:
    if os.path.isfile(DEFAULT_DICT_PATH):
        with open(DEFAULT_DICT_PATH, "rb") as f:
            return f.read()
    return None


@dataclass
class Frame:
    frame_type: int
    payload: bytes = b""
    stream_id: int = 0
    seq: int = 0
    ack: int = 0
    flags: int = 0


def pack_http_res(status: int, headers: dict, body: bytes, reason: str = "") -> bytes:
    """Pack HTTP_RES as [4B meta_len][meta_json_utf8][raw_body_bytes]."""
    meta = {"s": int(status), "h": dict(headers or {})}
    if reason:
        meta["r"] = reason
    meta_bytes = json.dumps(meta, separators=(",", ":")).encode("utf-8")
    return struct.pack("!I", len(meta_bytes)) + meta_bytes + (body or b"")


def unpack_http_res(payload: bytes) -> Tuple[dict, bytes]:
    if len(payload) < 4:
        raise ValueError("HTTP_RES payload too short")
    (meta_len,) = struct.unpack("!I", payload[:4])
    if 4 + meta_len > len(payload):
        raise ValueError("HTTP_RES metadata length out of bounds")
    meta = json.loads(payload[4 : 4 + meta_len].decode("utf-8"))
    body = payload[4 + meta_len :]
    return meta, body


class Codec:
    """WAH2 binary frame encoder/decoder with optional Zstd dictionary & HMAC-SHA256-128."""

    def __init__(self, secret: bytes = b"", dict_bytes: Optional[bytes] = None, level: int = 3):
        if isinstance(secret, str):
            secret = secret.encode("utf-8")
        self.secret = secret
        self.dict_bytes = dict_bytes
        self.level = level
        self._zstd_lock = threading.Lock()
        self._zdict = zstd.ZstdCompressionDict(dict_bytes) if dict_bytes else None
        self._cctx_plain = zstd.ZstdCompressor(level=level)
        self._dctx_plain = zstd.ZstdDecompressor()
        self._cctx_dict = zstd.ZstdCompressor(level=level, dict_data=self._zdict) if self._zdict else None
        self._dctx_dict = zstd.ZstdDecompressor(dict_data=self._zdict) if self._zdict else None

    def _compute_mac(self, body: bytes) -> bytes:
        if not self.secret:
            return b"\x00" * MAC_LEN
        return hmac.new(self.secret, body, hashlib.sha256).digest()[:MAC_LEN]

    def encode(self, frame: Frame, compress: bool = True) -> bytes:
        flags = frame.flags & ~(FLAG_ZSTD | FLAG_DICT)
        payload = frame.payload or b""

        if compress and payload and not looks_incompressible(payload):
            best = payload
            best_flags = flags
            # Prefer dictionary compression when available (big wins on small/medium payloads <= 64 KB)
            with self._zstd_lock:
                if self._cctx_dict is not None and len(payload) <= 65536:
                    comp_d = self._cctx_dict.compress(payload)
                    if len(comp_d) < len(best):
                        best = comp_d
                        best_flags = flags | FLAG_ZSTD | FLAG_DICT
                comp_p = self._cctx_plain.compress(payload)
            if len(comp_p) < len(best):
                best = comp_p
                best_flags = flags | FLAG_ZSTD
            payload = best
            flags = best_flags

        header = struct.pack(
            HEADER_FMT,
            VERSION,
            frame.frame_type & 0xFF,
            flags & 0xFF,
            frame.stream_id & 0xFFFFFFFF,
            frame.seq & 0xFFFF,
            frame.ack & 0xFFFF,
        )
        body = header + payload
        return body + self._compute_mac(body)

    def decode(self, wire: bytes) -> Frame:
        if len(wire) < HEADER_LEN + MAC_LEN:
            raise ValueError(f"WAH2 frame too short ({len(wire)} bytes)")
        body = wire[:-MAC_LEN]
        mac = wire[-MAC_LEN:]
        expected = self._compute_mac(body)
        if not hmac.compare_digest(mac, expected):
            raise ValueError("Invalid WAH2 HMAC tag")

        ver, ftype, flags, sid, seq, ack = struct.unpack(HEADER_FMT, body[:HEADER_LEN])
        if ver != VERSION:
            raise ValueError(f"Unsupported WAH2 version: {ver}")

        payload = body[HEADER_LEN:]
        if flags & FLAG_ZSTD:
            if flags & FLAG_DICT:
                if self._dctx_dict is None:
                    raise ValueError("Frame requires Zstd dictionary, but none loaded")
                dctx = self._dctx_dict
            else:
                dctx = self._dctx_plain
            # Use stream_reader so frames emitted without content-size headers (e.g. Go klauspost zstd) decode cleanly
            with self._zstd_lock:
                with dctx.stream_reader(io.BytesIO(payload)) as reader:
                    payload = reader.read()

        return Frame(
            frame_type=ftype,
            flags=flags & ~(FLAG_ZSTD | FLAG_DICT),
            stream_id=sid,
            seq=seq,
            ack=ack,
            payload=payload,
        )

    def encode_batch(
        self,
        frames: List[Frame],
        stream_id: int = 0,
        seq: int = 0,
        ack: int = 0,
        flags: int = 0,
    ) -> bytes:
        if len(frames) > 0xFFFF:
            raise ValueError("Too many subframes in BATCH")
        parts = [struct.pack("!H", len(frames))]
        all_incompressible = True
        for sub in frames:
            sub_comp = not (sub.frame_type == TYPE_DATA and looks_incompressible(sub.payload))
            if sub_comp:
                all_incompressible = False
            sub_wire = self.encode(sub, compress=sub_comp)
            parts.append(struct.pack("!I", len(sub_wire)))
            parts.append(sub_wire)
        # Skip outer Zstd burn when every subframe is already incompressible TLS/media ciphertext
        outer = Frame(
            frame_type=TYPE_BATCH,
            flags=flags,
            stream_id=stream_id,
            seq=seq,
            ack=ack,
            payload=b"".join(parts),
        )
        return self.encode(outer, compress=not all_incompressible)

    def decode_batch(self, batch_frame: Frame) -> List[Frame]:
        if batch_frame.frame_type != TYPE_BATCH:
            return [batch_frame]
        data = batch_frame.payload
        if len(data) < 2:
            raise ValueError("BATCH payload too short")
        (count,) = struct.unpack("!H", data[:2])
        pos = 2
        out: List[Frame] = []
        for _ in range(count):
            if pos + 4 > len(data):
                raise ValueError("BATCH subframe length truncated")
            (sub_len,) = struct.unpack("!I", data[pos : pos + 4])
            pos += 4
            if pos + sub_len > len(data):
                raise ValueError("BATCH subframe data truncated")
            sub_wire = data[pos : pos + sub_len]
            pos += sub_len
            out.append(self.decode(sub_wire))
        return out


def pack_transport(wire: bytes) -> Tuple[str, str | bytes]:
    """Select inline WhatsApp text tier (<= 3,337 chars) or raw binary DocumentMessage CDN tier."""
    if len(wire) <= INLINE_MAX_BYTES:
        b64 = base64.urlsafe_b64encode(wire).rstrip(b"=").decode("ascii")
        return "text", INLINE_PREFIX + b64
    return "doc", wire


def unpack_transport(kind: str, data: str | bytes) -> bytes:
    if kind == "text":
        if not isinstance(data, str) or not data.startswith(INLINE_PREFIX):
            raise ValueError("Invalid WAH2 inline text prefix")
        b64 = data[len(INLINE_PREFIX) :].strip()
        pad = "=" * ((4 - len(b64) % 4) % 4)
        return base64.urlsafe_b64decode(b64 + pad)
    if kind == "doc":
        if not isinstance(data, (bytes, bytearray)):
            raise ValueError("Expected raw bytes for doc transport")
        return bytes(data)
    raise ValueError(f"Unknown transport kind: {kind}")


class TokenBucketPacer:
    """Thread-safe anti-ban token bucket (default: burst=2, sustained 1 msg / 1.5s)."""

    def __init__(self, burst: int = 2, interval_s: float = 1.5):
        self.burst = float(max(1, burst))
        self.interval_s = float(max(0.05, interval_s))
        self._tokens = self.burst
        self._last = time.monotonic()
        self._lock = threading.Lock()

    def wait(self, stop_event: Optional[threading.Event] = None) -> bool:
        while True:
            if stop_event is not None and stop_event.is_set():
                return False
            with self._lock:
                now = time.monotonic()
                elapsed = now - self._last
                self._last = now
                self._tokens = min(self.burst, self._tokens + elapsed / self.interval_s)
                if self._tokens >= 1.0:
                    self._tokens -= 1.0
                    return True
                sleep_s = (1.0 - self._tokens) * self.interval_s
            if stop_event is not None:
                if stop_event.wait(min(sleep_s, 0.25)):
                    return False
            else:
                time.sleep(min(sleep_s, 0.25))


class CoalesceQueue:
    """Batches outbound frames inside an adaptive coalesce window before invoking flush_fn."""

    def __init__(
        self,
        flush_fn: Callable[[List[Frame]], None],
        interactive_ms: int = 80,
        bulk_ms: int = 250,
        max_batch: int = 32,
    ):
        self._flush_fn = flush_fn
        self.interactive_s = interactive_ms / 1000.0
        self.bulk_s = bulk_ms / 1000.0
        self.max_batch = max_batch
        self._buf: collections.deque[Frame] = collections.deque()
        self._timer: Optional[threading.Timer] = None
        self._lock = threading.Lock()

    def push(self, frame: Frame) -> None:
        flush_now: Optional[List[Frame]] = None
        with self._lock:
            self._buf.append(frame)
            if len(self._buf) >= self.max_batch:
                flush_now = list(self._buf)
                self._buf.clear()
                if self._timer is not None:
                    self._timer.cancel()
                    self._timer = None
            elif self._timer is None:
                delay = self.interactive_s if (frame.flags & FLAG_URGENT) else self.bulk_s
                self._timer = threading.Timer(delay, self.flush)
                self._timer.daemon = True
                self._timer.start()
        if flush_now:
            self._flush_fn(flush_now)

    def flush(self) -> None:
        with self._lock:
            if self._timer is not None:
                self._timer.cancel()
                self._timer = None
            if not self._buf:
                return
            batch = list(self._buf)
            self._buf.clear()
        self._flush_fn(batch)
