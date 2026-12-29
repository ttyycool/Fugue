#!/usr/bin/env python3
"""Generate a valid macOS Finder .DS_Store for Fugue's DMG installer headlessly.

Writes a standard Bud1 Buddy-allocated B-tree containing the exact records Finder
reads for a custom DMG installer window:
  - '.' bwsp : window bounds (720x480), toolbar/sidebar/statusbar hidden
  - '.' icvp : icon view options (128px icons, 12pt labels, Alias v2 background)
  - '.' pBBk : native macOS NSURL bookmarkData pointing to /Volumes/Fugue/.background/background.jpg
  - '.' vSrn : 1
  - 'Applications' Iloc : (535, 244)
  - 'Fugue.app'    Iloc : (185, 244)
With --with-deck (the DMG also carries the "Fugue Agents.app" launcher):
  - 'Fugue.app' (150, 244), 'Fugue Agents.app' (310, 244), 'Applications' (560, 244)
  --deck-name NAME places the launcher under another name (an app built before the rename
  carries it as "Fugue Deck.app").

No Finder AppleScript or GUI session is required, so this works under macOS TCC
restrictions and on headless CI runners alike.

Usage:
  python3 scripts/make-dmg-dsstore.py <mount_point> <volume_name> <output_ds_store> [--with-deck [--deck-name NAME]]
"""
import os
import plistlib
import struct
import subprocess
import sys
import time


HFS_EPOCH_OFFSET = 2082844800  # seconds between 1904-01-01 and 1970-01-01


def mac_timestamp(unix_ts: float) -> int:
    return int(unix_ts) + HFS_EPOCH_OFFSET


def build_alias_v2(volume_name: str, bg_rel_dir: str, bg_filename: str, mount_point: str) -> bytes:
    """Build a standard macOS Alias Manager v2 record pointing to the background image."""
    bg_dir_path = os.path.join(mount_point, bg_rel_dir)
    bg_file_path = os.path.join(bg_dir_path, bg_filename)
    st_vol = os.stat(mount_point)
    st_dir = os.stat(bg_dir_path)
    st_file = os.stat(bg_file_path)

    vol_bytes = volume_name.encode("mac_roman")[:27]
    file_bytes = bg_filename.encode("mac_roman")[:63]
    vol_ctime = mac_timestamp(getattr(st_vol, "st_birthtime", st_vol.st_mtime))
    file_ctime = mac_timestamp(getattr(st_file, "st_birthtime", st_file.st_mtime))
    parent_cnid = st_dir.st_ino & 0xFFFFFFFF
    file_cnid = st_file.st_ino & 0xFFFFFFFF

    def tag_entry(tag_id: int, payload: bytes) -> bytes:
        pad = b"\x00" if (len(payload) % 2) else b""
        return struct.pack(">hH", tag_id, len(payload)) + payload + pad

    carbon_path = f"{volume_name}:{bg_rel_dir}:\x00{bg_filename}".encode("mac_roman")
    utf16_file = struct.pack(">H", len(bg_filename)) + bg_filename.encode("utf-16-be")
    utf16_vol = struct.pack(">H", len(volume_name)) + volume_name.encode("utf-16-be")
    posix_rel = f"/{bg_rel_dir}/{bg_filename}".encode("utf-8")
    posix_vol = f"/Volumes/{volume_name}".encode("utf-8")

    tags = b"".join([
        tag_entry(0, bg_rel_dir.encode("mac_roman")),
        tag_entry(1, struct.pack(">I", parent_cnid)),
        tag_entry(2, carbon_path),
        tag_entry(14, utf16_file),
        tag_entry(15, utf16_vol),
        tag_entry(18, posix_rel),
        tag_entry(19, posix_vol),
        struct.pack(">hH", -1, 0),
    ])

    total_len = 150 + len(tags)
    header = bytearray(150)
    struct.pack_into(">4sHHH", header, 0, b"\x00\x00\x00\x00", total_len, 2, 0)
    header[10] = len(vol_bytes)
    header[11 : 11 + len(vol_bytes)] = vol_bytes
    struct.pack_into(">I2sH", header, 38, vol_ctime, b"H+", 5)
    struct.pack_into(">I", header, 46, parent_cnid)
    header[50] = len(file_bytes)
    header[51 : 51 + len(file_bytes)] = file_bytes
    struct.pack_into(">II4s4s", header, 114, file_cnid, file_ctime, b"\x00\x00\x00\x00", b"\x00\x00\x00\x00")
    struct.pack_into(">hhhhIH", header, 130, -1, -1, 0, 0, 0x00000D02, 0)
    return bytes(header) + tags


def build_macos_bookmark(file_path: str) -> bytes:
    """Create a native macOS bookmarkData blob via Foundation URL.bookmarkData."""
    swift_code = r"""
import Foundation
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try url.bookmarkData(
    options: [.minimalBookmark],
    includingResourceValuesForKeys: nil,
    relativeTo: nil
)
FileHandle.standardOutput.write(data)
"""
    return subprocess.check_output(["swift", "-e", swift_code, file_path])


def encode_record(filename: str, code: str, dtype: str, value) -> bytes:
    name_utf16 = filename.encode("utf-16-be")
    out = bytearray()
    out += struct.pack(">I", len(filename))
    out += name_utf16
    out += code.encode("ascii")
    out += dtype.encode("ascii")
    if dtype == "long":
        out += struct.pack(">I", value)
    elif dtype == "blob":
        out += struct.pack(">I", len(value))
        out += value
    elif dtype == "type":
        out += value.encode("ascii")
    else:
        raise ValueError(f"Unsupported dtype: {dtype}")
    return bytes(out)


def build_ds_store(records: list[tuple[str, str, str, object]]) -> bytes:
    """Serialize sorted records into a single-leaf Bud1 .DS_Store file."""
    # Finder B-tree sort key: case-insensitive filename, then 4-char structure ID.
    records = sorted(records, key=lambda r: (r[0].lower(), r[1]))

    # Leaf B-tree node (4096 bytes = 1 << 12)
    page_size = 4096
    leaf = bytearray()
    leaf += struct.pack(">II", 0, len(records))
    for fname, code, dtype, val in records:
        leaf += encode_record(fname, code, dtype, val)
    if len(leaf) > page_size:
        raise RuntimeError(f"DS_Store leaf overflow: {len(leaf)} > {page_size}")
    leaf += b"\x00" * (page_size - len(leaf))

    # DSDB header block (32 bytes = 1 << 5): root_node=2, levels=0, num_records, num_nodes=1, page_size
    dsdb = struct.pack(">IIIII", 2, 0, len(records), 1, page_size) + b"\x00" * 12

    # Block layout (offsets are relative to file byte +4):
    #   Block 0 (root allocator info): offset 0x2000 (8192), size 2048 (1 << 11)
    #   Block 1 (DSDB header):         offset 0x0020 (32),   size 32   (1 << 5)
    #   Block 2 (B-tree leaf node):    offset 0x1000 (4096), size 4096 (1 << 12)
    blk0_off, blk0_exp = 0x2000, 11
    blk1_off, blk1_exp = 0x0020, 5
    blk2_off, blk2_exp = 0x1000, 12

    addrs = [
        blk0_off | blk0_exp,
        blk1_off | blk1_exp,
        blk2_off | blk2_exp,
    ]
    # Root allocator block: count, 0, 256-entry address page, TOC, 32 free lists
    root = bytearray()
    root += struct.pack(">II", len(addrs), 0)
    for a in addrs:
        root += struct.pack(">I", a)
    root += b"\x00" * ((256 - len(addrs)) * 4)
    # TOC: 1 entry ("DSDB" -> block 1)
    root += struct.pack(">IB4sI", 1, 4, b"DSDB", 1)
    # 32 free lists (2^0 .. 2^31) covering remaining space cleanly
    # Total allocator space is 16384 (0x4000):
    #   used: [0x0000..0x0020) header, [0x0020..0x0040) blk1,
    #         [0x1000..0x2000) blk2, [0x2000..0x2800) blk0
    #   free: 0x0040(2^6), 0x0080(2^7), 0x0100(2^8), 0x0200(2^9), 0x0400(2^10), 0x0800(2^11),
    #         0x2800(2^11), 0x3000(2^12)
    free_lists: dict[int, list[int]] = {
        6: [0x0040],
        7: [0x0080],
        8: [0x0100],
        9: [0x0200],
        10: [0x0400],
        11: [0x0800, 0x2800],
        12: [0x3000],
    }
    for exp in range(32):
        offsets = free_lists.get(exp, [])
        root += struct.pack(">I", len(offsets))
        for off in offsets:
            root += struct.pack(">I", off)
    root_size = 1 << blk0_exp
    if len(root) > root_size:
        raise RuntimeError(f"Root block overflow: {len(root)} > {root_size}")
    root += b"\x00" * (root_size - len(root))

    # Assemble file (total 4 + 0x2800 = 10244 bytes; pad to 12288 for clean 4K alignment)
    total_bytes = 4 + blk0_off + root_size
    out = bytearray(total_bytes)
    # File header: magic (4 bytes) + Bud1 (4 bytes) + root_off, root_size, root_off (12 bytes) + 16 zero bytes
    struct.pack_into(">I4sIII", out, 0, 1, b"Bud1", blk0_off, root_size, blk0_off)
    out[4 + blk1_off : 4 + blk1_off + len(dsdb)] = dsdb
    out[4 + blk2_off : 4 + blk2_off + len(leaf)] = leaf
    out[4 + blk0_off : 4 + blk0_off + len(root)] = root
    return bytes(out)


def main() -> int:
    usage = f"usage: {sys.argv[0]} <mount_point> <volume_name> <output_ds_store> [--with-deck [--deck-name NAME]]\n"
    options = sys.argv[4:]
    with_deck = options[:1] == ["--with-deck"]
    deck_name = "Fugue Agents.app"
    if len(sys.argv) < 4 or (options and not with_deck):
        sys.stderr.write(usage)
        return 2
    rest = options[1:]
    if rest:
        if len(rest) != 2 or rest[0] != "--deck-name" or not rest[1]:
            sys.stderr.write(usage)
            return 2
        deck_name = rest[1]
    mount_point, volume_name, output_path = sys.argv[1:4]
    bg_path = os.path.join(mount_point, ".background", "background.jpg")
    if not os.path.isfile(bg_path):
        sys.stderr.write(f"ERROR: missing background image at {bg_path}\n")
        return 1

    bwsp = plistlib.dumps(
        {
            "ContainerShowSidebar": False,
            "ShowPathbar": False,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
            "WindowBounds": "{{300, 400}, {720, 480}}",
        },
        fmt=plistlib.FMT_BINARY,
    )
    alias_bytes = build_alias_v2(volume_name, ".background", "background.jpg", mount_point)
    icvp = plistlib.dumps(
        {
            "arrangeBy": "none",
            "backgroundColorBlue": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorRed": 1.0,
            "backgroundImageAlias": alias_bytes,
            "backgroundType": 2,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "iconSize": 128.0,
            "labelOnBottom": True,
            "showIconPreview": True,
            "showItemInfo": False,
            "textSize": 12.0,
            "viewOptionsVersion": 1,
        },
        fmt=plistlib.FMT_BINARY,
    )
    bookmark_bytes = build_macos_bookmark(bg_path)

    iloc_tail = b"\xff\xff\xff\xff\xff\xff\x00\x00"
    records = [
        (".", "bwsp", "blob", bwsp),
        (".", "icvp", "blob", icvp),
        (".", "pBBk", "blob", bookmark_bytes),
        (".", "vSrn", "long", 1),
    ]
    if with_deck:
        records += [
            ("Applications", "Iloc", "blob", struct.pack(">II", 560, 244) + iloc_tail),
            (deck_name, "Iloc", "blob", struct.pack(">II", 310, 244) + iloc_tail),
            ("Fugue.app", "Iloc", "blob", struct.pack(">II", 150, 244) + iloc_tail),
        ]
    else:
        records += [
            ("Applications", "Iloc", "blob", struct.pack(">II", 535, 244) + iloc_tail),
            ("Fugue.app", "Iloc", "blob", struct.pack(">II", 185, 244) + iloc_tail),
        ]

    ds_store_bytes = build_ds_store(records)
    os.makedirs(os.path.dirname(os.path.abspath(output_path)), exist_ok=True)
    with open(output_path, "wb") as f:
        f.write(ds_store_bytes)
    print(f"Wrote {output_path} ({len(ds_store_bytes)} bytes, alias={len(alias_bytes)}B, bookmark={len(bookmark_bytes)}B)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
