#!/usr/bin/env python3
"""Render a macOS app icon from the pet's pixel-art source grid."""
import json
import math
import os
import struct
import sys
import zlib


SIZE = 1024
SCALE = 10
CROP_LEFT = 9
CROP_TOP = 0
CROP_WIDTH = 96
CROP_HEIGHT = 75
ICON_LEFT = 22
ICON_TOP = 126
CORNER_RADIUS = 224
KEYS = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
MENU_MARK = [
    ".......####.......",
    ".....########.....",
    "...############...",
    "..##############..",
    ".################.",
    "##################",
    "##################",
    "##################",
    "##################",
    "###....#..#....###",
    "###.#..#..#.#..###",
    "###....#..#....###",
    "##.#####..#####.##",
    ".################.",
    "..##############..",
    "....##########....",
    ".....########.....",
    "......######......",
]


def parse_color(value):
    return tuple(int(value[index:index + 2], 16) for index in (1, 3, 5))


def blend(first, second, amount):
    return tuple(round(a + (b - a) * amount) for a, b in zip(first, second))


def draw_rect(pixels, x, y, width, height, color):
    for row in range(max(0, y), min(SIZE, y + height)):
        offset = row * SIZE
        for column in range(max(0, x), min(SIZE, x + width)):
            index = (offset + column) * 4
            pixels[index:index + 4] = bytes((*color, 255))


def draw_sparkle(pixels, x, y, color, size):
    arm = max(2, size // 3)
    center = size // 2
    draw_rect(pixels, x + center - arm // 2, y, arm, size, color)
    draw_rect(pixels, x, y + center - arm // 2, size, arm, color)
    draw_rect(pixels, x + center - arm // 2, y + center - arm // 2, arm, arm, color)


def render_background():
    pixels = bytearray(SIZE * SIZE * 4)
    top_color = (143, 207, 224)
    bottom_color = (63, 99, 164)
    glow_color = (198, 237, 229)
    center_x = SIZE * 0.50
    center_y = SIZE * 0.43
    glow_radius = SIZE * 0.72
    half_inner = SIZE / 2 - CORNER_RADIUS

    for y in range(SIZE):
        for x in range(SIZE):
            qx = abs(x + 0.5 - SIZE / 2) - half_inner
            qy = abs(y + 0.5 - SIZE / 2) - half_inner
            outside_distance = math.hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - CORNER_RADIUS
            if outside_distance >= 0.5:
                continue

            gradient = (x / (SIZE - 1) * 0.43) + (y / (SIZE - 1) * 0.57)
            color = blend(top_color, bottom_color, gradient)
            distance = math.hypot(x - center_x, y - center_y)
            glow = max(0, 1 - distance / glow_radius) * 0.32
            color = blend(color, glow_color, glow)
            alpha = round(max(0, min(1, 0.5 - outside_distance)) * 255)
            index = (y * SIZE + x) * 4
            pixels[index:index + 4] = bytes((*color, alpha))

    draw_sparkle(pixels, 126, 265, (235, 250, 246), 28)
    draw_sparkle(pixels, 861, 208, (255, 224, 164), 20)
    draw_sparkle(pixels, 876, 716, (210, 243, 248), 18)
    draw_rect(pixels, 162, 706, 12, 12, (255, 224, 164))
    draw_rect(pixels, 836, 340, 8, 8, (235, 250, 246))
    return pixels


def render_character(pixels, source_path):
    with open(source_path, encoding="utf-8") as source_file:
        artwork = json.load(source_file)

    palette = [parse_color(color) for color in artwork["palette"]]
    rows = artwork["rows"]
    for source_y in range(CROP_TOP, CROP_TOP + CROP_HEIGHT):
        for source_x in range(CROP_LEFT, CROP_LEFT + CROP_WIDTH):
            pixel_key = rows[source_y][source_x]
            if pixel_key == ".":
                continue

            color = palette[KEYS.index(pixel_key)]
            x0 = ICON_LEFT + (source_x - CROP_LEFT) * SCALE
            y0 = ICON_TOP + (source_y - CROP_TOP) * SCALE
            draw_rect(pixels, x0, y0, SCALE, SCALE, color)


def png_chunk(tag, content):
    return (struct.pack(">I", len(content)) + tag + content +
            struct.pack(">I", zlib.crc32(tag + content) & 0xFFFFFFFF))


def write_png(path, pixels):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    scanlines = bytearray()
    row_bytes = SIZE * 4
    for row in range(SIZE):
        scanlines.append(0)
        start = row * row_bytes
        scanlines.extend(pixels[start:start + row_bytes])

    header = struct.pack(">IIBBBBB", SIZE, SIZE, 8, 6, 0, 0, 0)
    png_data = b"\x89PNG\r\n\x1a\n"
    png_data += png_chunk(b"IHDR", header)
    png_data += png_chunk(b"IDAT", zlib.compress(bytes(scanlines), 9))
    png_data += png_chunk(b"IEND", b"")
    with open(path, "wb") as image_file:
        image_file.write(png_data)


def render_menu_icon(path):
    scale = 2
    size = len(MENU_MARK) * scale
    pixels = bytearray(size * size * 4)
    for row, cells in enumerate(MENU_MARK):
        for column, cell in enumerate(cells):
            if cell != "#":
                continue
            for y in range(row * scale, (row + 1) * scale):
                for x in range(column * scale, (column + 1) * scale):
                    index = (y * size + x) * 4
                    pixels[index:index + 4] = b"\x00\x00\x00\xff"

    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    scanlines = bytearray()
    row_bytes = size * 4
    for row in range(size):
        scanlines.append(0)
        start = row * row_bytes
        scanlines.extend(pixels[start:start + row_bytes])

    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    png_data = b"\x89PNG\r\n\x1a\n"
    png_data += png_chunk(b"IHDR", header)
    png_data += png_chunk(b"IDAT", zlib.compress(bytes(scanlines), 9))
    png_data += png_chunk(b"IEND", b"")
    with open(path, "wb") as image_file:
        image_file.write(png_data)


def main():
    if len(sys.argv) != 4:
        raise SystemExit("usage: render_app_icon.py <pixel-grid.json> <app-icon.png> <menu-bar-icon.png>")

    pixels = render_background()
    render_character(pixels, sys.argv[1])
    write_png(sys.argv[2], pixels)
    render_menu_icon(sys.argv[3])


if __name__ == "__main__":
    main()
