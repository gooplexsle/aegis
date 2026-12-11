#!/usr/bin/env python3
"""把生图得到的"伪像素图"还原成真像素网格 + 有限调色板。纯标准库（读图借 ImageMagick 转 raw RGB）。

用法：
    python3 scripts/pixel/quantize.py <input.png> <out.json> [--colors 24] [--cells 64]
输出 JSON：{"w", "h", "palette": ["#rrggbb", ...], "rows": ["..", ...]}
    rows 每个字符是调色板下标（0-9a-zA-Z），"." 表示透明。
"""
import json
import subprocess
import sys
from collections import Counter

KEYS = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"


def load(path):
    info = subprocess.run(["magick", "identify", "-format", "%w %h", path], capture_output=True, text=True).stdout
    w, h = map(int, info.split())
    raw = subprocess.run(["magick", path, "-depth", "8", "rgb:-"], capture_output=True).stdout
    return w, h, raw


def dist(a, b):
    return sum((x - y) ** 2 for x, y in zip(a, b))


def find_grid(w, h, raw, cells):
    """在 cell≈w/cells 附近搜索格宽与相位，使格内颜色方差最小。"""
    def px(x, y):
        i = (y * w + x) * 3
        return raw[i], raw[i + 1], raw[i + 2]
    best = None
    base = w / cells
    for size in [base * k / 100 for k in range(94, 107)]:
        for ox in range(0, int(size), 2):
            for oy in range(0, int(size), 2):
                err = 0
                for cy in range(8, int((h - oy) / size) - 8, 5):
                    for cx in range(8, int((w - ox) / size) - 8, 5):
                        x0, y0 = int(ox + cx * size), int(oy + cy * size)
                        c = px(x0 + int(size / 2), y0 + int(size / 2))
                        err += dist(px(x0 + 2, y0 + 2), c) + dist(px(int(x0 + size - 3), int(y0 + size - 3)), c)
                if best is None or err < best[0]:
                    best = (err, size, ox, oy)
    return best[1:]


def sample(w, h, raw, size, ox, oy):
    """每格取中心 60% 区域的众数色。"""
    def px(x, y):
        i = (y * w + x) * 3
        return raw[i], raw[i + 1], raw[i + 2]
    cols, rows = int((w - ox) / size), int((h - oy) / size)
    grid = []
    for cy in range(rows):
        line = []
        for cx in range(cols):
            votes = Counter()
            x0, y0 = ox + cx * size, oy + cy * size
            for fy in (0.25, 0.4, 0.5, 0.6, 0.75):
                for fx in (0.25, 0.4, 0.5, 0.6, 0.75):
                    c = px(min(int(x0 + fx * size), w - 1), min(int(y0 + fy * size), h - 1))
                    votes[(c[0] // 8 * 8, c[1] // 8 * 8, c[2] // 8 * 8)] += 1
            line.append(votes.most_common(1)[0][0])
        grid.append(line)
    return grid


def kmeans(colors, k, rounds=12):
    counts = Counter(colors)
    uniq = [c for c, _ in counts.most_common()]
    centers = [uniq[0]]
    # 最远点初始化，保证小面积的点缀色（眼睛高光、贴纸）也有中心。
    while len(centers) < min(k, len(uniq)):
        centers.append(max(uniq, key=lambda c: min(dist(c, m) for m in centers) * (counts[c] ** 0.3)))
    for _ in range(rounds):
        groups = [[] for _ in centers]
        for c in uniq:
            groups[min(range(len(centers)), key=lambda i: dist(c, centers[i]))].append(c)
        for i, group in enumerate(groups):
            if group:
                total = sum(counts[c] for c in group)
                centers[i] = tuple(round(sum(c[j] * counts[c] for c in group) / total) for j in range(3))
    return centers


def main():
    args = sys.argv[1:]
    src, out = args[0], args[1]
    k = int(args[args.index("--colors") + 1]) if "--colors" in args else 24
    cells = int(args[args.index("--cells") + 1]) if "--cells" in args else 64
    w, h, raw = load(src)
    size, ox, oy = find_grid(w, h, raw, cells)
    grid = sample(w, h, raw, size, ox, oy)
    flat = [c for line in grid for c in line]
    # 背景：接近白色且与画面四边连通的格子视为透明。
    def is_bg(c):
        return min(c) >= 224
    H, W = len(grid), len(grid[0])
    clear = set()
    stack = [(x, y) for x in range(W) for y in (0, H - 1)] + [(x, y) for y in range(H) for x in (0, W - 1)]
    while stack:
        x, y = stack.pop()
        if (x, y) in clear or not (0 <= x < W and 0 <= y < H) or not is_bg(grid[y][x]):
            continue
        clear.add((x, y))
        stack += [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
    solid = [grid[y][x] for y in range(H) for x in range(W) if (x, y) not in clear]
    palette = kmeans(solid, k)
    rows = []
    for y in range(H):
        line = ""
        for x in range(W):
            if (x, y) in clear:
                line += "."
            else:
                line += KEYS[min(range(len(palette)), key=lambda i: dist(grid[y][x], palette[i]))]
        rows.append(line)
    data = {"w": W, "h": H, "grid": [round(size, 2), ox, oy],
            "palette": ["#%02x%02x%02x" % c for c in palette], "rows": rows}
    with open(out, "w") as handle:
        json.dump(data, handle, indent=1)
    print(f"grid {size:.2f}px offset ({ox},{oy}) → {W}×{H}, {len(palette)} colors, {len(flat) - len(clear)} solid")


if __name__ == "__main__":
    main()
