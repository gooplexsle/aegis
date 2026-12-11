#!/usr/bin/env python3
"""把 quantize.py 的像素网格烘焙成 Swift 源码（App 不依赖外部图片）。

用法：
    python3 scripts/pixel/bake.py Assets/Pixel/coder-base.json
输出：
    Sources/PetUI/Render/Pixel/PixelArt.swift

清理规则（坐标为网格坐标，左上角为原点）：
    - 笔记本背面原贴纸抹成机身灰，由代码画 "</>" 贴纸。
胳膊补丁：Assets/Pixel/arms/*.json（由 arm_patch.py 生成）原样写进 PixelArt.arms。
"""
import glob
import json
import os
import sys

KEYS = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"


def main(src):
    data = json.load(open(src))
    rows = [list(r) for r in data["rows"]]
    body = KEYS[data["palette"].index("#5f6070")]  # 笔记本机身灰
    for y in range(85, 93):
        for x in range(52, 61):
            rows[y][x] = body
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    out = os.path.join(root, "Sources/PetUI/Render/Pixel/PixelArt.swift")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    lines = [
        "// 由 scripts/pixel/bake.py 生成，勿手改。底图来自本地生图 + scripts/pixel/quantize.py 量化。",
        "// swiftlint:disable all",
        "",
        "enum PixelArt {",
        f"    static let width = {data['w']}",
        f"    static let height = {data['h']}",
        "    /// 下标字符见 keys；\".\" 为透明。",
        f'    static let keys = "{KEYS[:len(data["palette"])]}"',
        "    static let palette: [UInt32] = [",
    ]
    for hexcolor in data["palette"]:
        lines.append(f"        0x{hexcolor[1:]}FF,")
    lines += ["    ]", "    static let rows: [String] = ["]
    lines += [f'        "{"".join(r)}",' for r in rows]
    lines += ["    ]"]
    arms = sorted(glob.glob(os.path.join(root, "Assets/Pixel/arms/*.json")))
    lines += ["    /// 举手姿势的胳膊补丁（img2img 生成后按同一网格量化）：' ' 保留底图，'.' 擦成透明。",
              "    static let arms: [String: (top: Int, rows: [String])] = ["]
    for path in arms:
        arm = json.load(open(path))
        lines.append(f'        "{arm["name"]}": ({arm["top"]}, [')
        lines += [f'            "{r}",' for r in arm["rows"]]
        lines.append("        ]),")
    lines += ["    ]", "}", ""]
    with open(out, "w") as handle:
        handle.write("\n".join(lines))
    print(f"→ {out}")


if __name__ == "__main__":
    main(sys.argv[1])
