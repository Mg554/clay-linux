"""Render a captured framebuffer to PNG with no third-party libraries.

Nothing in this environment can convert PPM to PNG: no ImageMagick, no netpbm, no PIL.
The screenshot is the entire deliverable of the visual-verification work, so it has to
be viewable somehow. A minimal PNG writer is a few dozen lines of zlib and struct, and
writing one is preferable to a build that produces an image nobody can open.

Also emits a coarse ASCII rendering, which is enough to *read* the screen in a terminal
and is the fallback if the PNG is ever not displayable.
"""
import struct
import sys
import zlib


def read_ppm(path):
    data = open(path, "rb").read()
    if data[:2] != b"P6":
        raise SystemExit(f"{path}: not a P6 PPM (starts {data[:2]!r})")
    # Header: magic, width, height, maxval -- whitespace separated, comments possible.
    fields = []
    i = 2
    while len(fields) < 3:
        while i < len(data) and data[i:i + 1].isspace():
            i += 1
        if data[i:i + 1] == b"#":
            while data[i:i + 1] not in (b"\n", b""):
                i += 1
            continue
        j = i
        while j < len(data) and not data[j:j + 1].isspace():
            j += 1
        fields.append(int(data[i:j]))
        i = j
    i += 1  # exactly one whitespace byte after maxval
    w, h, _maxval = fields
    return w, h, data[i:i + w * h * 3]


def write_png(path, w, h, rgb, scale=1):
    """Minimal truecolour PNG. scale>1 nearest-neighbour magnifies, because VGA text
    mode at 720x400 is unreadable at 1:1 in most viewers."""
    if scale > 1:
        out = bytearray()
        for y in range(h):
            src = y * w * 3
            line = bytearray()
            for x in range(w):
                px = rgb[src + x * 3: src + x * 3 + 3]
                line += px * scale
            for _ in range(scale):
                out += line
        rgb = bytes(out)
        w *= scale
        h *= scale

    raw = bytearray()
    stride = w * 3
    for y in range(h):
        raw.append(0)                      # filter type 0 (None) per scanline
        raw += rgb[y * stride:(y + 1) * stride]

    def chunk(tag, payload):
        c = struct.pack(">I", len(payload)) + tag + payload
        return c + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    open(path, "wb").write(png)
    return len(png)


def ascii_art(w, h, rgb, cols=100):
    """Downsample to characters. Luminance-ordered ramp, skipping empty rows so a
    mostly-black screen does not print 60 blank lines."""
    ramp = " .:-=+*#%@"
    step = max(1, w // cols)
    lines = []
    for y in range(0, h, step * 2):
        row = []
        for x in range(0, w, step):
            o = (y * w + x) * 3
            if o + 2 >= len(rgb):
                break
            lum = (rgb[o] * 299 + rgb[o + 1] * 587 + rgb[o + 2] * 114) // 1000
            row.append(ramp[min(len(ramp) - 1, lum * len(ramp) // 256)])
        lines.append("".join(row).rstrip())
    while lines and not lines[-1]:
        lines.pop()
    return lines


if __name__ == "__main__":
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else src.rsplit(".", 1)[0] + ".png"
    scale = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    w, h, rgb = read_ppm(src)
    ink = sum(1 for i in range(0, len(rgb), 3 * 53) if rgb[i:i + 3] != b"\0\0\0")
    sampled = len(range(0, len(rgb), 3 * 53))
    n = write_png(dst, w, h, rgb, scale)
    print(f"  {src}: {w}x{h}, {sampled and 100.0 * ink / sampled:.2f}% non-black (sampled)")
    print(f"  {dst}: {n} bytes")
    print()
    for line in ascii_art(w, h, rgb):
        print("  |" + line)
