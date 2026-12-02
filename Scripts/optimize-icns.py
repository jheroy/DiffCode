#!/usr/bin/env python3
"""Losslessly recompresses PNG payloads inside a macOS .icns container.

Uses only the Python standard library (zlib + struct), verifies pixel-for-pixel
equality before keeping any recompressed chunk, and replaces the target file
atomically only when the output is strictly smaller.
"""

from __future__ import annotations

import os
import struct
import sys
import tempfile
import zlib

PNG_SIG = b"\x89PNG\r\n\x1a\n"
PRESERVE_ANCILLARY = {b"sRGB", b"iCCP", b"gAMA", b"cHRM", b"pHYs", b"PLTE", b"tRNS"}


def paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def parse_png_chunks(data: bytes) -> list[tuple[bytes, bytes]]:
    if not data.startswith(PNG_SIG):
        raise ValueError("not a PNG")
    pos = 8
    chunks: list[tuple[bytes, bytes]] = []
    n = len(data)
    while pos + 12 <= n:
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        cdata = data[pos + 8 : pos + 8 + length]
        crc_end = pos + 12 + length
        if crc_end > n:
            raise ValueError("truncated PNG chunk")
        chunks.append((ctype, cdata))
        pos = crc_end
        if ctype == b"IEND":
            break
    return chunks


def encode_png_chunk(ctype: bytes, cdata: bytes) -> bytes:
    crc = zlib.crc32(ctype + cdata) & 0xFFFFFFFF
    return struct.pack(">I", len(cdata)) + ctype + cdata + struct.pack(">I", crc)


def unfilter_scanlines(raw: bytes, width: int, height: int, bpp: int) -> list[bytes]:
    stride = width * bpp
    expected = height * (stride + 1)
    if len(raw) != expected:
        raise ValueError(f"unexpected raw length {len(raw)} != {expected}")
    rows: list[bytes] = []
    prev = bytes(stride)
    pos = 0
    for _ in range(height):
        ftype = raw[pos]
        pos += 1
        line = raw[pos : pos + stride]
        pos += stride
        out = bytearray(stride)
        if ftype == 0:
            out[:] = line
        elif ftype == 1:
            for i in range(stride):
                left = out[i - bpp] if i >= bpp else 0
                out[i] = (line[i] + left) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                out[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = out[i - bpp] if i >= bpp else 0
                out[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                left = out[i - bpp] if i >= bpp else 0
                up = prev[i]
                up_left = prev[i - bpp] if i >= bpp else 0
                out[i] = (line[i] + paeth(left, up, up_left)) & 0xFF
        else:
            raise ValueError(f"unsupported PNG filter {ftype}")
        row_bytes = bytes(out)
        rows.append(row_bytes)
        prev = row_bytes
    return rows


def filter_row(row: bytes, prev: bytes, bpp: int, ftype: int) -> bytes:
    stride = len(row)
    out = bytearray(stride + 1)
    out[0] = ftype
    if ftype == 0:
        out[1:] = row
    elif ftype == 1:
        for i in range(stride):
            left = row[i - bpp] if i >= bpp else 0
            out[i + 1] = (row[i] - left) & 0xFF
    elif ftype == 2:
        for i in range(stride):
            out[i + 1] = (row[i] - prev[i]) & 0xFF
    elif ftype == 3:
        for i in range(stride):
            left = row[i - bpp] if i >= bpp else 0
            out[i + 1] = (row[i] - ((left + prev[i]) >> 1)) & 0xFF
    elif ftype == 4:
        for i in range(stride):
            left = row[i - bpp] if i >= bpp else 0
            up = prev[i]
            up_left = prev[i - bpp] if i >= bpp else 0
            out[i + 1] = (row[i] - paeth(left, up, up_left)) & 0xFF
    return bytes(out)


def filter_heuristic(rows: list[bytes], bpp: int) -> bytes:
    stride = len(rows[0])
    prev = bytes(stride)
    buf = bytearray()
    for row in rows:
        best_line = b""
        best_score = 1 << 60
        for ftype in (0, 1, 2, 3, 4):
            cand = filter_row(row, prev, bpp, ftype)
            score = sum(b if b < 128 else 256 - b for b in cand[1:])
            if score < best_score:
                best_score = score
                best_line = cand
        buf.extend(best_line)
        prev = row
    return bytes(buf)


def filter_uniform(rows: list[bytes], bpp: int, ftype: int) -> bytes:
    stride = len(rows[0])
    prev = bytes(stride)
    buf = bytearray()
    for row in rows:
        buf.extend(filter_row(row, prev, bpp, ftype))
        prev = row
    return bytes(buf)


def recompress_png(data: bytes) -> bytes:
    try:
        chunks = parse_png_chunks(data)
    except ValueError:
        return data

    ihdr = next((cd for ct, cd in chunks if ct == b"IHDR"), None)
    if ihdr is None or len(ihdr) != 13:
        return data
    width, height, bit_depth, color_type, compression, filter_method, interlace = struct.unpack(
        ">IIBBBBB", ihdr
    )
    if bit_depth != 8 or color_type not in (2, 6) or compression != 0 or filter_method != 0 or interlace != 0:
        return data
    bpp = 3 if color_type == 2 else 4

    idat_raw = b"".join(cd for ct, cd in chunks if ct == b"IDAT")
    try:
        orig_uncompressed = zlib.decompress(idat_raw)
        orig_rows = unfilter_scanlines(orig_uncompressed, width, height, bpp)
    except Exception:
        return data

    candidates = [
        filter_uniform(orig_rows, bpp, 1),
        filter_uniform(orig_rows, bpp, 2),
        filter_uniform(orig_rows, bpp, 4),
        filter_heuristic(orig_rows, bpp),
    ]
    best_idat = idat_raw
    for cand_raw in candidates:
        comp = zlib.compress(cand_raw, level=9)
        if len(comp) < len(best_idat):
            best_idat = comp

    out_parts = [PNG_SIG, encode_png_chunk(b"IHDR", ihdr)]
    for ct, cd in chunks:
        if ct in PRESERVE_ANCILLARY:
            out_parts.append(encode_png_chunk(ct, cd))
    out_parts.append(encode_png_chunk(b"IDAT", best_idat))
    out_parts.append(encode_png_chunk(b"IEND", b""))
    rebuilt = b"".join(out_parts)

    if len(rebuilt) >= len(data):
        return data

    # Pixel-exact round-trip verification before accepting the recompressed chunk.
    try:
        verify_chunks = parse_png_chunks(rebuilt)
        verify_idat = b"".join(cd for ct, cd in verify_chunks if ct == b"IDAT")
        verify_rows = unfilter_scanlines(zlib.decompress(verify_idat), width, height, bpp)
        if verify_rows != orig_rows:
            return data
    except Exception:
        return data

    return rebuilt


def optimize_icns(path: str) -> tuple[int, int]:
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 8 or data[:4] != b"icns":
        return len(data), len(data)
    declared_len = struct.unpack(">I", data[4:8])[0]
    if declared_len != len(data):
        return len(data), len(data)

    out_chunks: list[bytes] = []
    pos = 8
    while pos + 8 <= len(data):
        tag = data[pos : pos + 4]
        size = struct.unpack(">I", data[pos + 4 : pos + 8])[0]
        if size < 8 or pos + size > len(data):
            return len(data), len(data)
        payload = data[pos + 8 : pos + size]
        pos += size
        if payload.startswith(PNG_SIG):
            payload = recompress_png(payload)
        out_chunks.append(tag + struct.pack(">I", len(payload) + 8) + payload)

    body = b"".join(out_chunks)
    rebuilt = b"icns" + struct.pack(">I", len(body) + 8) + body
    if len(rebuilt) >= len(data):
        return len(data), len(data)

    directory = os.path.dirname(os.path.abspath(path))
    fd, tmp_path = tempfile.mkstemp(prefix=".icns-opt-", dir=directory)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(rebuilt)
        os.replace(tmp_path, path)
    except Exception:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise
    return len(data), len(rebuilt)


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <path/to/AppIcon.icns>", file=sys.stderr)
        return 2
    before, after = optimize_icns(sys.argv[1])
    if after < before:
        saved = before - after
        pct = (saved / before) * 100.0
        print(f"Optimized {os.path.basename(sys.argv[1])}: {before:,} -> {after:,} bytes (-{saved:,} bytes / -{pct:.1f}%)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
