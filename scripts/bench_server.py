#!/usr/bin/env python3
"""基准测试用本地 HTTP 服务（只绑 127.0.0.1，随机端口）。

端点：
  GET /health  -> 200 "ok"
  GET /small   -> 200 application/json，约 1 KB JSON
  GET /big     -> 200 application/json，约 200 KB 紧凑 JSON（测 Pretty 用）
  GET /image   -> 200 image/png，1200×800 PNG（测图片预览下采样）

启动后向 stdout 打印一行 `PORT <端口>` 并 flush，bench.sh 读这一行拿端口。
用法：python3 scripts/bench_server.py
"""
import json
import struct
import sys
import threading
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def make_small_json() -> bytes:
    payload = {
        "code": 0,
        "message": "ok",
        "data": {
            "users": [
                {"id": i, "name": f"用户{i}", "role": "admin" if i == 1 else "member", "active": True}
                for i in range(1, 9)
            ]
        },
    }
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def make_big_json(target_bytes: int = 200_000) -> bytes:
    users = []
    i = 0
    size = 20
    while size < target_bytes:
        i += 1
        item = {
            "id": i,
            "name": f"用户{i:04d}",
            "email": f"user{i:04d}@example.com",
            "active": (i % 3) != 0,
            "score": round(50 + (i * 37) % 50 + 0.25, 2),
            "tags": ["alpha", "beta", "gamma"][: 1 + i % 3],
            "note": "tRequest benchmark fixture " + ("x" * 40),
        }
        users.append(item)
        size += len(json.dumps(item, ensure_ascii=False, separators=(",", ":")).encode("utf-8")) + 1
    payload = {"code": 0, "total": len(users), "items": users}
    return json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def make_png(width: int = 1200, height: int = 800) -> bytes:
    """纯 stdlib 生成 1200×800 RGB PNG（横向渐变 + 网格，压缩后约几百 KB）。"""
    rows = bytearray()
    for y in range(height):
        rows.append(0)  # filter type 0
        for x in range(width):
            r = (x * 255) // (width - 1)
            g = (y * 255) // (height - 1)
            b = 128 if ((x // 100) + (y // 100)) % 2 == 0 else 200
            rows += bytes((r, g, b))

    def chunk(tag: bytes, data: bytes) -> bytes:
        return (
            struct.pack(">I", len(data))
            + tag
            + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(rows), 6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


SMALL = make_small_json()
BIG = make_big_json(200_000)
PNG = make_png(1200, 800)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):  # 静音访问日志
        pass

    def _send(self, status: int, content_type: str, body: bytes):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/health":
            self._send(200, "text/plain; charset=utf-8", b"ok")
        elif path == "/small":
            self._send(200, "application/json; charset=utf-8", SMALL)
        elif path == "/big":
            self._send(200, "application/json; charset=utf-8", BIG)
        elif path == "/image":
            self._send(200, "image/png", PNG)
        else:
            self._send(404, "text/plain; charset=utf-8", b"not found")


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    port = server.server_address[1]
    print(f"PORT {port}", flush=True)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        thread.join()
    except KeyboardInterrupt:
        pass
    finally:
        server.shutdown()


if __name__ == "__main__":
    main()
