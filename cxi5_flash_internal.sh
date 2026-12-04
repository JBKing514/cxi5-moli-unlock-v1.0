#!/bin/bash
# cxi5_flash_internal.sh - Unlock the second M.2 slot on an Acer CXI5 (moli)
#                          by patching the firmware in place, from Linux.
#
# WHY THIS WORKS THIS WAY
#   /dev/mtd0 is provided by the kernel's built-in intel-spi driver, whose
#   "writeable" parameter defaults to 0: it clears MTD_WRITEABLE at probe time
#   regardless of the real write-protect state, so open(O_RDWR) always fails
#   with EACCES. The workaround is to unbind intel-spi from the PCH SPI
#   controller and let flashrom drive the hardware directly.
#
# WHAT IT DOES
#   1. unbind intel-spi from 0000:00:1f.5
#   2. probe the flash, report the region access table
#   3. dump the current flash  -> work/cur-<stamp>.rom   (your backup)
#   4. run patch_fw_config.py on that dump (or use --image <file>)
#   5. flashrom -p internal -w <patched> --ifd -i bios -N
#   6. read back and compare
#   The IFD descriptor and the ME region are never written.
#
# USAGE
#   sudo ./cxi5_flash_internal.sh                      # dry run, read-only
#   sudo ./cxi5_flash_internal.sh --apply              # write (asks for YES)
#   sudo ./cxi5_flash_internal.sh --apply --image f.rom  # write a prepared image
#   sudo ./cxi5_flash_internal.sh --restore f.rom      # roll back
#
# KEEP THE BACKUP. If the machine stops booting, the only way back is an
# external programmer (CH341A + WSON-8 probe on the XM25QH256C).
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
cd "$DIR" || exit 1

MTD=/dev/mtd0
PCI=0000:00:1f.5
DRV=/sys/bus/pci/drivers/intel-spi
PATCHER="$DIR/patch_fw_config.py"

APPLY=0
IMAGE=""
RESTORE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply)   APPLY=1; shift ;;
    --image)   IMAGE=${2:-}; shift 2 ;;
    --restore) RESTORE=${2:-}; shift 2 ;;
    *) shift ;;
  esac
done

say() { echo "  $*"; }
ok()  { echo "  [OK]   $*"; }
die() { echo "  [FAIL] $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run me with sudo"
[ -f "$PATCHER" ] || die "patch_fw_config.py must sit next to this script"

if [ -n "$RESTORE" ]; then
  APPLY=1
  IMAGE="$RESTORE"
fi

echo "=== 0. environment ==="
if ! command -v flashrom >/dev/null; then
  say "flashrom not found, installing..."
  apt-get install -y flashrom >/dev/null 2>&1 || die "apt-get install flashrom failed"
fi
ok "flashrom present"
[ -e "$MTD" ] && say "MTD flags = $(cat /sys/class/mtd/mtd0/flags 2>/dev/null || echo n/a)  (0x400 = writable; missing = read-only by design)"

echo
echo "=== 1. unbind intel-spi from $PCI ==="
WAS_BOUND=0
if [ -e "$DRV/$PCI" ]; then
  echo "$PCI" > "$DRV/unbind" 2>/dev/null && WAS_BOUND=1 && ok "unbound"
else
  say "intel-spi is not bound to that device, continuing"
fi
restore_drv() { [ "$WAS_BOUND" -eq 1 ] && echo "$PCI" > "$DRV/bind" 2>/dev/null; }
trap restore_drv EXIT

echo
echo "=== 2. probe the flash ==="
if ! flashrom -p internal 2>&1 | tee /tmp/cxi5_probe.log | grep -qiE "Found .*flash chip"; then
  echo "--- flashrom output ---"; tail -15 /tmp/cxi5_probe.log | sed 's/^/  /'
  die "cannot reach the flash through internal.
       If it complains about laptops, retry with:
         flashrom -p internal:laptop=force_I_want_a_brick
       If it still fails, use an external programmer instead (see ch341a/)."
fi
grep -iE "Found chipset|^Found|FREG|read-write|read-only" /tmp/cxi5_probe.log | head -12 | sed 's/^/  /'

echo
echo "=== 3. write-protect status (informational) ==="
flashrom -p internal --wp-status 2>&1 | tail -6 | sed 's/^/  /' \
  || say "(this flashrom build does not implement --wp-status)"

echo
echo "=== 4. dump current flash (this is your backup) ==="
STAMP=$(date +%Y%m%d-%H%M%S)
mkdir -p work
CUR="work/cur-${STAMP}.rom"
flashrom -p internal -r "$CUR" 2>&1 | tail -3 | sed 's/^/  /'
[ "$(stat -c %s "$CUR" 2>/dev/null || echo 0)" -eq $((32768 * 1024)) ] || die "dump is not 32 MB"
ok "saved $CUR"
say "sha256 $(sha256sum "$CUR" | cut -d' ' -f1)"
say "COPY THIS FILE SOMEWHERE ELSE before continuing"

echo
if [ -n "$IMAGE" ]; then
  echo "=== 5. using a prepared image ==="
  [ -f "$IMAGE" ] || die "no such file: $IMAGE"
  [ "$(stat -c %s "$IMAGE")" -eq $((32768 * 1024)) ] || die "image is not 32 MB"
  PATCHED="$IMAGE"
  ok "$(basename "$PATCHED")  sha256 $(sha256sum "$PATCHED" | cut -c1-16)..."
  python3 - "$CUR" "$PATCHED" <<'PYEOF'
import sys
a = open(sys.argv[1], 'rb').read(); b = open(sys.argv[2], 'rb').read()
d = [i for i in range(len(a)) if a[i] != b[i]]
print("  differs from current flash in %d byte(s)%s"
      % (len(d), "" if not d else ", range %#x-%#x" % (d[0], d[-1])))
PYEOF
else
  echo "=== 5. build the patched image ==="
  PATCHED="work/cur-${STAMP}+emmc.rom"
  python3 "$PATCHER" "$CUR" "$PATCHED" | sed 's/^/  /' || die "patching failed"
  [ -s "$PATCHED" ] || die "no patched image produced"
fi

if [ "$APPLY" -eq 0 ]; then
  echo
  ok "dry run finished, nothing written."
  say "backup : $CUR"
  say "patched: $PATCHED"
  say "when you are happy:  sudo $0 --apply"
  [ -n "$IMAGE" ] && say "(or: sudo $0 --apply --image $PATCHED)"
  exit 0
fi

echo
echo "=== 6. write the BIOS region ==="
say "backup : $CUR"
say "rollback: flashrom -p internal -w $CUR --ifd -i bios"
read -r -p "  type YES to flash: " ans
[ "$ans" = "YES" ] || die "cancelled"
flashrom -p internal -w "$PATCHED" --ifd -i bios -N 2>&1 | tee work/flash.log | tail -10 | sed 's/^/  /'
grep -qi "VERIFIED" work/flash.log || die "verification FAILED - do not reboot, rewrite from $CUR"

echo
echo "=== 7. read back and compare ==="
flashrom -p internal -r work/after.rom 2>&1 | tail -2 | sed 's/^/  /'
python3 - "$PATCHED" work/after.rom <<'PYEOF'
import sys
a = open(sys.argv[1], 'rb').read(); b = open(sys.argv[2], 'rb').read()
d = [i for i in range(min(len(a), len(b))) if a[i] != b[i]]
print("  %d byte(s) differ from the image we wrote%s"
      % (len(d), "" if not d else ": " + str([hex(x) for x in d[:8]])))
PYEOF

cat <<'MSG'

=== done ===
The kernel's intel-spi driver was re-bound, so /dev/mtd0 is back.

Reboot and check:
    sudo reboot
    lspci -nn -s 00:1d.0                  # expect 8086:51b3 (PCH Root Port 12)
    cat /sys/bus/pci/devices/0000:00:1d.0/current_link_width
                                          # 1 once something is plugged in
    lspci -tv | grep -A1 1d.0

Nothing plugged into the slot -> link width stays 0. That is normal.
MSG
