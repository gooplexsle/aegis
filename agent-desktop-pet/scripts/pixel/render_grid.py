#!/usr/bin/env python3
"""把 quantize.py 的 JSON 渲染回 PNG（最近邻放大），用来目检量化结果。
用法：python3 scripts/pixel/render_grid.py <grid.json> <out.png> [scale]
"""
import json
import struct
import sys
import zlib


def main():
    data = json.load(open(sys.argv[1]))
    scale = int(sys.argv[3]) if len(sys.argv) > 3 else 8
    keys = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    pal = [tuple(int(c[i:i + 2], 16) for i in (1, 3, 5)) for c in data["palette"]]
    w, h = data["w"] * scale, data["h"] * scale
    raw = bytearray()
    for row in data["rows"]:
        line = bytearray()
        for ch in row:
            rgb = (232, 235, 240) if ch == "." else pal[keys.index(ch)]
            line.extend(bytes(rgb) * scale)
        for _ in range(scale):
            raw.append(0)
            raw.extend(line)

    def chunk(tag, body):
        return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body) & 0xFFFFFFFF)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")
    open(sys.argv[2], "wb").write(png)


if __name__ == "__main__":
    main()
