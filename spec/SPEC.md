# WAH2 Wire Protocol Specification (v2.0)

WAH2 is a compact, multiplexed, store-and-forward binary framing protocol designed for high-latency, rate-limited messaging transports such as WhatsApp Web / `whatsmeow` / WAHA.

## Goals
1. Eliminate JSON-in-JSON double escaping and 64-byte hex HMAC overhead.
2. Stay strictly below WhatsApp's 4,096-character single-message text cap.
3. Offload payloads above 2,500 wire bytes to encrypted Media CDN `DocumentMessage` attachments (0% Base64 tax, up to 100 MB in 1 message).
4. Compress small text/JSON/HTTP payloads 50–75% using a shared 24 KB pre-trained Zstandard dictionary (`wah2.zdict`).
5. Multiplex concurrent streams (`stream_id`), piggyback ACKs (`ack`), coalesce bursts into `BATCH` frames, and pace outbound sends with a token bucket.

## Frame Layout (Big-Endian)

```text
+---------+------------+-------+-----------+-----+-----+------------------+-------------------+
| version | frame_type | flags | stream_id | seq | ack | payload (N bytes)| hmac_tag (16 B)   |
|  1 B    |    1 B     |  1 B  |    4 B    | 2 B | 2 B |     variable     | HMAC-SHA256[:16]  |
+---------+------------+-------+-----------+-----+-----+------------------+-------------------+
|<--------------- Fixed 11-byte header --------------->|                  |<-- 16-B trailer ->|
```

- `struct` format: `!BBB I HH` (11 bytes)
- `version`: `0x02`
- `frame_type`:
  - `0x01` `OPEN` — open a TCP CONNECT stream (`{"host":"...","port":443,"mode":"connect"}`)
  - `0x02` `DATA` — raw stream bytes for `stream_id`
  - `0x03` `CLOSE` — close stream cleanly (optional JSON reason)
  - `0x04` `BATCH` — multiple length-prefixed WAH2 subframes coalesced into 1 message
  - `0x05` `HTTP_REQ` — 1-RTT split-HTTP request (JSON envelope with method, url, headers, optional base64 body)
  - `0x06` `HTTP_RES` — 1-RTT split-HTTP response (`[4B json_hdr_len][utf8_json_meta][raw_body_bytes]`)
  - `0x07` `RPC_REQ` — WaHarness remote tool/prompt request
  - `0x08` `RPC_RES` — WaHarness remote tool/prompt response
  - `0x09` `CANCEL` — immediately abort in-flight request/stream
- `flags` (bitmask):
  - `0x01` `FLAG_ZSTD` — payload is Zstd-compressed
  - `0x02` `FLAG_DICT` — Zstd compression used `wah2.zdict` (only valid when `FLAG_ZSTD` is set)
  - `0x04` `FLAG_FIN` — final frame for this stream/request
  - `0x08` `FLAG_URGENT` — bypass bulk coalescing timer
- `stream_id`: uint32 logical stream identifier (`0` reserved for control/batch envelope)
- `seq`: uint16 per-stream sequence number
- `ack`: uint16 piggybacked acknowledgement (avoids separate ACK-only bubbles)
- `hmac_tag`: first 16 bytes of `HMAC-SHA256(secret, header || payload)`. When `secret` is empty (local tests only), trailer is 16 zero bytes.

## BATCH Payload Format (before optional Zstd compression)

```text
[2B uint16 count] followed by count entries of: [4B uint32 subframe_len][subframe_wire_bytes]
```

Subframes are complete WAH2 wire frames (header + payload + trailer), allowing independent per-stream compression skip for binary images while compressing text/JSON subframes inside the same envelope.

## HTTP_RES Binary Payload Format (before optional Zstd compression)

```text
[4B uint32 meta_len][meta_json_utf8][raw_body_bytes]
```

Using a length-prefixed binary split avoids Base64-encoding response bodies inside JSON.

## Two-Tier Transport Framing

- **Inline Text Tier** (`len(wire_bytes) <= 2500`):
  `"W2:" + base64url_nopad(wire_bytes)`
  Maximum length: `3 + ceil(2500 * 4 / 3) = 3,337` characters (safely below WhatsApp's 4,096-char cap).
- **Document CDN Tier** (`len(wire_bytes) > 2500`):
  Raw binary `wire_bytes` uploaded as an encrypted `DocumentMessage` (`application/octet-stream`, filename `w2_<id>.bin`, caption `"W2D"`). Zero Base64 overhead, zero JSON escaping, up to 100 MB in a single WhatsApp message.

## Rate Limiting & Coalescing

- Token bucket pacer: burst = `2` messages, sustained refill = `1` message per `1.5s`.
- Coalesce queue: `80 ms` window for interactive/urgent frames, `250 ms` window for bulk/HTTP multiplexing.
- Dedicated transport chat: route traffic to a 1-person WhatsApp group with 24-hour Disappearing Messages enabled to keep personal self-chat clean.
