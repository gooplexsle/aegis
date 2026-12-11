#!/usr/bin/env python3
"""从 img2img 生成的举手姿势图里抠出"胳膊补丁"，烘焙进 PixelArt.swift 用。

只取身体两侧的胳膊区域（右：x ≥ 76；双手时左侧镜像 x ≤ 37），其余（脸、头发、笔记本）一律保留底图，
这样眼睛 / 嘴巴的代码换件、打字等状态完全不受影响。
补丁行：' ' = 保留底图，'.' = 擦成透明，其余字符 = 调色板下标（与底图同一调色板）。

用法：
    python3 scripts/pixel/pose_grid.py <gen.png> /tmp/pose.json
    python3 scripts/pixel/arm_patch.py <name> /tmp/pose.json <right|both> Assets/Pixel/arms/<name>.json
"""
import json
import sys

HOODIE = set("578id")
HAIR = set("4hefa")
SKIN = set("1nkbj")
TOP, BOTTOM = 30, 98


def main():
    name, pose_path, sides, out = sys.argv[1:5]
    base = json.load(open("Assets/Pixel/coder-base.json"))
    gen = json.load(open(pose_path))["rows"]
    rows = base["rows"]
    W = base["w"]
    patch = []
    for y in range(TOP, BOTTOM + 1):
        line = []
        for x in range(W):
            right = x >= 76
            left = sides == "both" and x <= W - 1 - 76
            b, g = rows[y][x], gen[y][x]
            if not (right or left) or (35 <= x <= 78 and y >= 76):
                line.append(" ")  # 不在胳膊区，或被笔记本盖住
                continue
            local = x if right else W - 1 - x
            if g == "6":
                g = "."  # 胳膊和头之间被围住的白底
            if g == b:
                line.append(" ")
            elif y < 66 and local < 87 and g not in HOODIE:
                line.append(" ")  # 耳朵 / 脸侧：只接受袖子像素
            elif b in HAIR and g in HAIR:
                line.append(" ")  # 头发细节差异：保留底图
            elif g == "." and y < 60 and b not in HOODIE:
                line.append(" ")  # 不擦头部轮廓
            else:
                line.append(g)
        patch.append(line)
    # 去掉零星噪点：只保留足够大、或连到身体（y ≥ 66）的连通块。
    seen = set()
    for sy in range(len(patch)):
        for sx in range(W):
            if (sx, sy) in seen or patch[sy][sx] in " .":
                continue
            block, stack = [], [(sx, sy)]
            seen.add((sx, sy))
            while stack:
                x, y = stack.pop()
                block.append((x, y))
                for nx in (x - 1, x, x + 1):
                    for ny in (y - 1, y, y + 1):
                        if 0 <= nx < W and 0 <= ny < len(patch) and (nx, ny) not in seen and patch[ny][nx] not in " .":
                            seen.add((nx, ny))
                            stack.append((nx, ny))
            if len(block) < 40 and max(y for _, y in block) + TOP < 66:
                for x, y in block:
                    patch[y][x] = " "
    patch = ["".join(line) for line in patch]
    json.dump({"name": name, "top": TOP, "rows": patch}, open(out, "w"), indent=1)
    print(f"{name}: {sum(c != ' ' for r in patch for c in r)} px → {out}")


if __name__ == "__main__":
    main()
