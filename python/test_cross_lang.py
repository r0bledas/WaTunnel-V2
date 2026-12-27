#!/usr/bin/env python3
"""Cross-language verification: Python <-> Go WAH2 frame & Zstd dictionary roundtrip."""

import base64
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "python"))
import wah2  # noqa: E402


def main():
    zdict = wah2.load_default_dict()
    assert zdict, "dict/wah2.zdict missing — run dict/train_dict.py first"

    secret = "cross-lang-test-key"
    codec = wah2.Codec(secret=secret.encode("utf-8"), dict_bytes=zdict)

    req_payload = json.dumps({
        "m": "GET",
        "u": "https://api.example.com/api/v1/messages?limit=20&offset=0",
        "h": {
            "Host": "api.example.com",
            "Accept": "application/json",
            "Accept-Encoding": "gzip, deflate, br",
            "Connection": "keep-alive",
        },
    }, separators=(",", ":")).encode("utf-8")

    large_code = ("def handle(req):\n    return {'ok': True, 'data': req.get('id')}\n" * 350).encode("utf-8")

    jpg_bytes = b"\xff\xd8\xff\xe0\x00\x10JFIF" + bytes((i * 53 + 7) & 0xFF for i in range(4096))

    http_res_bytes = wah2.pack_http_res(
        200,
        {"Content-Type": "application/json; charset=utf-8", "Cache-Control": "public, max-age=3600"},
        b'{"ok":true,"items":[1,2,3]}',
        reason="OK",
    )

    f_req = wah2.Frame(wah2.TYPE_HTTP_REQ, req_payload, stream_id=101, seq=1, ack=0, flags=wah2.FLAG_URGENT)
    f_code = wah2.Frame(wah2.TYPE_RPC_RES, large_code, stream_id=102, seq=2, ack=1, flags=wah2.FLAG_FIN)
    f_jpg = wah2.Frame(wah2.TYPE_DATA, jpg_bytes, stream_id=103, seq=3, ack=2)
    f_res = wah2.Frame(wah2.TYPE_HTTP_RES, http_res_bytes, stream_id=104, seq=4, ack=3)
    batch_wire = codec.encode_batch([f_req, f_res], stream_id=0, seq=10, ack=9, flags=wah2.FLAG_FIN)

    vectors = [
        {
            "name": "small_http_req_dict",
            "secret": secret,
            "wire_b64": base64.b64encode(codec.encode(f_req)).decode("ascii"),
            "type": f_req.frame_type,
            "stream_id": f_req.stream_id,
            "seq": f_req.seq,
            "ack": f_req.ack,
            "expected_b64": base64.b64encode(req_payload).decode("ascii"),
            "is_batch": False,
        },
        {
            "name": "large_code_zstd",
            "secret": secret,
            "wire_b64": base64.b64encode(codec.encode(f_code)).decode("ascii"),
            "type": f_code.frame_type,
            "stream_id": f_code.stream_id,
            "seq": f_code.seq,
            "ack": f_code.ack,
            "expected_b64": base64.b64encode(large_code).decode("ascii"),
            "is_batch": False,
        },
        {
            "name": "jpeg_raw_skip",
            "secret": secret,
            "wire_b64": base64.b64encode(codec.encode(f_jpg)).decode("ascii"),
            "type": f_jpg.frame_type,
            "stream_id": f_jpg.stream_id,
            "seq": f_jpg.seq,
            "ack": f_jpg.ack,
            "expected_b64": base64.b64encode(jpg_bytes).decode("ascii"),
            "is_batch": False,
        },
        {
            "name": "http_res_binary",
            "secret": secret,
            "wire_b64": base64.b64encode(codec.encode(f_res)).decode("ascii"),
            "type": f_res.frame_type,
            "stream_id": f_res.stream_id,
            "seq": f_res.seq,
            "ack": f_res.ack,
            "expected_b64": base64.b64encode(http_res_bytes).decode("ascii"),
            "is_batch": False,
        },
        {
            "name": "batch_two_frames",
            "secret": secret,
            "wire_b64": base64.b64encode(batch_wire).decode("ascii"),
            "is_batch": True,
            "batch_count": 2,
        },
    ]

    with tempfile.TemporaryDirectory() as td:
        vec_in = os.path.join(td, "vectors_in.json")
        vec_out = os.path.join(td, "vectors_go_out.json")
        with open(vec_in, "w", encoding="utf-8") as f:
            json.dump(vectors, f)

        env = os.environ.copy()
        env["WAH2_VECTORS_JSON"] = vec_in
        env["WAH2_GO_OUT_JSON"] = vec_out
        proc = subprocess.run(
            ["go", "test", "-v", "-run", "TestCrossLanguageGoldenVectors", "./pkg/wah2"],
            cwd=os.path.join(ROOT, "go"),
            env=env,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            print(proc.stdout)
            print(proc.stderr, file=sys.stderr)
            sys.exit(proc.returncode)

        # Now verify Python decodes every Go-encoded frame back identically!
        go_outs = json.load(open(vec_out, encoding="utf-8"))
        by_name = {v["name"]: v for v in vectors}
        for go_v in go_outs:
            orig_v = by_name[go_v["name"]]
            g_wire = base64.b64decode(go_v["wire_b64"])
            decoded = codec.decode(g_wire)
            if orig_v["is_batch"]:
                subs = codec.decode_batch(decoded)
                assert len(subs) == orig_v["batch_count"], (go_v["name"], len(subs))
                assert subs[0].payload == req_payload
                assert subs[1].payload == http_res_bytes
            else:
                want = base64.b64decode(orig_v["expected_b64"])
                assert decoded.payload == want, f"{go_v['name']}: Python failed to match Go payload"
                assert decoded.stream_id == orig_v["stream_id"]
            print(f"[OK] Python <-> Go verified: {go_v['name']} ({len(g_wire)} Go wire bytes)")

    # Verify HMAC rejection in Python
    bad_codec = wah2.Codec(secret=b"wrong-key", dict_bytes=zdict)
    try:
        bad_codec.decode(batch_wire)
        raise AssertionError("Expected ValueError on wrong HMAC")
    except ValueError:
        print("[OK] Python rejected tampered/wrong HMAC frame")


if __name__ == "__main__":
    main()
