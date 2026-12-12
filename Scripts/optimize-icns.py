#!/usr/bin/env python3
"""Losslessly shrinks PNG and ARGB chunks inside a macOS .icns file using only the Python stdlib."""

from __future__ import annotations
import pathlib
import struct
import sys
import zlib

PNG_SIG = b"\x89PNG\r\n\x1a\n"
COLOR_CHUNKS = {b"sRGB", b"iCCP", b"gAMA", b"cHRM"}


def png_chunk(kind: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(kind)
    crc = zlib.crc32(data, crc) & 0xFFFFFFFF
    return struct.pack(">I4s", len(data), kind) + data + struct.pack(">I", crc)


def paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def unfilter_rows(raw: bytes, height: int, row_bytes: int, bpp: int) -> list[bytes]:
    rows: list[bytes] = []
    pos = 0
    prev = bytes(row_bytes)
    for _ in range(height):
        f = raw[pos]
        pos += 1
        cur = bytearray(raw[pos : pos + row_bytes])
        pos += row_bytes
        if f == 1:
            for i in range(bpp, row_bytes):
                cur[i] = (cur[i] + cur[i - bpp]) & 0xFF
        elif f == 2:
            for i in range(row_bytes):
                cur[i] = (cur[i] + prev[i]) & 0xFF
        elif f == 3:
            for i in range(row_bytes):
                a = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif f == 4:
            for i in range(row_bytes):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + paeth(a, b, c)) & 0xFF
        elif f != 0:
            raise ValueError(f"Unsupported PNG filter {f}")
        row = bytes(cur)
        rows.append(row)
        prev = row
    return rows


def decode_png_rgba(png: bytes) -> tuple[int, int, bytes, list[tuple[bytes, bytes]]]:
    if not png.startswith(PNG_SIG):
        raise ValueError("Not a PNG")
    pos = 8
    width = height = bit_depth = color_type = interlace = 0
    plte = b""
    trns = b""
    idat = bytearray()
    kept_chunks: list[tuple[bytes, bytes]] = []
    while pos < len(png):
        length, kind = struct.unpack(">I4s", png[pos : pos + 8])
        data = png[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if kind == b"IHDR":
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(">IIBBBBB", data)
            if comp != 0 or filt != 0 or interlace != 0:
                raise ValueError("Unsupported PNG compression/filter/interlace mode")
        elif kind == b"PLTE":
            plte = data
        elif kind == b"tRNS":
            trns = data
        elif kind == b"IDAT":
            idat.extend(data)
        elif kind in COLOR_CHUNKS:
            kept_chunks.append((kind, data))
        elif kind == b"IEND":
            break

    raw = zlib.decompress(bytes(idat))
    rgba = bytearray(width * height * 4)

    if color_type == 6 and bit_depth == 8:
        rows = unfilter_rows(raw, height, width * 4, 4)
        return width, height, b"".join(rows), kept_chunks

    if color_type == 2 and bit_depth == 8:
        rows = unfilter_rows(raw, height, width * 3, 3)
        key = struct.unpack(">HHH", trns) if len(trns) == 6 else None
        out_i = 0
        for row in rows:
            for x in range(0, width * 3, 3):
                r, g, b = row[x], row[x + 1], row[x + 2]
                a = 0 if (key is not None and (r, g, b) == key) else 255
                rgba[out_i : out_i + 4] = bytes((r, g, b, a))
                out_i += 4
        return width, height, bytes(rgba), kept_chunks

    if color_type == 0 and bit_depth == 8:
        rows = unfilter_rows(raw, height, width, 1)
        key = struct.unpack(">H", trns)[0] if len(trns) == 2 else None
        out_i = 0
        for row in rows:
            for g in row:
                a = 0 if (key is not None and g == key) else 255
                rgba[out_i : out_i + 4] = bytes((g, g, g, a))
                out_i += 4
        return width, height, bytes(rgba), kept_chunks

    if color_type == 4 and bit_depth == 8:
        rows = unfilter_rows(raw, height, width * 2, 2)
        out_i = 0
        for row in rows:
            for x in range(0, width * 2, 2):
                g, a = row[x], row[x + 1]
                rgba[out_i : out_i + 4] = bytes((g, g, g, a))
                out_i += 4
        return width, height, bytes(rgba), kept_chunks

    if color_type == 3 and bit_depth in (1, 2, 4, 8):
        palette = [
            (
                plte[i * 3],
                plte[i * 3 + 1],
                plte[i * 3 + 2],
                trns[i] if i < len(trns) else 255,
            )
            for i in range(len(plte) // 3)
        ]
        row_bytes = (width * bit_depth + 7) // 8
        rows = unfilter_rows(raw, height, row_bytes, 1)
        mask = (1 << bit_depth) - 1
        per_byte = 8 // bit_depth
        out_i = 0
        for row in rows:
            px = 0
            for byte in row:
                for shift in range(8 - bit_depth, -1, -bit_depth):
                    if px >= width:
                        break
                    idx = (byte >> shift) & mask
                    rgba[out_i : out_i + 4] = bytes(palette[idx])
                    out_i += 4
                    px += 1
        return width, height, bytes(rgba), kept_chunks

    raise ValueError(f"Unsupported PNG color_type={color_type} bit_depth={bit_depth}")


def filter_row(row: bytes, prev: bytes, bpp: int, f: int) -> bytes:
    n = len(row)
    out = bytearray(n + 1)
    out[0] = f
    if f == 0:
        out[1:] = row
    elif f == 1:
        out[1 : 1 + bpp] = row[:bpp]
        for i in range(bpp, n):
            out[1 + i] = (row[i] - row[i - bpp]) & 0xFF
    elif f == 2:
        for i in range(n):
            out[1 + i] = (row[i] - prev[i]) & 0xFF
    elif f == 3:
        for i in range(n):
            a = row[i - bpp] if i >= bpp else 0
            out[1 + i] = (row[i] - ((a + prev[i]) >> 1)) & 0xFF
    elif f == 4:
        for i in range(n):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            out[1 + i] = (row[i] - paeth(a, b, c)) & 0xFF
    return bytes(out)


def best_zlib(raw: bytes) -> bytes:
    best: bytes | None = None
    for strategy in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED, zlib.Z_RLE, zlib.Z_HUFFMAN_ONLY):
        co = zlib.compressobj(level=9, method=zlib.DEFLATED, wbits=15, memLevel=9, strategy=strategy)
        compressed = co.compress(raw) + co.flush()
        if best is None or len(compressed) < len(best):
            best = compressed
    assert best is not None
    return best


def best_filtered_idat(rows: list[bytes], bpp: int) -> bytes:
    height = len(rows)
    zero = bytes(len(rows[0]))
    pre = [[filter_row(rows[y], rows[y - 1] if y > 0 else zero, bpp, f) for f in range(5)] for y in range(height)]

    streams: list[bytes] = []
    for f in range(5):
        streams.append(b"".join(pre[y][f] for y in range(height)))

    # Minimum sum of signed residuals heuristic.
    minsum = bytearray()
    for y in range(height):
        best_f = min(range(5), key=lambda f: sum(b if b < 128 else 256 - b for b in pre[y][f][1:]))
        minsum.extend(pre[y][best_f])
    streams.append(bytes(minsum))

    # Incremental deflate-state lookahead per row via compressobj.copy().
    for strategy in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED):
        co = zlib.compressobj(level=9, method=zlib.DEFLATED, wbits=15, memLevel=9, strategy=strategy)
        chosen = bytearray()
        for y in range(height):
            best_f = 0
            best_cost = 1 << 30
            for f in range(5):
                trial = co.copy()
                cost = len(trial.compress(pre[y][f]) + trial.flush(zlib.Z_SYNC_FLUSH))
                if cost < best_cost:
                    best_cost = cost
                    best_f = f
            co.compress(pre[y][best_f])
            chosen.extend(pre[y][best_f])
        streams.append(bytes(chosen))

    best_idat: bytes | None = None
    for raw in streams:
        idat = best_zlib(raw)
        if best_idat is None or len(idat) < len(best_idat):
            best_idat = idat
    assert best_idat is not None
    return best_idat


def assemble_png(
    width: int,
    height: int,
    bit_depth: int,
    color_type: int,
    kept_chunks: list[tuple[bytes, bytes]],
    idat: bytes,
    plte: bytes = b"",
    trns: bytes = b"",
) -> bytes:
    out = bytearray(PNG_SIG)
    ihdr = struct.pack(">IIBBBBB", width, height, bit_depth, color_type, 0, 0, 0)
    out.extend(png_chunk(b"IHDR", ihdr))
    for kind, data in kept_chunks:
        out.extend(png_chunk(kind, data))
    if plte:
        out.extend(png_chunk(b"PLTE", plte))
    if trns:
        out.extend(png_chunk(b"tRNS", trns))
    out.extend(png_chunk(b"IDAT", idat))
    out.extend(png_chunk(b"IEND", b""))
    return bytes(out)


def optimize_png(png: bytes) -> bytes:
    width, height, rgba, kept_chunks = decode_png_rgba(png)
    pixels = [rgba[i : i + 4] for i in range(0, len(rgba), 4)]
    is_opaque = all(px[3] == 255 for px in pixels)
    is_gray = all(px[0] == px[1] == px[2] for px in pixels)
    counts: dict[bytes, int] = {}
    for px in pixels:
        counts[px] = counts.get(px, 0) + 1

    candidates: list[bytes] = []

    # 1. RGBA (color type 6, 8-bit)
    stride4 = width * 4
    rgba_rows = [rgba[y * stride4 : (y + 1) * stride4] for y in range(height)]
    candidates.append(assemble_png(width, height, 8, 6, kept_chunks, best_filtered_idat(rgba_rows, 4)))

    # 2. RGB (color type 2, 8-bit) if fully opaque
    if is_opaque:
        rgb = bytearray(width * height * 3)
        j = 0
        for px in pixels:
            rgb[j : j + 3] = px[:3]
            j += 3
        stride3 = width * 3
        rgb_rows = [bytes(rgb[y * stride3 : (y + 1) * stride3]) for y in range(height)]
        candidates.append(assemble_png(width, height, 8, 2, kept_chunks, best_filtered_idat(rgb_rows, 3)))

    # 3. Grayscale / Grayscale+Alpha (color types 0 and 4, 8-bit)
    if is_gray:
        if is_opaque:
            gray = bytes(px[0] for px in pixels)
            gray_rows = [gray[y * width : (y + 1) * width] for y in range(height)]
            candidates.append(assemble_png(width, height, 8, 0, kept_chunks, best_filtered_idat(gray_rows, 1)))
        else:
            ga = bytearray(width * height * 2)
            j = 0
            for px in pixels:
                ga[j] = px[0]
                ga[j + 1] = px[3]
                j += 2
            stride2 = width * 2
            ga_rows = [bytes(ga[y * stride2 : (y + 1) * stride2]) for y in range(height)]
            candidates.append(assemble_png(width, height, 8, 4, kept_chunks, best_filtered_idat(ga_rows, 2)))

    # 4. Indexed palette (color type 3) when <= 256 unique RGBA colors
    if len(counts) <= 256:
        # Put non-opaque entries first so trailing 255 alphas can be omitted from tRNS.
        ordered = sorted(counts.keys(), key=lambda px: (px[3] == 255, -counts[px]))
        index_of = {px: idx for idx, px in enumerate(ordered)}
        plte = b"".join(px[:3] for px in ordered)
        last_non_opaque = -1
        for idx, px in enumerate(ordered):
            if px[3] < 255:
                last_non_opaque = idx
        trns = bytes(ordered[i][3] for i in range(last_non_opaque + 1)) if last_non_opaque >= 0 else b""

        indices = [index_of[px] for px in pixels]
        for bit_depth in (1, 2, 4, 8):
            if len(ordered) > (1 << bit_depth):
                continue
            if bit_depth == 8:
                idx_bytes = bytes(indices)
                idx_rows = [idx_bytes[y * width : (y + 1) * width] for y in range(height)]
            else:
                per_byte = 8 // bit_depth
                idx_rows = []
                for y in range(height):
                    row_idx = indices[y * width : (y + 1) * width]
                    packed = bytearray()
                    for x in range(0, width, per_byte):
                        val = 0
                        for k in range(per_byte):
                            val = (val << bit_depth) | (row_idx[x + k] if x + k < width else 0)
                        packed.append(val)
                    idx_rows.append(bytes(packed))
            candidates.append(
                assemble_png(
                    width,
                    height,
                    bit_depth,
                    3,
                    kept_chunks,
                    best_filtered_idat(idx_rows, 1),
                    plte=plte,
                    trns=trns,
                )
            )

    best = min(candidates, key=len)
    if len(best) >= len(png):
        return png

    w2, h2, rgba2, _ = decode_png_rgba(best)
    if (w2, h2, rgba2) != (width, height, rgba):
        raise RuntimeError("Lossless PNG verification failed")
    return best


def unpack_icns_argb(payload: bytes) -> bytes:
    out = bytearray()
    i = 4
    while i < len(payload):
        n = payload[i]
        i += 1
        if n < 0x80:
            cnt = n + 1
            out.extend(payload[i : i + cnt])
            i += cnt
        else:
            cnt = (n - 0x80) + 3
            out.extend(bytes((payload[i],)) * cnt)
            i += 1
    return bytes(out)


def optimal_packbits_channel(channel: bytes) -> bytes:
    m = len(channel)
    dp = [1 << 30] * (m + 1)
    choice: list[tuple[bool, int]] = [(False, 0)] * m
    dp[m] = 0
    for i in range(m - 1, -1, -1):
        max_lit = min(128, m - i)
        for length in range(1, max_lit + 1):
            cost = 1 + length + dp[i + length]
            if cost < dp[i]:
                dp[i] = cost
                choice[i] = (False, length)
        b = channel[i]
        run = 1
        while i + run < m and run < 130 and channel[i + run] == b:
            run += 1
        for length in range(3, run + 1):
            cost = 2 + dp[i + length]
            if cost < dp[i]:
                dp[i] = cost
                choice[i] = (True, length)
    out = bytearray()
    i = 0
    while i < m:
        is_repeat, length = choice[i]
        if is_repeat:
            out.append(0x80 + (length - 3))
            out.append(channel[i])
        else:
            out.append(length - 1)
            out.extend(channel[i : i + length])
        i += length
    return bytes(out)


def optimize_argb(payload: bytes) -> bytes:
    raw = unpack_icns_argb(payload)
    if len(raw) % 4 != 0:
        return payload
    ch_len = len(raw) // 4
    repacked = b"ARGB" + b"".join(optimal_packbits_channel(raw[c * ch_len : (c + 1) * ch_len]) for c in range(4))
    if len(repacked) >= len(payload):
        return payload
    if unpack_icns_argb(repacked) != raw:
        raise RuntimeError("Lossless ARGB verification failed")
    return repacked


def optimize_icns(data: bytes) -> bytes:
    if len(data) < 8 or data[:4] != b"icns":
        raise ValueError("Not an .icns file")
    pos = 8
    has_toc = False
    entries: list[tuple[bytes, bytes]] = []
    while pos < len(data):
        kind, length = struct.unpack(">4sI", data[pos : pos + 8])
        payload = data[pos + 8 : pos + length]
        pos += length
        if kind == b"TOC ":
            has_toc = True
            continue
        if payload.startswith(PNG_SIG):
            payload = optimize_png(payload)
        elif payload.startswith(b"ARGB"):
            payload = optimize_argb(payload)
        entries.append((kind, payload))

    chunks: list[bytes] = []
    if has_toc:
        toc = b"".join(struct.pack(">4sI", kind, 8 + len(payload)) for kind, payload in entries)
        chunks.append(struct.pack(">4sI", b"TOC ", 8 + len(toc)) + toc)
    for kind, payload in entries:
        chunks.append(struct.pack(">4sI", kind, 8 + len(payload)) + payload)

    body = b"".join(chunks)
    return struct.pack(">4sI", b"icns", 8 + len(body)) + body


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <path/to/AppIcon.icns>")
    path = pathlib.Path(sys.argv[1])
    before = path.read_bytes()
    after = optimize_icns(before)
    if len(after) < len(before):
        path.write_bytes(after)


if __name__ == "__main__":
    main()
