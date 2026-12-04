# cxi5-moli-unlock — enable the second M.2 slot on an Acer Chromebox CXI5

The Acer Chromebox CXI5 (coreboot board `moli`) has a **second M.2 slot** wired to
PCH PCIe root port 12 (x1). On retail units it is dead: `fw_config` reports the
machine as an NVMe SKU, so the firmware never brings that root port up. This
toolkit flips the two probe structures that decide it, so **both slots work at
the same time** (2280 / CPU x4 + second slot / PCH x1).

Nothing else is modified: no IFD, no ME, no VPD, no MAC, no serial.

---

## Result

```
before:  the root port does not exist in lspci at all
after:   00:1d.0 PCI bridge: Intel ... [8086:51b3]      <- PCH Root Port #12
         00:1d.0-[84]----00.0  <your drive>
         current_link_speed = 8.0 GT/s, current_link_width = 1
```

The second slot is **PCIe 3.0 x1** (~985 MB/s ceiling). It was designed for
Acer's 32 GB eMMC "storage board" (a PCIe→eMMC bridge), but it is a plain PCIe
x1 slot — a normal NVMe SSD works in it, just slower than in the 2280 slot.

---

## Requirements

* Acer Chromebox CXI5 / board `moli`, running **MrChromebox UEFI** (tested with
  2609.2). Stock ChromeOS firmware works too, but then you need an external
  programmer because internal flashing is blocked.
* Linux with `flashrom` for the internal method (the script installs it if
  missing), or a CH341A + **WSON-8 probe** for the external method.
* Python 3 (standard library only).

Read `docs/findings.md` for the full technical story (fw_config layout, why the
EC CBI route and the VPD route both fail, why patching ramstage matters, etc.).

---

## Method A — internal flashing (no disassembly)

Boot the machine into Linux (the eMMC/USB/whatever you already run), copy this
directory over, then:

```bash
cd cxi5-moli-unlock-v1.0
chmod +x *.sh ch341a/*.sh

# 1. dry run: unbinds intel-spi, probes the flash, dumps it, patches the dump,
#    shows you exactly what would change. Nothing is written.
sudo ./cxi5_flash_internal.sh

# 2. if the output looks sane (2 probes in ramstage, 4 bytes elsewhere,
#    recompressed smaller than the original), write it:
sudo ./cxi5_flash_internal.sh --apply
```

Then reboot.

The script always dumps your current flash to `work/cur-<timestamp>.rom` first.
**Copy that file off the machine.** It is the only insurance you have.

### Why "internal" needs a trick

`/dev/mtd0` is provided by the kernel's built-in `intel-spi` driver, whose
`writeable` parameter defaults to `0`. It clears `MTD_WRITEABLE` at probe time
regardless of the real write-protect state, so `open(O_RDWR)` always fails with
`EACCES` — even as root. The script unbinds `intel-spi` from `0000:00:1f.5` and
lets flashrom drive the PCH SPI controller directly. The flash region table
then reports the BIOS region as read-write, which is all we need:

```
FREG1: BIOS region (0x00500000-0x01ffffff) is read-write
```

---

## Method B — CH341A (external programmer)

```bash
cd cxi5-moli-unlock-v1.0/ch341a
# put flashrom.exe (Windows build) next to the script, or in PATH
./emmc-unlock-flash.sh mylabel
```

It reads the chip twice and refuses to continue if the two hashes differ, patches
the dump in place (so your VPD/HWID/MAC survive untouched), shows the diff,
writes the full chip, verifies, and clears write protection.

Chip: **XM25QH256C**, 32 MB, 3.3 V, **WSON-8** (no protruding pins — a SOIC-8
clip will not make contact; you need a WSON-8 probe). Disconnect AC power *and*
the CMOS battery before attaching the probe, and check that your CH341A outputs
3.3 V on VCC/IO, not 5 V.

---

## Verify

```bash
sudo reboot

lspci -nn -s 00:1d.0                            # 8086:51b3
cat /sys/bus/pci/devices/0000:00:1d.0/current_link_width
lspci -tv | grep -A1 1d.0
```

* `current_link_width = 0` with an empty slot is **normal** — nothing to train.
* Put any NVMe SSD in and it becomes `1` at 8.0 GT/s.

You can also check an image (or a fresh dump) offline:

```bash
python3 patch_fw_config.py --check work/cur-<timestamp>.rom
#   uncompressed copies still at 0x20 : 0
#   ramstage probe values            : PATCHED
#   => second M.2 slot UNLOCKED
```

---

## Rollback

```bash
sudo ./cxi5_flash_internal.sh --restore work/cur-<timestamp>.rom
# or, with the programmer:
flashrom -p ch341a_spi -w work/<label>-before-<stamp>.rom
```

If it does not boot at all, the CH341A path is the only way back — which is why
the first thing both scripts do is dump the chip.

---

## Caveats

* **x1 Gen3 only.** Verified ceiling: `7.876 Gb/s … limited by 8.0 GT/s PCIe x1
  link at 0000:00:1d.0`. Great for a scratch/backup drive, not for a boot drive
  you benchmark.
* **3.3 V rail.** `EN_PP3300_EMMC` was sized for a small eMMC bridge board. A
  power-hungry NVMe SSD in that slot may brown out under load.
* **NVMe SKUs only.** On a unit whose `fw_config` is `STORAGE=EMMC` (`0x20`) the
  patch removes the only matching probe and the eMMC bridge stops being
  enumerated. Don't run this blindly on the 32 GB eMMC variant.
* `\_SB.PCI0.RP09.RTD3` (the slot's ACPI power/reset sequencing) still reports
  `_STA = 0`, yet enumeration and boot work — the board GPIO table drives the
  rail high and releases `EMMC_PERST_L` early anyway. If a card ever refuses to
  enumerate, start debugging there.
* ACPI name vs coreboot name are offset: PCI `00:1d.0` is `\_SB.PCI0.RP09`,
  while coreboot calls it `pcie_rp12`. Grepping for `00:1b.*` finds nothing.

---

## Files

```
patch_fw_config.py          patch an image (and --check an image)
cxi5_flash_internal.sh      Linux: dump -> patch -> flash -> verify
ch341a/emmc-unlock-flash.sh Windows/Git-Bash: CH341A read -> patch -> full write
docs/findings.md            technical writeup: layout, offsets, dead ends
```

## Disclaimer

Flashing firmware can brick the machine. These scripts were verified on one
CXI5 (moli, MrChromebox UEFI 2609.2) and refuse to write when anything looks
unexpected, but you are responsible for your own hardware. Keep the backup.
