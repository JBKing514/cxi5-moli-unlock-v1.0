# Acer Chromebox CXI5 (coreboot board `moli`): unlocking the second M.2 slot

**TL;DR** — The CXI5 has a second M.2 slot wired to PCH PCIe root port 12 (x1), normally
disabled because `fw_config` says the unit is an **NVMe** SKU. Flip the `STORAGE` field's
expected value in two probe structs (4 bytes in uncompressed stages + 2 bytes inside a
LZMA-compressed `ramstage`), and both slots come up. Verified: boots from the second slot
at 8.0 GT/s x1.

---

## 1. What the board actually has

coreboot board `google/moli` (brya family, ADL-N/P), `CONFIG_BOARD_GOOGLE_MOLI=y`,
built as `coreboot v1.9308_26_0.0.22-27277-g6f17f300952`, CSME 16.1.32.2562.
Tested on **MrChromebox UEFI 2609.2**.

| Path | Wiring | Power / reset | Gated by |
|---|---|---|---|
| M.2 2280 (NVMe) | **CPU** PCIe RP1, x4 | `EN_PP3300_SSD` = `GPP_F14`, `SSD_PERST_L` = `GPP_B4` | `STORAGE=NVME` or `UNKNOWN` |
| **Second M.2 slot** | **PCH** PCIe RP12, x1, `SRCCLK1`, `CLKREQ` = `GPP_D6` | `EN_PP3300_EMMC` = `GPP_E20` (board rev ≤1) / `GPP_A21` (rev ≥2), `EMMC_PERST_L` = `GPP_B3` | `STORAGE=EMMC` or `UNKNOWN` |
| SD reader | PCH RP8 + Genesys GL9755 | `EN_PP3300_SD` = `GPP_H13`, `SD_PE_RST_L` = `GPP_D18` | — |

The devicetree comment for RP12 is literally `# Enable PCIe-to-eMMC bridge PCIE 12 using clk 1`
/ `# BH799BB` — i.e. the slot is meant for Acer's 32 GB eMMC "storage board", a
**PCIe→eMMC bridge card**. It's a plain PCIe x1 slot, so an NVMe SSD works in it too.

## 2. The gate: `fw_config` field `STORAGE`

```
field STORAGE 4 5          # mask = 0x30, bits [5:4]
  option STORAGE_UNKNOWN 0 #    0x00
  option STORAGE_NVME    1 #    0x10
  option STORAGE_EMMC    2 #    0x20
```

`fw_config` is read from **EC CBI** only — `CONFIG_FW_CONFIG_SOURCE_CHROMEEC_CBI`.
The CBFS and VPD override sources are *not* compiled in (no
`FW_CONFIG value from CBFS/VPD` strings in either the stock or MrChromebox image), so there
is no easy "just put a key in VPD" trick.

Dead ends worth documenting:

- `ECTOOL cbi get/set` — item-level CBI commands no longer exist; only
  `EC_CMD_CBI_BIN_READ(0x0504)` / `WRITE(0x0505)`. On this 2023-era EC firmware
  `0x0504` returns **`EC_RES_INVALID_COMMAND` (1)**. (Also: `CBI_TAG_FW_CONFIG` is **6**,
  not 3.)
- `CBFS` / `VPD` fw_config override — not built.
- `/dev/mtd0` writes — the kernel's built-in `intel-spi` driver defaults to
  `writeable=0` and unconditionally clears `MTD_WRITEABLE`, so `open(O_RDWR)` fails with
  `EACCES` regardless of the real WP state.

## 3. Getting write access (internal flashing, no external programmer)

The flash is on `0000:00:1f.5` (ADL-P PCH SPI, `8086:51a4`), bound to `intel-spi`:

```
# unbind so flashrom can drive the PCH SPI controller directly
echo 0000:00:1f.5 > /sys/bus/pci/drivers/intel-spi/unbind
flashrom -p internal          # -> Found chipset "Intel Alder Lake-P", 32768 kB
```

Region table reported by flashrom (`-p internal`):

```
FREG0: Flash Descriptor region   read-only
FREG1: BIOS region (0x00500000-0x01ffffff) is read-write   <-- everything we need
FREG2: Management Engine region  read-only
```

`Setting BIOS Control at 0xdc from 0x8b to 0x89 failed` / `SPI Configuration is locked down`
is harmless — the BIOS region is still read-write, and we only write that with
`--ifd -i bios`.

## 4. Where the probes live — and the trap

The image has **three** copies of each `struct fw_config { const char *field;
const char *option; u64 mask; u64 value; }`:

| Location | Stage | Compressed? |
|---|---|---|
| `0x1134570`, `0x11345d0` | `fallback/romstage` | no |
| `0x1ff6410`, `0x1ff6470` | `bootblock` | no |
| `ramstage + 0x53d80`, `+0x53de0` | **`fallback/ramstage`** | **yes, LZMA** |

`fallback/ramstage` is stored as `type=0x11` with a raw **LZMA_ALONE** stream
(13-byte header: props `0x01` → `lc=1 lp=0 pb=0`, dict `0x80000`, uncompressed size
403,908 B; stored size 172,514 B).

**Patching only the uncompressed copies does nothing** — it writes cleanly, verifies
cleanly, and the port still doesn't appear, because FSP-S consumes the devicetree from
*ramstage*. No error is reported anywhere. This cost me a flash cycle.

## 5. The patch

Two edits, both `0x20 → 0x10` on the `value` field of the two `STORAGE_EMMC` probes
(so they match a `STORAGE=NVME` machine):

1. 4 bytes in the uncompressed copies (`romstage`, `bootblock`) — for consistency.
2. 2 bytes in the decompressed `ramstage`, then **recompress**:

```
decompress 172,514 -> 403,908 bytes (LZMA_ALONE)
patch 2 bytes at +0x53d90 and +0x53df0
recompress -> 172,415 bytes  (99 bytes SMALLER than the original, so it fits in place)
keep the original 13-byte header, zero-pad to the original 172,514
```

Keeping the stored size identical means **the CBFS header and every following file stay
where they are** — no `cbfstool` relocation, no layout change. `sha256` of the resulting
`ramstage` after decompression is byte-identical to the one that boots.

Total diff vs the pristine ROM: **171,299 bytes** (171,295 inside the ramstage stream +
4 single bytes).

## 6. Result

Before: no such device in `lspci` at all.

After (M.2 SSD moved into the second slot):

```
00:1d.0 PCI bridge [0604]: Intel ... Device [8086:51b3] (rev 01)   # PCH Root Port #12
00:1d.0-[84]----00.0  Micron ... 2450 NVMe SSD [HendrixV]

current_link_speed   8.0 GT/s PCIe
current_link_width   1
max_link_speed       8.0 GT/s PCIe
max_link_width       1
```

Kernel:

```
pci 0000:84:00.0: 7.876 Gb/s available PCIe bandwidth, limited by 8.0 GT/s PCIe
                  x1 link at 0000:00:1d.0 (capable of 63.012 Gb/s with 16.0 GT/s PCIe x4 link)
```

The box **boots from that slot** (root fs on `nvme0n1p2` behind `00:1d.0`), no NVMe
timeouts/resets.

Note the ACPI naming mismatch: PCI `00:1d.0` is `\_SB.PCI0.RP09`, while coreboot calls it
`pcie_rp12`. Grep `00:1b.*` and you'll find nothing.

## 7. Caveats

- **x1 Gen3 only** — ~985 MB/s ceiling (measured ~7.9 Gb/s link). Don't put your boot drive
  there and expect Gen4 x4; the 2280 slot is CPU-attached x4 and does 63 Gb/s capable.
- The 3.3V rail (`EN_PP3300_EMMC`) was sized for a small eMMC bridge board. A power-hungry
  SSD in that slot may brown out.
- `\_SB.PCI0.RP09.RTD3` (the slot's ACPI power/reset sequence) still reports `_STA = 0`,
  yet enumeration and boot work — the board GPIO table drives `EN_PP3300_EMMC` high and
  releases `EMMC_PERST_L` early anyway. If a card ever fails to enumerate, start there.
- **Only do this on `STORAGE=NVME` units.** On an eMMC-configured unit (`STORAGE=EMMC`,
  `0x20`) this patch removes the only probe that matches, and the eMMC bridge stops being
  enumerated. If you want both slots on any config, patch to `UNKNOWN` (`0x00`) instead —
  or patch the *mask* down and set both values.
- Firmware redistribution: share the script and offsets, not a 32 MB vendor image.

## 8. Reproducing

`patch_fw_config.py <current.rom> <patched.rom>` does all of the above: it locates the
CBFS entry by name, decompresses, finds the probes via the string→pointer→struct chain,
patches, recompresses with the original parameters, and refuses to write if the result
doesn't fit (rather than silently corrupting the layout). `cxi5_flash_internal.sh` wraps it
with unbind → read → patch → `flashrom --ifd -i bios` → read-back verify, and keeps a 32 MB
backup.

Always keep a full-chip backup first: this device has no recovery mode that helps if the
BIOS region is bad — a CH341A clip (WSON-8 probe on `XM25QH256C`) is the only way back.
