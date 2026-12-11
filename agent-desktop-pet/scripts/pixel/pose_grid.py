#!/usr/bin/env python3
"""把 img2img 生成的姿势图按底图的同一像素格 + 同一调色板量化，输出与 coder-base.json 同格式的 JSON。
姿势图必须由底图（或底图合成帧）放大到 768 再 img2img 得到，像素格位置不变。

用法：python3 scripts/pixel/pose_grid.py <pose.png> <out.json> [--base Assets/Pixel/coder-base.json]
"""
import json
import sys

sys.path.insert(0, __file__.rsplit("/", 1)[0])
from quantize import KEYS, dist, load, sample  # noqa: E402


def main():
    args = sys.argv[1:]
    src, out = args[0], args[1]
    base_path = args[args.index("--base") + 1] if "--base" in args else "Assets/Pixel/coder-base.json"
    base = json.load(open(base_path))
    size, ox, oy = base["grid"]
    palette = [tuple(int(c[i:i + 2], 16) for i in (1, 3, 5)) for c in base["palette"]]
    w, h, raw = load(src)
    grid = sample(w, h, raw, size, ox, oy)
    H, W = base["h"], base["w"]
    grid = [line[:W] for line in grid[:H]]
    clear = set()
    stack = [(x, y) for x in range(W) for y in (0, H - 1)] + [(x, y) for y in range(H) for x in (0, W - 1)]
    while stack:
        x, y = stack.pop()
        if (x, y) in clear or not (0 <= x < W and 0 <= y < H) or min(grid[y][x]) < 224:
            continue
        clear.add((x, y))
        stack += [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
    rows = []
    for y in range(H):
        rows.append("".join("." if (x, y) in clear else
                            KEYS[min(range(len(palette)), key=lambda i: dist(grid[y][x], palette[i]))]
                            for x in range(W)))
    json.dump({**base, "rows": rows}, open(out, "w"), indent=1)
    print(f"{src} → {out}")


if __name__ == "__main__":
    main()
