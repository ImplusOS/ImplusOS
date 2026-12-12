#!/usr/bin/env python3
"""pe_icon.py -- take a Windows program's icon out of its .exe as a PNG.

A Windows program that ImplusOS runs through Wine gets a Start-menu entry of
its own (Userland/Application/com.ImplusOS.windowmanager/Resource/
Applications/*.desktop), and the entry's Icon= names a PNG.  When the program
is fetched at build time rather than committed (Steam's installer), its icon
is not committed either: the build cuts it out of the .exe it fetched, so
the artwork stays the vendor's and always matches the program shipped.

What it reads
-------------
The PE resource directory: the first RT_GROUP_ICON (the icon Explorer
shows), and from it the RT_ICON image whose size is the smallest one not
below --size (or the largest there is).  An icon image is either a PNG
already (the 256 px ones usually are) or a DIB: a BITMAPINFOHEADER with
twice the height, the colour bitmap bottom-up at 1/4/8/24/32 bits per
pixel, then a 1-bit AND mask.  A DIB is turned into an RGBA PNG; a 32-bit
one keeps its alpha, the others take transparency from the mask.  An image
larger than --size is scaled down to it (box filter), so the entry's icon
has the size the others have.

Usage
-----
    pe_icon.py [--size N] [--list] PROGRAM.exe OUT.png

Only the Python standard library is used (struct, zlib).
"""
import argparse
import struct
import sys
import zlib

RT_ICON = 3
RT_GROUP_ICON = 14
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class PeError(Exception):
    pass


def u16(data, off):
    return struct.unpack_from("<H", data, off)[0]


def u32(data, off):
    return struct.unpack_from("<I", data, off)[0]


def resource_section(data):
    """(directory bytes, RVA of the directory, section list) of a PE file."""
    if data[:2] != b"MZ":
        raise PeError("not an MZ executable")
    pe = u32(data, 0x3C)
    if data[pe:pe + 4] != b"PE\0\0":
        raise PeError("no PE header")
    nsect = u16(data, pe + 6)
    opt_size = u16(data, pe + 20)
    opt = pe + 24
    magic = u16(data, opt)
    if magic == 0x10B:
        dirs = opt + 96
    elif magic == 0x20B:
        dirs = opt + 112
    else:
        raise PeError("unknown optional-header magic 0x%x" % magic)
    rsrc_rva, rsrc_size = struct.unpack_from("<II", data, dirs + 2 * 8)
    if rsrc_rva == 0:
        raise PeError("no resource directory")
    sections = []
    table = opt + opt_size
    for i in range(nsect):
        s = table + 40 * i
        vsize, vaddr, rawsize, rawptr = struct.unpack_from("<IIII", data, s + 8)
        sections.append((vaddr, max(vsize, rawsize), rawptr, rawsize))
    return rsrc_rva, rsrc_size, sections


def rva_to_offset(sections, rva):
    for vaddr, size, rawptr, rawsize in sections:
        if vaddr <= rva < vaddr + size:
            off = rva - vaddr
            if off >= rawsize:
                raise PeError("RVA 0x%x is not in the file" % rva)
            return rawptr + off
    raise PeError("RVA 0x%x is in no section" % rva)


def read_directory(data, base, off):
    """Entries [(id or name, is_dir, offset from base)] of one directory."""
    named = u16(data, base + off + 12)
    ids = u16(data, base + off + 14)
    out = []
    for i in range(named + ids):
        e = base + off + 16 + 8 * i
        name, target = struct.unpack_from("<II", data, e)
        key = name if not name & 0x80000000 else ("name", name & 0x7FFFFFFF)
        out.append((key, bool(target & 0x80000000), target & 0x7FFFFFFF))
    return out


def resources(data):
    """{type: {name: bytes}} for the types an icon needs (first language)."""
    rsrc_rva, _, sections = resource_section(data)
    base = rva_to_offset(sections, rsrc_rva)
    found = {}
    for rtype, is_dir, off in read_directory(data, base, 0):
        if rtype not in (RT_ICON, RT_GROUP_ICON) or not is_dir:
            continue
        found[rtype] = {}
        for name, name_is_dir, name_off in read_directory(data, base, off):
            if not name_is_dir:
                continue
            langs = read_directory(data, base, name_off)
            if not langs or langs[0][1]:
                continue
            entry = base + langs[0][2]
            rva, size = struct.unpack_from("<II", data, entry)
            start = rva_to_offset(sections, rva)
            found[rtype][name] = data[start:start + size]
    return found


def group_entries(group):
    """[(width, height, bit count, icon id)] of a GRPICONDIR."""
    count = u16(group, 4)
    out = []
    for i in range(count):
        e = 6 + 14 * i
        w, h = group[e], group[e + 1]
        bits = u16(group, e + 6)
        icon_id = u16(group, e + 12)
        out.append((w or 256, h or 256, bits, icon_id))
    return out


def dib_to_rgba(dib):
    """(width, height, RGBA rows top-down) of an icon's DIB."""
    hdr = u32(dib, 0)
    width = struct.unpack_from("<i", dib, 4)[0]
    height = struct.unpack_from("<i", dib, 8)[0] // 2
    bits = u16(dib, 14)
    compression = u32(dib, 16)
    if compression not in (0, 3):
        raise PeError("compressed icon bitmap (%d)" % compression)
    colors = u32(dib, 32) or (1 << bits if bits <= 8 else 0)
    palette_off = hdr
    if compression == 3:
        palette_off += 12
    palette = [dib[palette_off + 4 * i: palette_off + 4 * i + 3] for i in range(colors)]
    pix_off = palette_off + 4 * colors
    stride = ((width * bits + 31) // 32) * 4
    mask_off = pix_off + stride * height
    mask_stride = ((width + 31) // 32) * 4
    has_alpha = False
    if bits == 32:
        has_alpha = any(dib[pix_off + 3 + 4 * i] for i in range(width * height))
    rows = []
    for y in range(height):
        src = pix_off + (height - 1 - y) * stride
        msrc = mask_off + (height - 1 - y) * mask_stride
        row = bytearray()
        for x in range(width):
            if bits == 32:
                b, g, r, a = dib[src + 4 * x: src + 4 * x + 4]
            elif bits == 24:
                b, g, r = dib[src + 3 * x: src + 3 * x + 3]
                a = 255
            elif bits in (1, 4, 8):
                per = 8 // bits
                byte = dib[src + x // per]
                shift = (per - 1 - x % per) * bits
                index = (byte >> shift) & ((1 << bits) - 1)
                b, g, r = palette[index] if index < len(palette) else (0, 0, 0)
                a = 255
            else:
                raise PeError("unsupported icon depth %d" % bits)
            if not has_alpha and mask_off + mask_stride * height <= len(dib):
                transparent = (dib[msrc + x // 8] >> (7 - x % 8)) & 1
                a = 0 if transparent else 255
            row += bytes((r, g, b, a))
        rows.append(bytes(row))
    return width, height, rows


def png_to_rgba(png):
    """(width, height, RGBA rows) of a non-interlaced 8-bit RGBA/RGB PNG."""
    pos = 8
    idat = b""
    width = height = depth = ctype = interlace = None
    while pos < len(png):
        length, kind = struct.unpack_from(">I4s", png, pos)
        body = png[pos + 8: pos + 8 + length]
        if kind == b"IHDR":
            width, height, depth, ctype, _, _, interlace = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            idat += body
        elif kind == b"IEND":
            break
        pos += 12 + length
    if depth != 8 or ctype not in (2, 6) or interlace:
        return None
    bpp = 4 if ctype == 6 else 3
    raw = zlib.decompress(idat)
    stride = width * bpp
    rows, prev = [], bytearray(stride)
    at = 0
    for _ in range(height):
        kind = raw[at]
        line = bytearray(raw[at + 1: at + 1 + stride])
        at += 1 + stride
        for i in range(stride):
            a = line[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if kind == 1:
                line[i] = (line[i] + a) & 0xFF
            elif kind == 2:
                line[i] = (line[i] + b) & 0xFF
            elif kind == 3:
                line[i] = (line[i] + (a + b) // 2) & 0xFF
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                line[i] = (line[i] + pred) & 0xFF
        prev = line
        if bpp == 3:
            line = b"".join(bytes(line[i:i + 3]) + b"\xff" for i in range(0, stride, 3))
        rows.append(bytes(line))
    return width, height, rows


def shrink(width, height, rows, size):
    """Box-filter RGBA rows down to size x size (alpha-weighted colour)."""
    out = []
    for y in range(size):
        y0, y1 = y * height // size, max((y + 1) * height // size, y * height // size + 1)
        row = bytearray()
        for x in range(size):
            x0, x1 = x * width // size, max((x + 1) * width // size, x * width // size + 1)
            r = g = b = a = n = 0
            for sy in range(y0, y1):
                src = rows[sy]
                for sx in range(x0, x1):
                    pr, pg, pb, pa = src[4 * sx: 4 * sx + 4]
                    r += pr * pa
                    g += pg * pa
                    b += pb * pa
                    a += pa
                    n += 1
            if a:
                row += bytes((r // a, g // a, b // a, a // n))
            else:
                row += b"\0\0\0\0"
        out.append(bytes(row))
    return out


def encode_png(width, height, rows):
    def chunk(kind, body):
        return (struct.pack(">I", len(body)) + kind + body +
                struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF))
    raw = b"".join(b"\0" + row for row in rows)
    return (PNG_SIGNATURE +
            chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(raw, 9)) +
            chunk(b"IEND", b""))


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--size", type=int, default=48)
    parser.add_argument("--list", action="store_true",
                        help="print the first icon group's images and exit")
    parser.add_argument("exe")
    parser.add_argument("out", nargs="?")
    args = parser.parse_args(argv)

    with open(args.exe, "rb") as f:
        data = f.read()
    try:
        res = resources(data)
        groups = res.get(RT_GROUP_ICON, {})
        icons = res.get(RT_ICON, {})
        if not groups:
            raise PeError("no icon group")
        group = groups[sorted(groups, key=str)[0]]
        entries = group_entries(group)
        if args.list:
            for w, h, bits, icon_id in entries:
                kind = "png" if icons.get(icon_id, b"")[:8] == PNG_SIGNATURE else "dib"
                print("%dx%d %d-bit %s (id %d)" % (w, h, bits, kind, icon_id))
            return 0
        if not args.out:
            parser.error("OUT.png is needed")
        usable = [e for e in entries if e[3] in icons]
        if not usable:
            raise PeError("the icon group names no icon image")
        # The smallest image not below --size, deepest colour first; else the
        # largest there is.
        big = [e for e in usable if e[0] >= args.size]
        if big:
            pick = min(big, key=lambda e: (e[0], -e[2]))
        else:
            pick = max(usable, key=lambda e: (e[0], e[2]))
        image = icons[pick[3]]
        if image[:8] == PNG_SIGNATURE:
            decoded = png_to_rgba(image)
            if decoded is None:
                if pick[0] != args.size:
                    raise PeError("cannot scale this PNG (palette/16-bit/interlaced)")
                with open(args.out, "wb") as f:
                    f.write(image)
                return 0
        else:
            decoded = dib_to_rgba(image)
        width, height, rows = decoded
        if width > args.size or height > args.size:
            rows = shrink(width, height, rows, args.size)
            width = height = args.size
        with open(args.out, "wb") as f:
            f.write(encode_png(width, height, rows))
    except (PeError, struct.error, IndexError, zlib.error) as err:
        print("pe_icon.py: %s: %s" % (args.exe, err), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
