#!/bin/bash
# emmc-unlock-flash.sh - Unlock the second M.2 slot on an Acer CXI5 (moli)
#                        with a CH341A clip, from Windows (Git Bash).
#
# Use this when you cannot / do not want to flash internally, or when the
# machine does not boot any more and you are restoring it anyway.
#
# It reads YOUR chip twice, patches the dump in place (so VPD / HWID / LAN MAC
# are whatever is already on the chip - nothing is guessed), and writes it back.
#
# REQUIREMENTS
#   - CH341A with a WSON-8 probe (the chip is XM25QH256C, 32 MB, 3.3 V; there
#     are no protruding pins, a SOIC-8 clip will NOT work)
#   - flashrom.exe: put it next to this script, or in PATH
#     (the Windows build from https://flashrom.org/ works; install the WinUSB
#      driver with Zadig for the CH341A)
#   - python3 / python on PATH
#   - mainboard battery and AC unplugged before you touch the chip
#
# USAGE
#   ./emmc-unlock-flash.sh mylabel
#
# TIMING
#   two reads ~10 min, write + verify ~10 min. The probe must not move.
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
cd "$DIR" || exit 1

PATCHER="$DIR/../patch_fw_config.py"
FLASHROM="$DIR/flashrom.exe"
[ -x "$FLASHROM" ] || FLASHROM=$(command -v flashrom.exe || command -v flashrom || true)
LABEL=${1:-cxi5}
EXPECT=$((32768 * 1024))
STAMP=$(date +%Y%m%d-%H%M%S)

say() { echo "  $*"; }
ok()  { echo "  [OK]   $*"; }
die() { echo "  [FAIL] $*" >&2; exit 1; }

[ -n "$FLASHROM" ] || die "flashrom(.exe) not found - pass it via PATH or put it here"
[ -f "$PATCHER" ] || die "patch_fw_config.py not found at $PATCHER"
PY=$(command -v python3 || command -v python || command -v py) || die "python not found"

mkdir -p work && cd work || die "cannot create work/"

echo "=== 1/6 detect the chip ==="
"$FLASHROM" -p ch341a_spi 2>&1 | grep -iE "Found|XM25" | sed 's/^/  /'
"$FLASHROM" -p ch341a_spi 2>&1 | grep -qiE "32768 kB" \
  || die "no 32 MB chip detected. Check probe orientation/pressure, and that AC + CMOS battery are disconnected"
ok "32 MB chip detected"

echo
echo "=== 2/6 read twice (~10 min, do not move the probe) ==="
R1="${LABEL}-before-${STAMP}.rom"
R2="${R1}.2"
for i in 1 2; do
  OUT=$R1; [ "$i" -ne 1 ] && OUT=$R2
  say "read $i -> $(basename "$OUT")"
  "$FLASHROM" -p ch341a_spi -r "$OUT" 2>&1 | grep -iE "Reading|done|Error" | tail -1 | sed 's/^/    /'
  [ "$(stat -c %s "$OUT" 2>/dev/null || echo 0)" -eq "$EXPECT" ] || die "read $i has the wrong size"
done
H1=$(sha256sum "$R1" | cut -d' ' -f1); H2=$(sha256sum "$R2" | cut -d' ' -f1)
[ "$H1" = "$H2" ] || die "the two reads differ - bad contact. Re-seat the probe; never use this backup"
ok "both reads identical: $H1"
rm -f "$R2"

echo
echo "=== 3/6 patch (this touches only the fw_config probes) ==="
PATCHED="${LABEL}-emmc-${STAMP}.rom"
"$PY" "$PATCHER" "$R1" "$PATCHED" | sed 's/^/  /' || die "patching failed"

echo
echo "=== 4/6 sanity-check the diff ==="
"$PY" - "$R1" "$PATCHED" <<'PYEOF' || die "unexpected diff - refusing to write"
import sys
a = open(sys.argv[1], 'rb').read(); b = open(sys.argv[2], 'rb').read()
if len(a) != len(b):
    print("  size mismatch"); sys.exit(1)
d = [i for i in range(len(a)) if a[i] != b[i]]
print("  %d byte(s) differ, range %#x-%#x" % (len(d), d[0], d[-1]))
bad = [x for x in d if a[x] != 0x20 or b[x] != 0x10]
if bad:
    print("  unexpected changes at", [hex(x) for x in bad[:8]]); sys.exit(1)
print("  the compressed ramstage stream differs as expected (it is LZMA)")
PYEOF
[ $? -eq 0 ] || die "diff check failed"

echo
echo "  backup : $DIR/work/$(basename "$R1")"
say "           copy it to another machine / USB stick NOW"
say "  rollback: ./emmc-unlock-flash.sh (again, from the backup) or flash $R1 directly"

echo
echo "=== 5/6 write the whole chip ==="
say "this overwrites IFD + ME + BIOS with the dumped-and-patched content"
read -r -p "  type FLASH to continue: " ans
[ "$ans" = "FLASH" ] || die "cancelled"
"$FLASHROM" -p ch341a_spi -w "$PATCHED" 2>&1 | tee flash.log | tail -6 | sed 's/^/  /'
grep -qi "VERIFIED" flash.log || die "verification FAILED - do not touch anything, rewrite"

echo
echo "=== 6/6 clear write protection ==="
"$FLASHROM" -p ch341a_spi --wp-disable 2>&1 | tail -1 | sed 's/^/  /'
"$FLASHROM" -p ch341a_spi --wp-range 0,0 2>&1 | tail -1 | sed 's/^/  /'

cat <<'MSG'

=== done ===
Remove the probe, reconnect the CMOS battery, close the case, power on.

Check after boot:
    lspci -nn -s 00:1d.0        # expect 8086:51b3
    python3 patch_fw_config.py --check work/<your-dump>.rom
MSG
