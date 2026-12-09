#!/usr/bin/env bash
# Read-only GPU mode state collector for MECHREVO YILONG / Arch Linux.
# Usage: ./collect-gpu-state.sh <label> [output-dir]
# Example: ./collect-gpu-state.sh hybrid-openrevo
# Reads efivars, PCI sysfs, DRM, backlight, power, kernel log. Never writes NVRAM.
set -euo pipefail
export LC_ALL=C
umask 077

LABEL="${1:-unknown}"
case "$LABEL" in
  ''|*[!A-Za-z0-9._-]*)
    printf 'collect-gpu-state: invalid label: %s\n' "$LABEL" >&2
    exit 2
    ;;
esac
# Run without sudo: readable efivars and user journal are sufficient here.
# Refuse privileged output into user-controlled paths altogether.
if [ "$(id -u)" -eq 0 ]; then
  printf 'collect-gpu-state: run as a normal user without sudo\n' >&2
  exit 1
fi
USER_HOME="$HOME"
OUTDIR="${2:-$USER_HOME/gpu-mode-data}"
if ! mkdir -p -- "$OUTDIR"; then
  printf 'collect-gpu-state: cannot create output directory: %s\n' "$OUTDIR" >&2
  exit 1
fi
TS="$(date +%Y%m%d-%H%M%S)"
if ! OUT="$(mktemp -- "$OUTDIR/${LABEL}-${TS}-XXXXXX.txt")"; then
  printf 'collect-gpu-state: cannot create report in: %s\n' "$OUTDIR" >&2
  exit 1
fi
cleanup_report() {
  rm -f -- "$OUT" 2>/dev/null || true
}
trap cleanup_report EXIT

GUID="9f33f85c-13ca-4fd1-9c4a-96217722c593"
VAR="/sys/firmware/efi/efivars/OemMagicVariable-${GUID}"
DOOR="/sys/firmware/efi/efivars/OemMagicDoor-${GUID}"

if {
  echo "# GPU mode state"
  echo "label=$LABEL"
  echo "timestamp=$(date -Is)"
  echo "kernel=$(uname -r)"
  echo "cmdline=$(cat /proc/cmdline 2>/dev/null || true)"
  echo "system=$(systemctl is-system-running 2>&1 || true)"
  echo "uptime=$(uptime -p 2>/dev/null || uptime)"
  echo "dmi_product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
  echo "dmi_board=$(cat /sys/class/dmi/id/board_name 2>/dev/null || true)"
  echo "bios=$(cat /sys/class/dmi/id/bios_version 2>/dev/null || true) $(cat /sys/class/dmi/id/bios_date 2>/dev/null || true)"
  echo

  echo "## NVRAM"
  if [ -r "$VAR" ]; then
    echo "var=$VAR"
    echo "size=$(stat -c %s "$VAR")"
    echo "sha256=$(sha256sum "$VAR" | cut -d' ' -f1)"
    echo "attrs_hex=$(xxd -p -l 4 "$VAR")"
    echo "door_path=$DOOR"
    echo "door_size=$(stat -c %s "$DOOR" 2>/dev/null || echo missing)"
    echo "door_hex=$(xxd -p "$DOOR" 2>/dev/null | tr -d '\n' || true)"
    python3 - "$VAR" "$DOOR" <<'PY'
import hashlib
import sys

p, door = sys.argv[1], sys.argv[2]
b = open(p, "rb").read()
print(f"file_len={len(b)} payload_len={len(b)-4}")
print(f"attrs={b[:4].hex()}")
for name, off in (("ProjectID", 0x06), ("APVersion", 0x43), ("OemDisplayMode", 0x62)):
    v = b[4 + off] if len(b) > 4 + off else None
    print(f"data_{off:#04x}_{name}={v if v is not None else 'short'}")
print(f"sha256_file={hashlib.sha256(b).hexdigest()}")
print(f"sha256_payload={hashlib.sha256(b[4:]).hexdigest()}")
try:
    d = open(door, "rb").read()
    print(f"door_data={d[4] if len(d) > 4 else 'short'}")
except Exception as e:
    print(f"door_data=error:{e}")
PY
  else
    echo "var=$VAR (not readable)"
  fi
  echo

  echo "## PCI"
  echo "nvidia_lspci:"
  lspci -nn 2>/dev/null | grep -i -E "nvidia|10de" || echo "  (none)"
  echo "bus01:"
  lspci -nn 2>/dev/null | grep -E "^01:" || echo "  (none)"
  for dev in /sys/bus/pci/devices/0000:01:00.0 /sys/bus/pci/devices/0000:01:00.1; do
    [ -e "$dev" ] || continue
    echo "dev=$(basename "$dev")"
    for a in power/runtime_status power/control d3cold_allowed current_link_speed current_link_width max_link_speed max_link_width; do
      printf '  %-24s %s\n' "$a" "$(cat "$dev/$a" 2>/dev/null || echo -)"
    done
  done
  for a in power/runtime_status power/control d3cold_allowed current_link_speed current_link_width; do
    printf 'rootport %-24s %s\n' "$a" "$(cat "/sys/bus/pci/devices/0000:00:01.1/$a" 2>/dev/null || echo -)"
  done
  if [ "$(id -u)" -eq 0 ]; then
    echo "rootport_link:"
    lspci -vv -s 00:01.1 2>/dev/null | grep -E "LnkCap|LnkSta" || true
  else
    echo "rootport_link: (run as root for LnkCap/LnkSta)"
  fi
  echo

  echo "## NVIDIA"
  echo "modules:"
  lsmod 2>/dev/null | grep -i nvidia || echo "  (none)"
  echo "dev_nodes:"
  ls -l /dev/nvidia* 2>/dev/null || echo "  (none)"
  echo "nvidia_smi:"
  timeout 15 nvidia-smi --query-gpu=name,power.draw,pstate,memory.used,temperature.gpu --format=csv,noheader 2>&1 || true
  echo

  echo "## Display"
  for f in /sys/class/drm/card*-*/status; do
    [ -e "$f" ] || continue
    echo "$(basename "$(dirname "$f")")/$(basename "$f")=$(cat "$f" 2>/dev/null)"
  done
  echo "backlights:"
  ls /sys/class/backlight/ 2>/dev/null || echo "  (none)"
  for b in /sys/class/backlight/*; do
    [ -e "$b" ] || continue
    echo "  $(basename "$b"): brightness=$(cat "$b/brightness" 2>/dev/null || echo -) max=$(cat "$b/max_brightness" 2>/dev/null || echo -)"
  done
  echo

  echo "## Power"
  for p in /sys/class/power_supply/*; do
    [ -e "$p" ] || continue
    echo "$(basename "$p"): online=$(cat "$p/online" 2>/dev/null || echo -) status=$(cat "$p/status" 2>/dev/null || echo -) capacity=$(cat "$p/capacity" 2>/dev/null || echo -)%"
  done
  echo

  echo "## Kernel log (filtered)"
  journalctl -k -b --no-pager 2>/dev/null | grep -i -E "nvidia|01:00|PEGP|amdgpu" | tail -80 || true
  echo

  echo "## KEY=value"
  if [ -r "$VAR" ]; then
    python3 - "$VAR" "$DOOR" <<'PY'
import sys

p, door = sys.argv[1], sys.argv[2]
b = open(p, "rb").read()
print(f"MODE={b[4 + 0x62] if len(b) > 4 + 0x62 else 'unknown'}")
try:
    d = open(door, "rb").read()
    print(f"DOOR={d[4] if len(d) > 4 else 'unknown'}")
except Exception as e:
    print(f"DOOR=error:{e}")
PY
  else
    echo "MODE=unknown"
    echo "DOOR=unknown"
  fi
} > "$OUT" 2>&1; then
  trap - EXIT
else
  rc=$?
  printf 'collect-gpu-state: failed while writing report: %s\n' "$OUT" >&2
  exit "$rc"
fi

echo "$OUT"
