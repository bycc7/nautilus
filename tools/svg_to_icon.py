#!/usr/bin/env python3
"""Rasterise naut-01.svg into an Odin RGBA constant.

The viewer needs a window icon; Skald gives us `SDL_SetWindowIcon`, which
wants pixels. The project has no SVG parser and pulling one in for a single
static icon is not worth it, so this script flattens the paths the file
contains and bakes the result into `src/app_icon.odin`.

The SVG uses only M/C/c/L/l/S/s/z (move, cubic, line, smooth cubic, close), so the parser here is
exact rather than approximate. Multiple <path> elements share one flat colour;
a non-square viewBox is fitted into the square icon and centred. Run from the
repo root:

    python tools/svg_to_icon.py naut-01.svg 256 > src/app_icon.odin

Re-run only when the artwork changes; the output is committed.
"""

import re
import sys


# --- path parsing -----------------------------------------------------------

def tokenize(d):
    """Yield (command, [numbers]) for each command in the path."""
    i, n = 0, len(d)
    cmd = None
    nums = []
    while i < n:
        ch = d[i]
        if ch.isalpha():
            if cmd is not None:
                yield cmd, nums
            cmd, nums = ch, []
            i += 1
            continue
        if ch in " ,\t\n\r":
            i += 1
            continue
        m = re.match(r"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?", d[i:])
        if not m:
            raise ValueError(f"bad number at {i}: {d[i:i+16]!r}")
        nums.append(float(m.group()))
        i += len(m.group())
    if cmd is not None:
        yield cmd, nums


def flatten(d, steps=24):
    """Return a list of polygons (lists of (x, y) points)."""
    polys, cur = [], []
    x = y = 0.0
    start = (0.0, 0.0)
    prev_ctrl = None   # for `s` reflection
    prev_cmd = None

    def cubic(p0, p1, p2, p3):
        out = []
        for k in range(1, steps + 1):
            t = k / steps
            mt = 1 - t
            bx = (mt**3 * p0[0] + 3 * mt**2 * t * p1[0]
                  + 3 * mt * t**2 * p2[0] + t**3 * p3[0])
            by = (mt**3 * p0[1] + 3 * mt**2 * t * p1[1]
                  + 3 * mt * t**2 * p2[1] + t**3 * p3[1])
            out.append((bx, by))
        return out

    for cmd, nums in tokenize(d):
        rel = cmd.islower()
        c = cmd.upper()
        if c == "M":
            for k in range(0, len(nums), 2):
                px, py = nums[k], nums[k + 1]
                x, y = (x + px, y + py) if rel else (px, py)
                if k == 0:
                    if len(cur) > 1:
                        polys.append(cur)
                    cur = [(x, y)]
                    start = (x, y)
                else:
                    cur.append((x, y))
            prev_ctrl, prev_cmd = None, c
        elif c == "C":
            for k in range(0, len(nums), 6):
                p0 = (x, y)
                p1 = (x + nums[k], y + nums[k + 1]) if rel else (nums[k], nums[k + 1])
                p2 = (x + nums[k + 2], y + nums[k + 3]) if rel else (nums[k + 2], nums[k + 3])
                p3 = (x + nums[k + 4], y + nums[k + 5]) if rel else (nums[k + 4], nums[k + 5])
                cur.extend(cubic(p0, p1, p2, p3))
                x, y = p3
                prev_ctrl = p2
            prev_cmd = c
        elif c == "S":
            for k in range(0, len(nums), 4):
                p0 = (x, y)
                # Reflect the previous control point across p0.
                if prev_cmd in ("C", "S") and prev_ctrl is not None:
                    p1 = (2 * x - prev_ctrl[0], 2 * y - prev_ctrl[1])
                else:
                    p1 = p0
                p2 = (x + nums[k], y + nums[k + 1]) if rel else (nums[k], nums[k + 1])
                p3 = (x + nums[k + 2], y + nums[k + 3]) if rel else (nums[k + 2], nums[k + 3])
                cur.extend(cubic(p0, p1, p2, p3))
                x, y = p3
                prev_ctrl = p2
            prev_cmd = c
        elif c == "L":
            # Straight line segments (L absolute, l relative). naut-02.svg
            # uses `l` for the many short chords between arcs.
            for k in range(0, len(nums), 2):
                px, py = nums[k], nums[k + 1]
                x, y = (x + px, y + py) if rel else (px, py)
                cur.append((x, y))
            prev_ctrl, prev_cmd = None, c
        elif c == "Z":
            if len(cur) > 1:
                polys.append(cur)
                cur = []
            x, y = start
            prev_ctrl, prev_cmd = None, c
        else:
            raise ValueError(f"unsupported path command {cmd!r}")

    if len(cur) > 1:
        polys.append(cur)
    return polys


# --- scanline fill with 4x4 supersampling -----------------------------------

def rasterise(polys, size, view=1024.0, samples=4, view_h=None, min_x=0.0, min_y=0.0):
    """Return an alpha coverage grid (0..1) of `size` x `size`.

    `view`/`view_h` are the viewBox extents; non-square artwork is fitted
    uniformly into the square and centred.
    """
    vw = view
    vh = view if view_h is None else view_h
    scale = size / max(vw, vh)
    off_x = (size - vw * scale) / 2.0
    off_y = (size - vh * scale) / 2.0
    # Flatten once in device space.
    dev = [[((px - min_x) * scale + off_x, (py - min_y) * scale + off_y)
            for px, py in poly] for poly in polys]

    # Even-odd or nonzero? The artwork is one self-intersecting path drawn
    # with the default (nonzero) rule; even-odd would punch holes in the
    # overlaps, so use the winding rule.
    cov = [[0.0] * size for _ in range(size)]
    step = 1.0 / samples

    for sy in range(size):
        # Sample rows inside this pixel.
        rows = [sy + (k + 0.5) * step for k in range(samples)]
        xs_by_row = [[] for _ in rows]
        for poly in dev:
            m = len(poly)
            for j in range(m):
                x0, y0 = poly[j]
                x1, y1 = poly[(j + 1) % m]
                if y0 == y1:
                    continue
                for ri, ry in enumerate(rows):
                    if (y0 <= ry < y1) or (y1 <= ry < y0):
                        t = (ry - y0) / (y1 - y0)
                        xs_by_row[ri].append((x0 + t * (x1 - x0), 1 if y1 > y0 else -1))

        for ri in range(samples):
            xs = sorted(xs_by_row[ri])
            if not xs:
                continue
            wind = 0
            spans = []
            for xi, (xx, w) in enumerate(xs):
                prev = wind
                wind += w
                if prev == 0 and wind != 0:
                    span_start = xx
                elif prev != 0 and wind == 0:
                    spans.append((span_start, xx))
            for sx0, sx1 in spans:
                # Accumulate horizontal coverage per pixel.
                px0 = max(0, int(sx0))
                px1 = min(size - 1, int(sx1))
                for px in range(px0, px1 + 1):
                    lo = max(sx0, px)
                    hi = min(sx1, px + 1)
                    if hi > lo:
                        cov[sy][px] += (hi - lo) * step
    return cov


ICO_RGB = (0x12, 0x7c, 0xc8)  # set by main() before write_ico runs


DECODER = '''
// app_icon_rgba expands the runs into the straight RGBA8 buffer SDL wants.
// The caller owns the result.
app_icon_rgba :: proc(allocator := context.allocator) -> (rgba: []u8, ok: bool) {
	n := APP_ICON_SIZE * APP_ICON_SIZE
	rgba = make([]u8, n * 4, allocator)
	at := 0
	for r in APP_ICON_RUNS {
		for _ in 0 ..< int(r[1]) {
			if at >= n {
				delete(rgba, allocator)
				return nil, false
			}
			rgba[at * 4 + 0] = APP_ICON_RGB[0]
			rgba[at * 4 + 1] = APP_ICON_RGB[1]
			rgba[at * 4 + 2] = APP_ICON_RGB[2]
			rgba[at * 4 + 3] = r[0]
			at += 1
		}
	}
	if at != n {
		delete(rgba, allocator)
		return nil, false
	}
	return rgba, true
}
'''


def write_ico(path, polys, view, sizes=(16, 24, 32, 48, 64, 128, 256),
              view_h=None, min_x=0.0, min_y=0.0):
    """Write a multi-size .ico (PNG-compressed entries, Vista and later)."""
    import struct
    from PIL import Image
    import io

    images = []
    for sz in sizes:
        cov = rasterise(polys, sz, view, view_h=view_h, min_x=min_x, min_y=min_y)
        img = Image.new("RGBA", (sz, sz))
        px = []
        for row in cov:
            for c in row:
                a = int(round(max(0.0, min(1.0, c)) * 255))
                px.append((ICO_RGB[0], ICO_RGB[1], ICO_RGB[2], a))
        img.putdata(px)
        images.append((sz, img))

    entries, blobs = [], []
    for sz, img in images:
        buf = io.BytesIO()
        img.save(buf, format="PNG", optimize=True)
        blobs.append(buf.getvalue())
        entries.append(sz)

    out = io.BytesIO()
    out.write(struct.pack("<HHH", 0, 1, len(entries)))
    offset = 6 + 16 * len(entries)
    for sz, blob in zip(entries, blobs):
        dim = 0 if sz >= 256 else sz
        out.write(struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32,
                              len(blob), offset))
        offset += len(blob)
    for blob in blobs:
        out.write(blob)
    open(path, "wb").write(out.getvalue())


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    src, size = args[0], int(args[1])
    # --color overrides the SVG's own fill. The window icon uses the app's
    # highlight colour (#3b82f6, theme_dark's primary) rather than the
    # artwork's blue, so the two read as one product.
    override = None
    for a in sys.argv[1:]:
        if a.startswith("--color="):
            override = a.split("=", 1)[1]
    svg = open(src, encoding="utf-8").read()
    paths = re.findall(r'<path\b[^>]*\sd="([^"]+)"', svg)
    if not paths:
        raise ValueError(f"no <path> elements in {src}")
    fill = re.search(r'fill="(#[0-9A-Fa-f]{6})"', svg)
    hexcolor = override or (fill.group(1) if fill else "#127cc8")
    r, g, b = (int(hexcolor[i:i + 2], 16) for i in (1, 3, 5))

    vb = re.search(r'viewBox="([^"]+)"', svg)
    if vb:
        parts = [float(v) for v in re.split(r"[ ,]+", vb.group(1).strip())]
        min_x, min_y, view_w, view_h = parts
    else:
        min_x = min_y = 0.0
        view_w = view_h = 1024.0

    polys = []
    for d in paths:
        polys.extend(flatten(d))

    global ICO_RGB
    ICO_RGB = (r, g, b)

    ico = None
    for a in sys.argv[1:]:
        if a.startswith("--ico="):
            ico = a.split("=", 1)[1]
    if ico:
        write_ico(ico, polys, view_w, view_h=view_h, min_x=min_x, min_y=min_y)
        print(f"wrote {ico}", file=sys.stderr)
        return

    cov = rasterise(polys, size, view_w, view_h=view_h, min_x=min_x, min_y=min_y)

    # The artwork is one flat colour, so only coverage varies: store the
    # alpha plane and paint the colour at load time. That is 1/4 the bytes
    # before compression, and RLE takes the rest — a 256x256 icon is 2099
    # runs, not 65536 bytes, because the interior and the outside are solid.
    alpha = []
    for row in cov:
        for c in row:
            alpha.append(int(round(max(0.0, min(1.0, c)) * 255)))

    runs = []
    i = 0
    while i < len(alpha):
        v, n = alpha[i], 1
        while i + n < len(alpha) and alpha[i + n] == v and n < 255:
            n += 1
        runs.append((v, n))
        i += n

    print("package nautilus")
    print()
    print(f"// Generated by tools/svg_to_icon.py from {src}"
          + (f" (colour {hexcolor})" if override else "") + ". Do not edit.")
    print("//")
    print("// The window icon, run-length encoded. The artwork is a single flat")
    print("// colour, so only coverage varies: the alpha plane is stored and the")
    print("// colour applied at load time (APP_ICON_RGB). Straight, not")
    print("// premultiplied — SDL wants straight RGBA8.")
    print("//")
    print("// APP_ICON_RUNS is (alpha, count) pairs covering")
    print("// APP_ICON_SIZE * APP_ICON_SIZE pixels, in row-major order.")
    print()
    print(f"APP_ICON_SIZE :: {size}")
    print(f"APP_ICON_RGB :: [3]u8{{{r}, {g}, {b}}}")
    print()
    print("APP_ICON_RUNS := [][2]u8{")
    line = []
    for v, n in runs:
        line.append(f"{{{v},{n}}}")
        if len(line) == 12:
            print("\t" + ",".join(line) + ",")
            line = []
    if line:
        print("\t" + ",".join(line) + ",")
    print("}")
    print(DECODER)


if __name__ == "__main__":
    main()
