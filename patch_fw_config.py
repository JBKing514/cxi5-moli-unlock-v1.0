#!/usr/bin/env python3
"""
patch_fw_config.py - Unlock the second M.2 slot on an Acer Chromebox CXI5
                     (coreboot board name "moli").

THE PROBLEM
-----------
The board wires a second M.2 slot to PCH PCIe root port 12 (x1). Whether it is
enabled is decided by the fw_config field STORAGE (mask 0x30, bits [5:4]):

    option STORAGE_UNKNOWN 0   -> 0x00
    option STORAGE_NVME    1   -> 0x10   (the M.2 2280 slot, CPU PCIe x4)
    option STORAGE_EMMC    2   -> 0x20   (the second slot / eMMC bridge)

    pcie4_0     probe = NVME | UNKNOWN   CPU RP1 x4 -> 2280 slot
    pcie_rp12   probe = EMMC | UNKNOWN   PCH RP12 x1 -> second slot
    emmc_rtd3   probe = EMMC | UNKNOWN   power/reset/clk sequencing

Retail units ship with STORAGE=NVME, so the second slot never comes up. The
value lives in the EC's CBI and cannot be changed at runtime (this EC firmware
answers EC_CMD_CBI_BIN_READ with EC_RES_INVALID_COMMAND), and the CBFS/VPD
override sources are not compiled in. So the only practical fix is to make the
EMMC probes also match the NVME configuration: rewrite their expected value
from 0x20 to 0x10.

WHAT THIS SCRIPT TOUCHES
------------------------
coreboot carries three copies of every fw_config probe structure:

    1) fallback/romstage   uncompressed   -> patch
    2) bootblock           uncompressed   -> patch (same structs)
    3) fallback/ramstage   LZMA-compressed -> THIS IS THE ONE THAT MATTERS

ramstage holds the devicetree that FSP-S consumes, so patching only the
uncompressed copies produces a clean flash, a clean verify, and *no effect
whatsoever*, with no error reported anywhere. This script handles all three: it
decompresses ramstage, patches it, recompresses with the original LZMA
parameters, keeps the original 13-byte LZMA header and zero-pads back to the
original stored size - so the CBFS layout never moves.

USAGE
-----
    python3 patch_fw_config.py --check  <image.rom>     # is it patched?
    python3 patch_fw_config.py <in.rom> [out.rom]       # patch a copy

Works on any 32 MB full-flash image (stock Acer ROM, MrChromebox UEFI full ROM,
or a dump of the live chip). Everything else in the image is left untouched, so
VPD / HWID / LAN MAC already injected into your image survive.

Exit codes: 0 ok, 1 nothing changed, 2 bad usage.
"""
import lzma
import re
import struct
import sys

OLD, NEW = 0x20, 0x10          # expected value of the STORAGE_EMMC probes
MASK = 0x30                    # STORAGE field mask (bits [5:4])


# --------------------------------------------------------------------- helpers
def find_cbfs_file(img, name):
    """Locate a CBFS v1 file by name. Returns (header_off, data_off, stored_len)."""
    needle = name.encode()
    pos = 0
    while True:
        pos = img.find(b'LARCHIVE', pos)
        if pos < 0:
            return None
        ln, typ, cks, off = struct.unpack('>IIII', img[pos + 8:pos + 24])
        end = pos + 0x18 + len(needle)
        if img[pos + 0x18:end] == needle and img[end] == 0:
            data = pos + off
            if 0 < off < 0x1000 and ln > 0 and data + ln <= len(img):
                return pos, data, ln
        pos += 8


def decompress_limited(stream):
    """LZMA_ALONE decompress that tolerates the zero padding we add ourselves."""
    try:
        return lzma.decompress(stream, format=lzma.FORMAT_ALONE)
    except lzma.LZMAError:
        pass
    out_size = struct.unpack('<Q', stream[5:13])[0]
    if out_size == 0xFFFFFFFFFFFFFFFF:
        raise
    return lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(
        stream, max_length=out_size)


def find_ram_probes(raw):
    """Find STORAGE_EMMC probes inside a decompressed ramstage.

    Layout (x86-32):  { const char *field; const char *option;
                        uint64_t mask; uint64_t value; }         = 24 bytes
    Identified through the string pair rather than a fixed offset, so this
    survives different builds and link addresses.
    """
    s_field = raw.find(b'STORAGE\x00')
    s_emmc = raw.find(b'STORAGE_EMMC\x00')
    if s_field < 0 or s_emmc < 0:
        return []
    hits = []
    for o in range(0, len(raw) - 24, 2):
        p1, p2 = struct.unpack('<II', raw[o:o + 8])
        mask, val = struct.unpack('<QQ', raw[o + 8:o + 24])
        if mask != MASK:
            continue
        if p1 - s_field == p2 - s_emmc and 0 <= p1 - s_field <= 0xFFFFFFFF:
            hits.append((o, val))
    return hits


def patch_plain(img):
    """Uncompressed copies: { ptr, ptr, u64 mask, u64 value } with adjacent strings."""
    smap = {}
    for m in re.finditer(rb'STORAGE\x00', img):
        smap[m.start()] = 'STORAGE'
    for m in re.finditer(rb'STORAGE_EMMC\x00', img):
        smap[m.start()] = 'STORAGE_EMMC'
    stor = [o for o, v in smap.items() if v == 'STORAGE']
    if not stor:
        return []
    hits = []
    for o in range(0, len(img) - 24, 2):
        p1, p2 = struct.unpack('<II', img[o:o + 8])
        if p2 - p1 != 8:
            continue
        mask, val = struct.unpack('<QQ', img[o + 8:o + 24])
        if mask != MASK or val != OLD:
            continue
        for so in stor:
            base = p1 - so
            if 0x80000000 <= base <= 0xFFFFFFFF \
                    and smap.get(p1 - base) == 'STORAGE' \
                    and smap.get(p2 - base) == 'STORAGE_EMMC':
                hits.append(o + 0x10)
                break
    return sorted(set(hits))


# --------------------------------------------------------------------- actions
def patch_ramstage(img):
    """Decompress ramstage, flip the probes, recompress in place."""
    loc = find_cbfs_file(img, 'fallback/ramstage')
    if not loc:
        print("  !! fallback/ramstage not found - not a moli image?")
        return False
    _, data_off, stored = loc
    stream = bytes(img[data_off:data_off + stored])

    lc = stream[0] % 9
    lp = (stream[0] // 9) % 5
    pb = stream[0] // 45
    dict_size = struct.unpack('<I', stream[1:5])[0]
    try:
        raw = lzma.decompress(stream, format=lzma.FORMAT_ALONE)
    except lzma.LZMAError:
        print("  !! ramstage is not an LZMA_ALONE stream - refusing to guess")
        return False
    print("  ramstage @0x%x: %d stored -> %d bytes, lc=%d lp=%d pb=%d dict=0x%x"
          % (data_off, stored, len(raw), lc, lp, pb, dict_size))

    probes = find_ram_probes(raw)
    todo = [(o, v) for o, v in probes if v == OLD]
    if not todo:
        print("  ramstage: no STORAGE_EMMC probe with value 0x%02x left "
              "(already patched?)" % OLD)
        return False
    patched = bytearray(raw)
    for o, _ in todo:
        assert patched[o + 0x10] == OLD
        patched[o + 0x10] = NEW
    print("  ramstage: patched %d probe(s) at %s"
          % (len(todo), [hex(o) for o, _ in todo]))

    filters = [{"id": lzma.FILTER_LZMA1, "dict_size": dict_size,
                "lc": lc, "lp": lp, "pb": pb, "mode": lzma.MODE_NORMAL,
                "nice_len": 64, "mf": lzma.MF_BT3, "depth": 512}]
    comp = lzma.compress(bytes(patched), format=lzma.FORMAT_ALONE, filters=filters)
    new = stream[:13] + comp[13:]          # keep the original header verbatim
    if len(new) > stored:
        print("  !! recompressed to %d bytes, %d over the %d-byte slot."
              % (len(new), len(new) - stored, stored))
        print("     Refusing to write: the CBFS layout would have to move.")
        print("     Re-pack the COREBOOT region with cbfstool instead.")
        return False
    new += bytes(stored - len(new))        # zero-pad back to the stored length

    # verify: length-limited decompress must reproduce the patched content
    out = decompress_limited(new)
    if out != bytes(patched):
        print("  !! round-trip verification failed - aborting")
        return False
    print("  ramstage: recompressed %d bytes (%d spare), round-trip OK"
          % (len(comp), stored - len(comp)))
    img[data_off:data_off + stored] = new
    return True


def do_check(path):
    img = open(path, 'rb').read()
    print("image: %s (%d bytes)" % (path, len(img)))
    if len(img) != 32 * 1024 * 1024:
        print("!! not a 32 MB full-flash image")
        return 2

    plain = patch_plain(img)
    state = "unknown"
    loc = find_cbfs_file(img, 'fallback/ramstage')
    if loc:
        _, data_off, stored = loc
        try:
            raw = decompress_limited(img[data_off:data_off + stored])
            vals = [v for _, v in find_ram_probes(raw)]
            if not vals:
                state = "no probes found"
            elif all(v == NEW for v in vals):
                state = "PATCHED"
            elif all(v == OLD for v in vals):
                state = "pristine (locked)"
            else:
                state = "MIXED %s" % [hex(v) for v in vals]
        except lzma.LZMAError:
            state = "ramstage not LZMA_ALONE"

    print("  uncompressed copies still at 0x%02x : %d" % (OLD, len(plain)))
    print("  ramstage probe values            : %s" % state)
    ok = (not plain) and state == "PATCHED"
    print("  => %s" % ("second M.2 slot UNLOCKED" if ok else "not (fully) unlocked"))
    return 0 if ok else 1


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    if sys.argv[1] in ('--check', '-c'):
        if len(sys.argv) < 3:
            print("usage: %s --check <image.rom>" % sys.argv[0])
            return 2
        return do_check(sys.argv[2])

    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else src.rsplit('.', 1)[0] + '+emmc.rom'
    img = bytearray(open(src, 'rb').read())
    print("input: %s (%d bytes)" % (src, len(img)))

    plain = patch_plain(img)
    for o in plain:
        img[o] = NEW
    print("uncompressed copies: %d byte(s) at %s"
          % (len(plain), [hex(x) for x in plain]))

    changed = patch_ramstage(img)
    if not changed and not plain:
        print("!! nothing changed - not a moli image, or already patched")
        return 1

    open(dst, 'wb').write(img)
    print("output: %s" % dst)
    return 0


if __name__ == '__main__':
    sys.exit(main())
