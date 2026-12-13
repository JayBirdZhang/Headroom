#!/usr/bin/env python3
"""Lays out the disk image's window without Finder, by writing the .DS_Store it keeps that in.

    dmg-layout.py <where the image is mounted>            writes it
    dmg-layout.py --check <where the image is mounted>    reads it back

Finder has no other way in than AppleScript, which opens windows and asks for permission. The format isn't
documented, but it's old and well known: https://metacpan.org/dist/Mac-Finder-DSStore has it, and the alias and
bookmark below have the same fields as the ones Finder makes. Standard library only.
"""
import os
import plistlib
import struct
import subprocess
import sys
import time
import uuid
from pathlib import Path

VOLUME, PICTURE = "Headroom", ".background/background.tiff"
# The middle of each icon, from the top left. dmg-background.swift draws around the same places.
ICONS = {"Headroom.app": (160, 190), "Applications": (440, 190)}
# The second height includes Finder's own bars. They take 28 points, or almost 60 on some Macs, so the picture keeps
# room at the bottom for both.
WINDOW = "{{200, 300}, {600, 454}}"
MAC_EPOCH, COCOA_EPOCH = 2082844800, 978307200


def alias(volume):
    """The picture as an alias, which is how the window's settings name it."""
    file = volume / PICTURE
    made, root = file.stat().st_birthtime, volume.stat().st_birthtime
    local = lambda at: (int(at) + time.localtime(at).tm_gmtoff + MAC_EPOCH) & 0xFFFFFFFF
    exact = lambda at: struct.pack(">Q", int((at + MAC_EPOCH) * 65536))
    pascal = lambda text, size: struct.pack(f">B{size}s", len(text), text.encode())
    folder, name = PICTURE.split("/")
    out = struct.pack(">3h", 0, 0, 0) + pascal(VOLUME, 27) + struct.pack(">I2shI", local(root), b"H+", 5, file.parent.stat().st_ino)
    out += pascal(name, 63) + struct.pack(">II4s4shhI2s10x", file.stat().st_ino, local(made), b"", b"", -1, -1, 0x0D02, b"")
    wide = lambda text: struct.pack(">H", len(text)) + text.encode("utf-16be")
    parts = [(0, folder.encode()), (16, exact(root)), (17, exact(made)), (1, struct.pack(">I", file.parent.stat().st_ino)),
             (2, f"{VOLUME}:{folder}:\0{name}".encode()), (14, wide(name)), (15, wide(VOLUME)),
             (18, f"/{PICTURE}".encode()), (19, f"/Volumes/{VOLUME}".encode())]
    for tag, data in parts:
        out += struct.pack(">hH", tag, len(data)) + data + b"\0" * (len(data) % 2)
    out += struct.pack(">hH", -1, 0)
    return out[:4] + struct.pack(">HH", len(out) + 4, 2) + out[4:]


def bookmark(volume):
    """The same picture as a bookmark, which newer versions of Finder look for first."""
    file = volume / PICTURE
    space = os.statvfs(volume)
    info = plistlib.loads(subprocess.run(["diskutil", "info", "-plist", volume], check=True, capture_output=True).stdout)
    data = bytearray(4)  # Where the table of contents is, filled in last.

    def add(kind, content):
        at = len(data)
        data.extend(struct.pack("<II", len(content), kind) + content + b"\0" * (-len(content) % 4))
        return at

    text = lambda value: add(0x101, value.encode())
    number = lambda value: add(0x304, struct.pack("<q", value))
    date = lambda value: add(0x400, struct.pack(">d", value - COCOA_EPOCH))
    array = lambda places: add(0x601, struct.pack(f"<{len(places)}I", *places))
    path = ["Volumes", VOLUME, *PICTURE.split("/")]
    nodes = [Path("/Volumes").stat().st_ino, volume.stat().st_ino, file.parent.stat().st_ino, file.stat().st_ino]
    entries = {
        0x1004: array([text(part) for part in path]),
        0x1005: array([number(node) for node in nodes]),
        # A plain file, and which of those bits are known.
        0x1010: add(0x201, struct.pack("<3Q", 1, 0xF, 0)),
        0x1040: date(file.stat().st_birthtime),
        0x2002: text(f"/Volumes/{VOLUME}"),
        0x2005: add(0x901, f"file:///Volumes/{VOLUME}/".encode()),
        0x2010: text(VOLUME),
        0x2011: text(str(uuid.UUID(info["VolumeUUID"])).upper()),
        0x2012: number(space.f_blocks * space.f_frsize),
        0x2013: date(volume.stat().st_birthtime),
        # A disk that can be taken out, and isn't the one the Mac started from.
        0x2020: add(0x201, struct.pack("<3Q", 0x100000081, 0x13EF, 0)),
        0x2030: add(0x500, b""),
        0xC001: add(0x303, struct.pack("<I", 2)),
        0xD010: add(0x303, struct.pack("<I", 0x400)),
    }
    table = len(data)
    data[:4] = struct.pack("<I", table)
    body = struct.pack("<III", 0xFFFFFFFE, 1, 0) + struct.pack("<I", len(entries))
    body += b"".join(struct.pack("<III", key, at, 0) for key, at in sorted(entries.items()))
    data += struct.pack("<I", len(body) - 4) + body
    return struct.pack("<4sIII", b"book", len(data) + 48, 0x10040000, 48) + bytes(32) + bytes(data)


def store(records):
    """Finder's own file around the records: a tree of one page, in blocks whose sizes are powers of two."""
    page = struct.pack(">II", 0, len(records))
    for name, code, kind, value in sorted(records, key=lambda r: (r[0].lower(), r[1])):
        page += struct.pack(">I", len(name)) + name.encode("utf-16be") + code + kind
        page += struct.pack(">I", len(value)) + value if kind == b"blob" else value
    width = max(12, (len(page) - 1).bit_length())
    tree = struct.pack(">5I", 2, 0, len(records), 1, 1 << width)
    # Block 0 lists the blocks, 1 describes the tree and 2 is its page. Each place has its size's power in the low bits.
    places = [0x2000 | 11, 0x40 | 5, {12: 0x1000, 13: 0x4000}.get(width, 1 << width) | width]
    index = struct.pack(">II", 3, 0) + struct.pack(">3I", *places).ljust(1024, b"\0")
    index += struct.pack(">IB4sI", 1, 4, b"DSDB", 1)
    used = sorted((place & ~31, 1 << (place & 31)) for place in [*places, 5])
    free, at = {power: [] for power in range(32)}, 0
    for start, size in [*used, (1 << 31, 0)]:
        while at < start:
            power = min((at & -at).bit_length() - 1 if at else 31, (start - at).bit_length() - 1)
            free[power].append(at)
            at += 1 << power
        at = start + size
    for power in range(32):
        index += struct.pack(f">I{len(free[power])}I", len(free[power]), *free[power])
    out = bytearray(4 + max((place & ~31) + (1 << (place & 31)) for place in places))
    out[:36] = struct.pack(">I4sIII", 1, b"Bud1", 0x2000, 0x800, 0x2000) + bytes.fromhex("0000100c") + bytes(12)
    for place, content in zip(places, (index, tree, page)):
        start = 4 + (place & ~31)
        out[start:start + len(content)] = content
    return bytes(out)


def read(data):
    """The records in a file made by `store`."""
    start, _ = struct.unpack_from(">II", data, 8)
    place = struct.unpack_from(">I", data, 4 + start + 8 + 8)[0]
    at = 4 + (place & ~31)
    count, at, out = struct.unpack_from(">I", data, at + 4)[0], at + 8, {}
    for _ in range(count):
        size = struct.unpack_from(">I", data, at)[0]
        name = data[at + 4:at + 4 + 2 * size].decode("utf-16be")
        at += 4 + 2 * size
        code, kind = data[at:at + 4], data[at + 4:at + 8]
        size = 4 if kind == b"long" else struct.unpack_from(">I", data, at + 8)[0]
        at += 8 if kind == b"long" else 12
        out[name, code] = data[at:at + size]
        at += size
    return out


def lay_out(volume):
    settings = {
        "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": 128.0, "textSize": 13.0, "labelOnBottom": True,
        "showIconPreview": True, "showItemInfo": False, "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
        "backgroundType": 2, "backgroundImageAlias": alias(volume),
        "backgroundColorRed": 0.0, "backgroundColorGreen": 0.0, "backgroundColorBlue": 0.0,
    }
    window = {"WindowBounds": WINDOW, "ShowSidebar": False, "ContainerShowSidebar": False, "ShowToolbar": False,
              "ShowStatusBar": False, "ShowTabView": False, "ShowPathbar": False}
    pack = lambda value: plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
    records = [(".", b"bwsp", b"blob", pack(window)), (".", b"icvp", b"blob", pack(settings)),
               (".", b"pBBk", b"blob", bookmark(volume)), (".", b"vSrn", b"long", struct.pack(">I", 1))]
    records += [(name, b"Iloc", b"blob", struct.pack(">II8s", x, y, bytes.fromhex("ffffffffffff0000"))) for name, (x, y) in ICONS.items()]
    (volume / ".DS_Store").write_bytes(store(records))


def check(volume):
    records = read((volume / ".DS_Store").read_bytes())
    for name, place in ICONS.items():
        assert struct.unpack(">II", records[name, b"Iloc"][:8]) == place, f"{name} is in the wrong place"
        assert (volume / name).exists(), f"there's no {name}"
    settings = plistlib.loads(records[".", b"icvp"])
    assert settings["backgroundImageAlias"] == alias(volume), "the background's alias doesn't fit this volume"
    assert records[".", b"pBBk"] == bookmark(volume), "the background's bookmark doesn't fit this volume"
    assert plistlib.loads(records[".", b"bwsp"])["WindowBounds"] == WINDOW, "the window has the wrong size"


if __name__ == "__main__":
    volume = Path(sys.argv[-1])
    if "--check" in sys.argv:
        check(volume)
    else:
        lay_out(volume)
