#!/usr/bin/env bash
# Pure-local mock tests for gpu-mode.
#
# Safety:
#   * Every test uses a throwaway directory under $TMPDIR (default /tmp).
#   * GPU_MODE_TESTING=1 requires GPU_MODE_EFIVARS_DIR to point at that
#     throwaway directory; gpu-mode refuses to run in testing mode against
#     /sys/firmware/efi/efivars.
#   * When bwrap(1) works, this whole suite re-executes with a tmpfs mounted
#     over /sys/firmware/efi/efivars.  Any accidental access to the host
#     efivarfs would therefore hit an empty tmpfs instead of real NVRAM.
#   * Nothing here calls set/self-test/restore against the real efivarfs and
#     nothing calls reboot/shutdown.
#
# Usage: bash tests/run-tests.sh
set -uo pipefail
export LC_ALL=C

READLINK="$(command -v readlink || true)"
SCRIPT_PATH="$("$READLINK" -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
ROOT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")/.." && pwd)"
GPU_MODE="$ROOT_DIR/gpu-mode"

# A non-interactive shell starts background children with SIGQUIT ignored, and
# bash cannot trap a signal that was ignored on entry.  GNU env can reset the
# disposition before exec so the SIGQUIT test exercises the real handler.
ENV_DEFAULT_SIGNAL=0
if env --default-signal=QUIT true >/dev/null 2>&1; then
  ENV_DEFAULT_SIGNAL=1
fi

# Re-exec under a mount namespace that hides the host efivarfs.  The guard is
# deliberately explicit: if bwrap exists but the tmpfs mount fails, we keep
# going and rely on gpu-mode's testing-mode real-path refusal.
if [ "${GPU_MODE_TESTS_SANDBOXED:-0}" != "1" ]; then
  if command -v bwrap >/dev/null 2>&1 && \
     bwrap --dev-bind / / --tmpfs /sys/firmware/efi/efivars true >/dev/null 2>&1; then
    export GPU_MODE_TESTS_SANDBOXED=1
    exec bwrap --dev-bind / / --tmpfs /sys/firmware/efi/efivars \
      bash "$SCRIPT_PATH" "$@"
  fi
  printf 'WARNING: bwrap sandbox unavailable; relying on gpu-mode testing-mode guard only\n' >&2
  SANDBOX=0
else
  SANDBOX=1
fi

GUID="9f33f85c-13ca-4fd1-9c4a-96217722c593"
VAR_NAME="OemMagicVariable-$GUID"
DOOR_NAME="OemMagicDoor-$GUID"
BACKUP_VAR_PREFIX="OemMagicVariable"
BACKUP_DOOR_PREFIX="OemMagicDoor"
BACKUP_RETENTION=3

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/gpu-mode-tests.XXXXXX")"
chmod 700 "$TEST_ROOT"
PASS=0
FAIL=0
SKIP=0
RC=0
LAST_OUTPUT=""
OUTPUT_FILE=""
CASE=""
FAILED_NAMES=()

cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

pass() {
  PASS=$((PASS + 1))
  printf 'ok %d - %s\n' "$((PASS + FAIL + SKIP))" "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES+=("$1")
  printf 'not ok %d - %s\n' "$((PASS + FAIL + SKIP))" "$1" >&2
  printf '  reason: %s\n' "$2" >&2
  if [ -n "${LAST_OUTPUT:-}" ]; then
    printf '  last output:\n' >&2
    printf '%s\n' "$LAST_OUTPUT" | sed 's/^/    /' >&2
  fi
}

skip() {
  SKIP=$((SKIP + 1))
  printf 'ok %d - %s # SKIP %s\n' "$((PASS + FAIL + SKIP))" "$1" "$2"
}

assert_eq() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    pass "$name"
  else
    fail "$name" "want [$want], got [$got]"
  fi
}

assert_ne() {
  local name="$1" bad="$2" got="$3"
  if [ "$bad" != "$got" ]; then
    pass "$name"
  else
    fail "$name" "did not want [$bad]"
  fi
}

assert_contains() {
  local name="$1" needle="$2" hay="${3:-$LAST_OUTPUT}"
  case "$hay" in
    *"$needle"*) pass "$name" ;;
    *) fail "$name" "output does not contain [$needle]" ;;
  esac
}

assert_not_contains() {
  local name="$1" needle="$2" hay="${3:-$LAST_OUTPUT}"
  case "$hay" in
    *"$needle"*) fail "$name" "output unexpectedly contains [$needle]" ;;
    *) pass "$name" ;;
  esac
}

assert_file_eq() {
  local name="$1" a="$2" b="$3"
  if cmp -s -- "$a" "$b"; then
    pass "$name"
  else
    fail "$name" "files differ: $a $b"
  fi
}

assert_exists() {
  local name="$1" path="$2"
  if [ -e "$path" ]; then pass "$name"; else fail "$name" "missing: $path"; fi
}

# An empty `find` used to collapse "$dir/$(find ...)" to "$dir", which always
# exists.  Assert the glob actually produced a regular file instead.
assert_found_file() {
  local name="$1" dir="$2" pattern="$3" found
  found="$(find "$dir" -maxdepth 1 -type f -name "$pattern" -printf '%p\n' 2>/dev/null | head -n 1)"
  if [ -n "$found" ] && [ -f "$found" ]; then
    pass "$name"
  else
    fail "$name" "no file matching [$pattern] in $dir"
  fi
}

assert_not_exists() {
  local name="$1" path="$2"
  if [ ! -e "$path" ]; then pass "$name"; else fail "$name" "unexpected: $path"; fi
}

assert_executable() {
  local name="$1" path="$2"
  if [ -x "$path" ]; then pass "$name"; else fail "$name" "not executable: $path"; fi
}

file_sha() {
  sha256sum -- "$1" | awk '{print $1}'
}

file_size() {
  stat -c %s -- "$1"
}

get_byte() {
  python3 - "$1" "$2" <<'PY'
import sys
p, off = sys.argv[1], int(sys.argv[2])
b = open(p, "rb").read()
if len(b) <= off:
    raise SystemExit("short file")
print(b[off])
PY
}

set_byte() {
  python3 - "$1" "$2" "$3" <<'PY'
import sys
p, off, val = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
b = bytearray(open(p, "rb").read())
if len(b) <= off:
    raise SystemExit("short file")
b[off] = val
open(p, "wb").write(b)
PY
}

create_var() {
  local path="$1" mode="$2"
  python3 - "$path" "$mode" <<'PY'
import sys
path, mode = sys.argv[1], int(sys.argv[2])
payload = bytearray(180)
for i in range(180):
    payload[i] = (i * 7 + 3) & 0xFF
payload[0x62] = mode
open(path, "wb").write(b"\x07\x00\x00\x00" + bytes(payload))
PY
}

create_door() {
  local path="$1" value="$2"
  printf '\x07\x00\x00\x00' > "$path"
  printf "\\x$(printf '%02x' "$value")" >> "$path"
}

create_backup_group() {
  local dir="$1" ts="$2" mode="${3:-0}" vbin door
  vbin="$dir/${BACKUP_VAR_PREFIX}-${mode}-${ts}.bin"
  door="$dir/${BACKUP_DOOR_PREFIX}-${ts}.bin"
  create_var "$vbin" "$mode"
  create_door "$door" 1
  file_sha "$vbin" > "$vbin.sha256"
  file_sha "$door" > "$door.sha256"
}

write_mock() {
  local path="$1"
  cat > "$path"
  chmod 755 "$path"
}

create_mocks() {
  local case_dir="$1"
  local mockbin="$case_dir/mockbin"
  mkdir -p "$mockbin" "$case_dir/mocklog"

  write_mock "$mockbin/lspci" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '01:00.0 VGA compatible controller [0300]: NVIDIA Corporation GB206M [GeForce RTX 5060 Laptop GPU] [10de:2d58] (rev a1)'
MOCK

  write_mock "$mockbin/nvidia-smi" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' 'NVIDIA GeForce RTX 5060 Laptop GPU, 3.51 W, P8, 13 MiB, 42'
MOCK

  write_mock "$mockbin/findmnt" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "${MOCK_FINDMNT_OPTS:-rw}"
MOCK

  write_mock "$mockbin/chattr" <<'MOCK'
#!/usr/bin/env bash
set -u
flag=""
path=""
for a in "$@"; do
  case "$a" in
    -i) flag=minus ;;
    +i) flag=plus ;;
  esac
  path="$a"
done
printf '%s\n' "$*" >> "${MOCK_LOG:-/dev/null}/chattr.log"
case "$flag" in
  plus)
    if [ "${MOCK_CHATTR_PLUS_FAIL:-0}" = "1" ]; then exit 1; fi
    : > "${path}.immutable"
    ;;
  minus)
    rm -f -- "${path}.immutable"
    if [ "${MOCK_CHATTR_WAIT_MINUS:-0}" = "1" ]; then
      : > "${MOCK_LOG}/chattr-minus-cleared"
      i=0
      while [ ! -e "${MOCK_LOG}/release-chattr-minus" ]; do
        sleep 0.05
        i=$((i + 1))
        if [ "$i" -ge 400 ]; then exit 8; fi
      done
    fi
    ;;
  *)     exit 2 ;;
esac
MOCK

  write_mock "$mockbin/lsattr" <<'MOCK'
#!/usr/bin/env bash
set -u
path=""
for a in "$@"; do path="$a"; done
if [ -e "${path}.immutable" ]; then
  printf '%s\n' "----i----------------- $path"
else
  printf '%s\n' "---------------------- $path"
fi
MOCK

  write_mock "$mockbin/systemctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_LOG:-/dev/null}/systemctl.log"
printf 'systemctl mock: %s\n' "$*"
MOCK

  write_mock "$mockbin/id" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "${MOCK_ID_UID:-1000}"
MOCK

  write_mock "$mockbin/sudo" <<'MOCK'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "--" ]; then shift; fi
log="${MOCK_LOG:-/dev/null}/sudo.log"
{
  printf 'argc=%s\n' "$#"
  i=0
  for a in "$@"; do
    printf 'arg%s: %s\n' "$i" "$a"
    i=$((i + 1))
  done
  env | grep -E '^(GPU_MODE_|BASH_ENV=|ENV=|PYTHONPATH=|PYTHONHOME=)' || true
} >> "$log"
case "${MOCK_SUDO_MODE:-ok}" in
  notty)
    printf 'sudo: no tty present and no askpass program specified\n' >&2
    exit 1
    ;;
  deny)
    printf 'sudo: 1 incorrect password attempt\n' >&2
    exit 1
    ;;
esac
exit "${MOCK_SUDO_RC:-0}"
MOCK
}

new_case() {
  local name="$1" mode="${2:-0}"
  CASE="$TEST_ROOT/$name"
  mkdir -p \
    "$CASE/efivars" \
    "$CASE/backups" \
    "$CASE/sys/class/power_supply/AC" \
    "$CASE/sys/class/drm/card1-eDP-1" \
    "$CASE/sys/class/backlight/amdgpu_bl1" \
    "$CASE/sys/bus/pci/devices/0000:00:01.1/power" \
    "$CASE/mockbin" \
    "$CASE/mocklog"
  printf '1\n' > "$CASE/sys/class/power_supply/AC/online"
  printf 'connected\n' > "$CASE/sys/class/drm/card1-eDP-1/status"
  printf 'active\n' > "$CASE/sys/bus/pci/devices/0000:00:01.1/power/runtime_status"
  printf '2.5 GT/s\n' > "$CASE/sys/bus/pci/devices/0000:00:01.1/current_link_speed"
  create_var "$CASE/efivars/$VAR_NAME" "$mode"
  create_door "$CASE/efivars/$DOOR_NAME" 1
  create_mocks "$CASE"
  return 0
}

run_case() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="${TEST_LOG_FILE:-$case_dir/gpu-mode.log}" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="${TEST_PATH:-$case_dir/mockbin:$PATH}" \
    MOCK_LOG="$case_dir/mocklog" \
    MOCK_CHATTR_PLUS_FAIL="${MOCK_CHATTR_PLUS_FAIL:-0}" \
    MOCK_FINDMNT_OPTS="${MOCK_FINDMNT_OPTS:-rw}" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

run_no_testing() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    -u GPU_MODE_TESTING \
    -u GPU_MODE_EFIVARS_DIR \
    -u GPU_MODE_BACKUP_DIR \
    -u GPU_MODE_LOG \
    -u GPU_MODE_SYSFS_ROOT \
    -u GPU_MODE_LOCK_FILE \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

run_real_path_guard() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR=/sys/firmware/efi/efivars \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

run_testing_efivars() {
  local case_dir="$1" efivars_dir="$2"; shift 2
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$efivars_dir" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# No GPU_MODE_TESTING, but GPU_MODE_* overrides present: all of them must be
# ignored and removed before the mock sudo boundary.  The mock `id` forces the
# non-root branch; the mock sudo only records argv/env and exits, so no real
# efivarfs, log, backup or lock is touched.
run_no_testing_overrides() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env -u GPU_MODE_TESTING -u SUDO_UID \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    MOCK_ID_UID=1000 \
    bash -x "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Non-root escalation with a fully mocked sudo.  No GPU_MODE_* overrides are
# present by default, so the script must stop at the sudo boundary and never
# touch real paths.
run_escalation_case() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env -u GPU_MODE_TESTING -u GPU_MODE_EFIVARS_DIR -u GPU_MODE_BACKUP_DIR \
      -u GPU_MODE_LOG -u GPU_MODE_SYSFS_ROOT -u GPU_MODE_LOCK_FILE \
      -u SUDO_UID \
      PATH="${TEST_PATH:-$case_dir/mockbin:$PATH}" \
      MOCK_LOG="$case_dir/mocklog" \
      MOCK_ID_UID="${MOCK_ID_UID:-1000}" \
      MOCK_SUDO_MODE="${MOCK_SUDO_MODE:-ok}" \
      MOCK_SUDO_RC="${MOCK_SUDO_RC:-0}" \
      "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Non-root escalation while hostile GPU_MODE_* variables are present.  These
# must be removed before sudo so they cannot re-enter a privileged run.
run_escalation_overrides() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  : > "$case_dir/benign-env"
  env -u SUDO_UID \
      GPU_MODE_TESTING=0 \
      GPU_MODE_EFIVARS_DIR="$case_dir/evil-efivars" \
      GPU_MODE_BACKUP_DIR="$case_dir/evil-backups" \
      GPU_MODE_LOG="$case_dir/evil.log" \
      GPU_MODE_SYSFS_ROOT="$case_dir/evil-sys" \
      GPU_MODE_LOCK_FILE="$case_dir/evil.lock" \
      BASH_ENV="$case_dir/benign-env" \
      ENV="$case_dir/benign-env" \
      PYTHONPATH="$case_dir/evil-python" \
      PYTHONHOME="$case_dir/evil-home" \
      PATH="$case_dir/mockbin:$PATH" \
      MOCK_LOG="$case_dir/mocklog" \
      MOCK_ID_UID=1000 \
      "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Non-root escalation when sudo is not installed/found.  PATH is restricted so
# the host's real sudo can never be reached.
run_escalation_nosudo() {
  local case_dir="$1"; shift
  local minbin="$case_dir/nosudo-bin"
  OUTPUT_FILE="$case_dir/output.txt"
  mkdir -p "$minbin"
  ln -sf "$(command -v bash)" "$minbin/bash"
  ln -sf "$(command -v env)" "$minbin/env"
  cat > "$minbin/id" <<'MOCK'
#!/usr/bin/env bash
printf '1000\n'
MOCK
  chmod 755 "$minbin/id"
  env -u GPU_MODE_TESTING -u GPU_MODE_EFIVARS_DIR -u GPU_MODE_BACKUP_DIR \
      -u GPU_MODE_LOG -u GPU_MODE_SYSFS_ROOT -u GPU_MODE_LOCK_FILE \
      -u SUDO_UID \
      PATH="$minbin" \
      MOCK_LOG="$case_dir/mocklog" \
      "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Non-root escalation with SUDO_UID already set: sudo would not have granted
# root, so the script must refuse instead of retrying forever.
run_escalation_loop_guard() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env -u GPU_MODE_TESTING -u GPU_MODE_EFIVARS_DIR -u GPU_MODE_BACKUP_DIR \
      -u GPU_MODE_LOG -u GPU_MODE_SYSFS_ROOT -u GPU_MODE_LOCK_FILE \
      SUDO_UID=1000 \
      PATH="$case_dir/mockbin:$PATH" \
      MOCK_LOG="$case_dir/mocklog" \
      MOCK_ID_UID=1000 \
      "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# GPU_MODE_TESTING path overrides for one state path (backup/log/lock).
run_testing_state_override() {
  local case_dir="$1" name="$2" value="$3"; shift 3
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    "$name=$value" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Testing mode with no readlink in PATH: canonicalization must fail closed.
run_testing_noreadlink() {
  local case_dir="$1"; shift
  local minbin="$case_dir/noreadlink-bin"
  OUTPUT_FILE="$case_dir/output.txt"
  mkdir -p "$minbin"
  ln -sf "$(command -v bash)" "$minbin/bash"
  ln -sf "$(command -v env)" "$minbin/env"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$minbin" \
    MOCK_LOG="$case_dir/mocklog" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# `backups` must not create its target directory, lock or log.  Point the
# backup dir at a missing final component (GNU readlink -f accepts a missing
# last component) while keeping the lock/log parents resolvable.
run_backups_missing_dir() {
  local case_dir="$1"; shift
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/fresh-backups" \
    GPU_MODE_LOG="$case_dir/mocklog/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/mocklog/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}


add_corrupting_python_wrapper() {
  local case_dir="$1"
  local real_python
  real_python="$(command -v python3)"
  cat > "$case_dir/mockbin/python3" <<MOCK
#!/usr/bin/env bash
set -u
REAL_PYTHON="$real_python"
if [ "\${1:-}" = "-" ] && [ "\${3:-}" = "write" ]; then
  path="\${4:-}"
  if [ -n "\$path" ] && [ ! -e "\${MOCK_LOG}/corrupt-used" ]; then
    : > "\${MOCK_LOG}/corrupt-used"
    "\$REAL_PYTHON" "\$@"
    rc=\$?
    if [ "\$rc" -ne 0 ]; then exit "\$rc"; fi
    "\$REAL_PYTHON" - "\$path" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
if len(b) != 184:
    raise SystemExit("unexpected size")
b[50] ^= 0xFF
open(p, "wb").write(b)
PY
    exit 0
  fi
fi
exec "\$REAL_PYTHON" "\$@"
MOCK
  chmod 755 "$case_dir/mockbin/python3"
}

# Replace python3's `write` helper with a wrapper that parks until the test
# releases it.  This creates a deterministic window in which gpu-mode has
# already cleared the immutable flag but has not written or relocked yet.
add_signal_python_wrapper() {
  local case_dir="$1"
  local real_python
  real_python="$(command -v python3)"
  cat > "$case_dir/mockbin/python3" <<MOCK
#!/usr/bin/env bash
set -u
REAL_PYTHON="$real_python"
if [ "\${1:-}" = "-" ] && [ "\${3:-}" = "write" ]; then
  : > "\${MOCK_LOG}/write-started"
  i=0
  while [ ! -e "\${MOCK_LOG}/release-write" ]; do
    sleep 0.05
    i=\$((i + 1))
    if [ "\$i" -ge 400 ]; then exit 9; fi
  done
  exit 0
fi
exec "\$REAL_PYTHON" "\$@"
MOCK
  chmod 755 "$case_dir/mockbin/python3"
}

# A wrapper that performs the mock write first, then parks.  This lets the test
# signal after the bytes have actually landed but before gpu-mode can read them
# back, so the resulting state is genuinely unknown.
add_write_then_signal_python_wrapper() {
  local case_dir="$1"
  local real_python
  real_python="$(command -v python3)"
  cat > "$case_dir/mockbin/python3" <<MOCK
#!/usr/bin/env bash
set -u
REAL_PYTHON="$real_python"
if [ "\${1:-}" = "-" ] && [ "\${3:-}" = "write" ]; then
  "\$REAL_PYTHON" "\$@"
  rc=\$?
  if [ "\$rc" -ne 0 ]; then exit "\$rc"; fi
  : > "\${MOCK_LOG}/write-done"
  i=0
  while [ ! -e "\${MOCK_LOG}/release-write" ]; do
    sleep 0.05
    i=\$((i + 1))
    if [ "\$i" -ge 400 ]; then exit 9; fi
  done
  exit 0
fi
exec "\$REAL_PYTHON" "\$@"
MOCK
  chmod 755 "$case_dir/mockbin/python3"
}

run_signal_case() {
  local case_dir="$1"; shift
  local pid waited=0 sig_opt=()
  [ "${SIGNAL_TO_SEND:-TERM}" != "QUIT" ] || sig_opt=(--default-signal=QUIT)
  OUTPUT_FILE="$case_dir/output.txt"
  env "${sig_opt[@]}" \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    MOCK_FINDMNT_OPTS="${MOCK_FINDMNT_OPTS:-rw}" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1 &
  pid=$!

  while [ ! -e "$case_dir/mocklog/write-started" ] && [ "$waited" -lt 200 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done

  if [ -e "$case_dir/mocklog/write-started" ]; then
    kill -s "${SIGNAL_TO_SEND:-TERM}" "$pid" 2>/dev/null || true
  fi
  : > "$case_dir/mocklog/release-write"
  wait "$pid" 2>/dev/null
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Signal after the mock write has landed but before gpu-mode can read it back.
run_write_signal_case() {
  local case_dir="$1"; shift
  local pid waited=0 sig_opt=()
  [ "${SIGNAL_TO_SEND:-TERM}" != "QUIT" ] || sig_opt=(--default-signal=QUIT)
  OUTPUT_FILE="$case_dir/output.txt"
  env "${sig_opt[@]}" \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    MOCK_FINDMNT_OPTS="${MOCK_FINDMNT_OPTS:-rw}" \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1 &
  pid=$!

  while [ ! -e "$case_dir/mocklog/write-done" ] && [ "$waited" -lt 200 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done

  if [ -e "$case_dir/mocklog/write-done" ]; then
    kill -s "${SIGNAL_TO_SEND:-TERM}" "$pid" 2>/dev/null || true
  fi
  : > "$case_dir/mocklog/release-write"
  wait "$pid" 2>/dev/null
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

# Signal while chattr -i has already cleared the flag but has not returned.
run_chattr_signal_case() {
  local case_dir="$1"; shift
  local pid waited=0
  OUTPUT_FILE="$case_dir/output.txt"
  env \
    GPU_MODE_TESTING=1 \
    GPU_MODE_EFIVARS_DIR="$case_dir/efivars" \
    GPU_MODE_BACKUP_DIR="$case_dir/backups" \
    GPU_MODE_LOG="$case_dir/gpu-mode.log" \
    GPU_MODE_SYSFS_ROOT="$case_dir/sys" \
    GPU_MODE_LOCK_FILE="$case_dir/backups/.gpu-mode.lock" \
    PATH="$case_dir/mockbin:$PATH" \
    MOCK_LOG="$case_dir/mocklog" \
    MOCK_FINDMNT_OPTS="${MOCK_FINDMNT_OPTS:-rw}" \
    MOCK_CHATTR_WAIT_MINUS=1 \
    "$GPU_MODE" "$@" >"$OUTPUT_FILE" 2>&1 &
  pid=$!

  while [ ! -e "$case_dir/mocklog/chattr-minus-cleared" ] && [ "$waited" -lt 200 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done

  if [ -e "$case_dir/mocklog/chattr-minus-cleared" ]; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  : > "$case_dir/mocklog/release-chattr-minus"
  wait "$pid" 2>/dev/null
  RC=$?
  LAST_OUTPUT="$(cat "$OUTPUT_FILE")"
}

assert_mode() {
  local name="$1" path="$2" want="$3"
  local got
  got="$(get_byte "$path" 102)"
  assert_eq "$name" "$want" "$got"
}

assert_only_mode_changed() {
  local name="$1" before="$2" after="$3" want="$4"
  if python3 - "$before" "$after" "$want" <<'PY'
import sys
before = open(sys.argv[1], "rb").read()
after = open(sys.argv[2], "rb").read()
want = int(sys.argv[3])
if len(before) != 184 or len(after) != 184:
    raise SystemExit("size is not 184")
if after[102] != want:
    raise SystemExit(f"mode byte is {after[102]}, want {want}")
for i in range(184):
    if i == 102:
        continue
    if before[i] != after[i]:
        raise SystemExit(f"byte {i} changed: {before[i]} -> {after[i]}")
PY
  then
    pass "$name"
  else
    fail "$name" "only offset 102 is allowed to change"
  fi
}

bin_count() {
  find "$1" -maxdepth 1 -type f -name '*.bin' | wc -l | tr -d ' '
}

sha_count() {
  find "$1" -maxdepth 1 -type f -name '*.sha256' | wc -l | tr -d ' '
}

chattr_calls() {
  [ -f "$CASE/mocklog/chattr.log" ] && cat "$CASE/mocklog/chattr.log" || true
}

printf 'test_root=%s\n' "$TEST_ROOT"
printf 'sandbox=%s (1 = host efivarfs hidden by tmpfs)\n' "$SANDBOX"
printf 'gpu_mode=%s\n' "$GPU_MODE"

# ---------------------------------------------------------------------------
# 0. Sandbox / real-path guard
# ---------------------------------------------------------------------------
if [ "$SANDBOX" = 1 ]; then
  fstype="$(findmnt -no FSTYPE --target /sys/firmware/efi/efivars 2>/dev/null | tail -n 1)"
  count="$(find /sys/firmware/efi/efivars -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
  assert_eq "sandbox: /sys/firmware/efi/efivars is tmpfs" "tmpfs" "$fstype"
  assert_eq "sandbox: host efivarfs is empty before tests" "0" "$count"
else
  skip "sandbox: host efivarfs hidden" "bwrap unavailable"
fi

new_case guard 0
run_real_path_guard "$CASE" status
assert_eq "guard: testing mode refuses real efivarfs" "1" "$RC"
assert_contains "guard: refusal is explained" "refusing"
assert_contains "guard: names real path" "/sys/firmware/efi/efivars"

new_case guardsymlinkdir 0
ln -s /sys/firmware/efi/efivars "$CASE/efivars-link"
run_testing_efivars "$CASE" "$CASE/efivars-link" status
assert_eq "guard: EFIVARS_DIR symlink to real efivarfs refused" "1" "$RC"
assert_contains "guard: EFIVARS_DIR symlink refusal explained" "refusing"
assert_contains "guard: EFIVARS_DIR symlink names label" "GPU_MODE_EFIVARS_DIR"

new_case guardsymlinkvar 0
rm -f "$CASE/efivars/$VAR_NAME"
ln -s "/sys/firmware/efi/efivars/$VAR_NAME" "$CASE/efivars/$VAR_NAME"
run_case "$CASE" status
assert_eq "guard: VAR symlink to real variable refused" "1" "$RC"
assert_contains "guard: VAR symlink refusal explained" "refusing"
assert_contains "guard: VAR symlink names label" "variable"

new_case guardsymlinkdoor 0
rm -f "$CASE/efivars/$DOOR_NAME"
ln -s "/sys/firmware/efi/efivars/$DOOR_NAME" "$CASE/efivars/$DOOR_NAME"
run_case "$CASE" status
assert_eq "guard: DOOR symlink to real variable refused" "1" "$RC"
assert_contains "guard: DOOR symlink refusal explained" "refusing"
assert_contains "guard: DOOR symlink names label" "door"

new_case guardbackup 0
run_testing_state_override "$CASE" GPU_MODE_BACKUP_DIR /var/lib/gpu-mode/backups status
assert_eq "guard: BACKUP_DIR production state refused" "1" "$RC"
assert_contains "guard: BACKUP_DIR refusal explained" "production state"
assert_contains "guard: BACKUP_DIR names label" "GPU_MODE_BACKUP_DIR"

new_case guardbackupsymlink 0
ln -s /var/lib/gpu-mode/backups "$CASE/backups-link"
run_testing_state_override "$CASE" GPU_MODE_BACKUP_DIR "$CASE/backups-link" status
assert_eq "guard: BACKUP_DIR symlink to production refused" "1" "$RC"
assert_contains "guard: BACKUP_DIR symlink explained" "symlink"
assert_contains "guard: BACKUP_DIR symlink names production" "production state"

new_case guardlog 0
run_testing_state_override "$CASE" GPU_MODE_LOG /var/log/gpu-mode.log status
assert_eq "guard: LOG_FILE production state refused" "1" "$RC"
assert_contains "guard: LOG_FILE refusal explained" "production state"
assert_contains "guard: LOG_FILE names label" "GPU_MODE_LOG"

new_case guardlock 0
run_testing_state_override "$CASE" GPU_MODE_LOCK_FILE /run/gpu-mode.lock status
assert_eq "guard: LOCK_FILE production state refused" "1" "$RC"
assert_contains "guard: LOCK_FILE refusal explained" "production state"
assert_contains "guard: LOCK_FILE names label" "GPU_MODE_LOCK_FILE"

new_case guardcanon 0
run_testing_state_override "$CASE" GPU_MODE_LOG "$CASE/no-such-parent/gpu-mode.log" status
assert_eq "guard: unresolvable testing path refused" "1" "$RC"
assert_contains "guard: canonicalization fails closed" "cannot canonicalize"
assert_contains "guard: fail-closed names label" "GPU_MODE_LOG"

new_case guardreadlink 0
run_testing_noreadlink "$CASE" status
assert_eq "guard: missing readlink refused" "1" "$RC"
assert_contains "guard: missing readlink explained" "readlink"

# GPU_MODE_* overrides must not survive into a privileged run without
# GPU_MODE_TESTING=1.  The run escalates through mock sudo, which records the
# argv and any GPU_MODE_* variables it actually receives.
new_case notesting 0
run_no_testing_overrides "$CASE" status
assert_eq "non-testing: mocked escalation succeeds" "0" "$RC"
assert_contains "non-testing: uses default efivars path" "EFIVARS_DIR=/sys/firmware/efi/efivars"
assert_not_contains "non-testing: ignores override efivars path" "$CASE/efivars"
assert_not_contains "non-testing: ignores override backup path" "$CASE/backups"
assert_exists "non-testing: mock sudo was reached" "$CASE/mocklog/sudo.log"
assert_contains "non-testing: sudo got the script" "arg0: $GPU_MODE" "$(cat "$CASE/mocklog/sudo.log")"
assert_contains "non-testing: sudo got status" "arg1: status" "$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "non-testing: GPU_MODE_TESTING not passed to sudo" "GPU_MODE_TESTING=" "$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "non-testing: EFIVARS override not passed to sudo" "GPU_MODE_EFIVARS_DIR=" "$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "non-testing: BACKUP override not passed to sudo" "GPU_MODE_BACKUP_DIR=" "$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "non-testing: LOG override not passed to sudo" "GPU_MODE_LOG=" "$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "non-testing: LOCK override not passed to sudo" "GPU_MODE_LOCK_FILE=" "$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "non-testing: override path not passed to sudo" "$CASE/efivars" "$(cat "$CASE/mocklog/sudo.log")"

# ---------------------------------------------------------------------------
# 1. Help / usage
# ---------------------------------------------------------------------------
new_case help 0
run_case "$CASE" --help
assert_eq "help: exit 0" "0" "$RC"
assert_contains "help: usage" "Usage:"
assert_contains "help: set syntax" "set 0|1|2"
assert_contains "help: restore syntax" "restore <backup.bin>"
assert_contains "help: backups command" "gpu-mode backups"
assert_contains "help: dry-run documented" "--dry-run"

new_case noargs 0
run_case "$CASE"
assert_eq "no args: exit 1" "1" "$RC"
assert_contains "no args: usage" "Usage:"

new_case badcmd 0
run_case "$CASE" frobnicate
assert_eq "unknown command: exit 1" "1" "$RC"
assert_contains "unknown command: explained" "unknown command"

new_case setnotarget 0
run_case "$CASE" set
assert_eq "set without target: exit 1" "1" "$RC"
assert_contains "set without target: usage" "set 0|1|2"

new_case setbadtarget 0
run_case "$CASE" set 3
assert_eq "set 3: exit 1" "1" "$RC"
assert_contains "set 3: invalid mode" "invalid mode"
assert_not_exists "set 3: no immutable changes" "$CASE/efivars/$VAR_NAME.immutable"

new_case setbadflag 0
run_case "$CASE" set 1 --wat
assert_eq "set bad flag: exit 1" "1" "$RC"
assert_contains "set bad flag: explained" "unknown option"

new_case restorenoarg 0
run_case "$CASE" restore
assert_eq "restore without file: exit 1" "1" "$RC"
assert_contains "restore without file: usage" "restore <backup.bin>"

new_case selftestextra 0
run_case "$CASE" self-test extra
assert_eq "self-test extra arg: exit 1" "1" "$RC"

# ---------------------------------------------------------------------------
# 1b. On-demand sudo escalation (fully mocked; the real sudo is never called)
# ---------------------------------------------------------------------------
new_case eschelp 0
run_escalation_case "$CASE" --help
assert_eq "escalation help: exit 0" "0" "$RC"
assert_contains "escalation help: usage shown" "Usage:"
assert_not_exists "escalation help: no sudo" "$CASE/mocklog/sudo.log"

new_case escnoargs 0
run_escalation_case "$CASE"
assert_eq "escalation no args: exit 1" "1" "$RC"
assert_not_exists "escalation no args: no sudo" "$CASE/mocklog/sudo.log"

new_case escbadcmd 0
run_escalation_case "$CASE" frobnicate
assert_eq "escalation unknown command: exit 1" "1" "$RC"
assert_not_exists "escalation unknown command: no sudo" "$CASE/mocklog/sudo.log"

new_case escsetnotarget 0
run_escalation_case "$CASE" set
assert_eq "escalation set without target: exit 1" "1" "$RC"
assert_not_exists "escalation set without target: no sudo" "$CASE/mocklog/sudo.log"

new_case escsetbadtarget 0
run_escalation_case "$CASE" set 3
assert_eq "escalation set 3: exit 1" "1" "$RC"
assert_contains "escalation set 3: invalid mode" "invalid mode"
assert_not_exists "escalation set 3: no sudo" "$CASE/mocklog/sudo.log"

new_case escsetbadflag 0
run_escalation_case "$CASE" set 1 --wat
assert_eq "escalation bad flag: exit 1" "1" "$RC"
assert_not_exists "escalation bad flag: no sudo" "$CASE/mocklog/sudo.log"

new_case escrestorenoarg 0
run_escalation_case "$CASE" restore
assert_eq "escalation restore without file: exit 1" "1" "$RC"
assert_not_exists "escalation restore without file: no sudo" "$CASE/mocklog/sudo.log"

new_case escstatusextra 0
run_escalation_case "$CASE" status extra
assert_eq "escalation status extra arg: exit 1" "1" "$RC"
assert_not_exists "escalation status extra arg: no sudo" "$CASE/mocklog/sudo.log"

new_case escselftestextra 0
run_escalation_case "$CASE" self-test extra
assert_eq "escalation self-test extra arg: exit 1" "1" "$RC"
assert_not_exists "escalation self-test extra arg: no sudo" "$CASE/mocklog/sudo.log"

new_case escstatus 0
run_escalation_case "$CASE" status
assert_eq "escalation status: exit 0" "0" "$RC"
assert_exists "escalation status: sudo called" "$CASE/mocklog/sudo.log"
assert_contains "escalation status: argc" "argc=2" "$(cat "$CASE/mocklog/sudo.log")"
assert_contains "escalation status: script path" "arg0: $GPU_MODE" "$(cat "$CASE/mocklog/sudo.log")"
assert_contains "escalation status: original command" "arg1: status" "$(cat "$CASE/mocklog/sudo.log")"
assert_eq "escalation status: exactly one sudo exec" "1" "$(grep -c '^argc=' "$CASE/mocklog/sudo.log")"

new_case escselftest 0
run_escalation_case "$CASE" self-test
assert_eq "escalation self-test: exit 0" "0" "$RC"
assert_contains "escalation self-test: original command" "arg1: self-test" "$(cat "$CASE/mocklog/sudo.log")"

new_case escset 0
run_escalation_case "$CASE" set 2 --dry-run --force
assert_eq "escalation set: exit 0" "0" "$RC"
log="$(cat "$CASE/mocklog/sudo.log")"
assert_contains "escalation set: mode preserved" "arg2: 2" "$log"
assert_contains "escalation set: --dry-run preserved" "arg3: --dry-run" "$log"
assert_contains "escalation set: --force preserved" "arg4: --force" "$log"

new_case escsetreboot 0
run_escalation_case "$CASE" set 1 --reboot
assert_eq "escalation set --reboot: exit 0" "0" "$RC"
log="$(cat "$CASE/mocklog/sudo.log")"
assert_contains "escalation set --reboot: mode preserved" "arg2: 1" "$log"
assert_contains "escalation set --reboot: --reboot preserved" "arg3: --reboot" "$log"

new_case escrestore 0
space_path="$CASE/backup file with spaces & 'single quotes'.bin"
run_escalation_case "$CASE" restore "$space_path"
assert_eq "escalation restore: exit 0" "0" "$RC"
assert_contains "escalation restore: path with spaces preserved" "arg2: $space_path" "$(cat "$CASE/mocklog/sudo.log")"

new_case escnosudo 0
run_escalation_nosudo "$CASE" status
assert_eq "escalation sudo missing: exit 3" "3" "$RC"
assert_contains "escalation sudo missing: explained" "sudo not found"
assert_not_exists "escalation sudo missing: no sudo log" "$CASE/mocklog/sudo.log"

new_case escdeny 0
MOCK_SUDO_MODE=deny run_escalation_case "$CASE" status
assert_eq "escalation auth denied: nonzero" "1" "$RC"
assert_contains "escalation auth denied: clear message" "incorrect password"
assert_contains "escalation auth denied: command wrapper message" "sudo command failed"
assert_not_contains "escalation auth denied: no guessed cause" "authentication denied"
assert_not_exists "escalation auth denied: does not run command" "$CASE/gpu-mode.log"

new_case escnotty 0
MOCK_SUDO_MODE=notty run_escalation_case "$CASE" status
assert_eq "escalation no tty: nonzero" "1" "$RC"
assert_contains "escalation no tty: sudo message" "no tty"
assert_contains "escalation no tty: clear message" "sudo command failed"
assert_contains "escalation no tty: preserves sudo diagnosis" "no tty"

new_case escloop 0
run_escalation_loop_guard "$CASE" status
assert_eq "escalation loop guard: exit 1" "1" "$RC"
assert_contains "escalation loop guard: refuses retry" "refusing to retry"
assert_not_exists "escalation loop guard: sudo not called again" "$CASE/mocklog/sudo.log"

new_case escenv 0
run_escalation_overrides "$CASE" status
assert_eq "escalation env: exit 0" "0" "$RC"
log="$(cat "$CASE/mocklog/sudo.log")"
assert_not_contains "escalation env: GPU_MODE_TESTING removed" "GPU_MODE_TESTING" "$log"
assert_not_contains "escalation env: EFIVARS override removed" "GPU_MODE_EFIVARS_DIR" "$log"
assert_not_contains "escalation env: BACKUP override removed" "GPU_MODE_BACKUP_DIR" "$log"
assert_not_contains "escalation env: LOG override removed" "GPU_MODE_LOG" "$log"
assert_not_contains "escalation env: SYSFS override removed" "GPU_MODE_SYSFS_ROOT" "$log"
assert_not_contains "escalation env: LOCK override removed" "GPU_MODE_LOCK_FILE" "$log"
assert_not_contains "escalation env: hostile path not passed" "$CASE/evil-efivars" "$log"
assert_not_contains "escalation env: BASH_ENV removed" "BASH_ENV=" "$log"
assert_not_contains "escalation env: ENV removed" "ENV=" "$log"
assert_not_contains "escalation env: PYTHONPATH removed" "PYTHONPATH=" "$log"
assert_not_contains "escalation env: PYTHONHOME removed" "PYTHONHOME=" "$log"

new_case esctesting 0
run_case "$CASE" status
assert_eq "escalation testing mode: still works" "0" "$RC"
assert_not_exists "escalation testing mode: never escalates" "$CASE/mocklog/sudo.log"

if [ "$SANDBOX" = 1 ]; then
  new_case escroot 0
  MOCK_ID_UID=0 run_escalation_case "$CASE" status
  assert_eq "escalation root: reaches real command without sudo" "3" "$RC"
  assert_contains "escalation root: real path check" "variable not found"
  assert_not_exists "escalation root: no sudo" "$CASE/mocklog/sudo.log"
else
  skip "escalation root: no sudo" "bwrap sandbox unavailable"
fi

# ---------------------------------------------------------------------------
# 2. status
# ---------------------------------------------------------------------------
new_case status0 0
sha_before="$(file_sha "$CASE/efivars/$VAR_NAME")"
run_case "$CASE" status
assert_eq "status: exit 0" "0" "$RC"
assert_contains "status: size" "size: 184"
assert_contains "status: attributes" "attributes: 07 00 00 00"
assert_contains "status: mode byte" "mode_byte: 0"
assert_contains "status: mode name" "mode: 0 (MSHYBRID"
assert_contains "status: file offset" "file offset 102"
assert_contains "status: sha256" "sha256: $sha_before"
assert_contains "status: door value" "door_value: 1"
assert_contains "status: lspci nvidia" "01:00.0"
assert_contains "status: edp" "card1-eDP-1: connected"
assert_contains "status: backlight" "amdgpu_bl1"
assert_contains "status: root port status" "runtime_status: active"
assert_contains "status: link speed" "current_link_speed: 2.5 GT/s"
assert_contains "status: nvidia-smi" "3.51 W"
assert_eq "status: file unchanged" "$sha_before" "$(file_sha "$CASE/efivars/$VAR_NAME")"
assert_not_exists "status: does not chattr" "$CASE/efivars/$VAR_NAME.immutable"
assert_not_exists "status: does not write log" "$CASE/gpu-mode.log"

new_case status1 1
run_case "$CASE" status
assert_contains "status mode 1: mode byte" "mode_byte: 1"
assert_contains "status mode 1: mode name" "mode: 1 (dGPU-only"

new_case status2 2
run_case "$CASE" status
assert_contains "status mode 2: mode byte" "mode_byte: 2"
assert_contains "status mode 2: mode name" "mode: 2 (iGPU-only"

new_case statusnodoor 0
rm -f "$CASE/efivars/$DOOR_NAME"
run_case "$CASE" status
assert_eq "status missing door: exit 0 (read-only report)" "0" "$RC"
assert_contains "status missing door: reports missing" "door_value: missing"

new_case statusnonvidia 0
mkdir -p "$CASE/minbin"
for c in bash env python3 stat sha256sum grep basename dirname cat id readlink; do
  ln -s "$(command -v "$c")" "$CASE/minbin/$c"
done
ln -s "$CASE/mockbin/lspci" "$CASE/minbin/lspci"
TEST_PATH="$CASE/minbin" run_case "$CASE" status
assert_eq "status without nvidia-smi: exit 0" "0" "$RC"
assert_contains "status without nvidia-smi: reports n/a" "n/a"
assert_not_contains "status without nvidia-smi: no fake reading" "3.51 W"

# ---------------------------------------------------------------------------
# 3. set --dry-run
# ---------------------------------------------------------------------------
# Recovery requires the measured machine layout, not just size/attributes.
new_case recovery 255
python3 - "$CASE/efivars/$VAR_NAME" <<'PY'
import sys
raw = bytes.fromhex("07000000051d686000001a0100ffffffff010affffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff02ffffff00000000000000000000000000000000180000000000000000000000000000000000000000000000000001000000010100000000007402ec1000ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")
b = bytearray(raw)
b[102] = 255
open(sys.argv[1], "wb").write(b)
PY
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 0 --recover-invalid --dry-run
assert_eq "recovery preview: accepts measured ff state" "0" "$RC"
assert_contains "recovery preview: invalid mode is unknown" "old: 255 (unknown)"
assert_contains "recovery preview: predicts historical hybrid hash" "e43ab5c6d3ec70966d6f3a94e6a1837d49875e88f00dd459e5c7600893dadc74"
assert_file_eq "recovery preview: no variable write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "recovery preview: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "recovery preview: no backups" "0" "$(bin_count "$CASE/backups")"
run_case "$CASE" set 0 --force
assert_eq "recovery: force alone still refuses ff" "1" "$RC"
assert_contains "recovery: explains explicit option" "--recover-invalid"
run_case "$CASE" set 0 --recover-invalid
assert_eq "recovery write: succeeds on mock" "0" "$RC"
assert_only_mode_changed "recovery write: only offset 102 changed" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME" 0
assert_found_file "recovery write: retains invalid original" "$CASE/backups" 'OemMagicVariable-255-*.bin'
assert_exists "recovery write: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"

new_case recoveryunknown 255
run_case "$CASE" set 1 --recover-invalid --force
assert_eq "recovery: refuses unmeasured layout" "1" "$RC"
assert_not_exists "recovery rejected: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "recovery rejected: no backups" "0" "$(bin_count "$CASE/backups")"

new_case recoveryoffline 255
cp -- "$TEST_ROOT/recovery/original-var.bin" "$CASE/efivars/$VAR_NAME"
printf '0\n' > "$CASE/sys/class/power_supply/AC/online"
run_case "$CASE" set 0 --recover-invalid --force
assert_eq "recovery offline force: refuses AC bypass" "1" "$RC"
assert_contains "recovery offline force: explains AC" "AC power is offline"
assert_not_exists "recovery offline force: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "recovery offline force: no backups" "0" "$(bin_count "$CASE/backups")"

new_case recoverymissingac 255
cp -- "$TEST_ROOT/recovery/original-var.bin" "$CASE/efivars/$VAR_NAME"
rm -f -- "$CASE/sys/class/power_supply/AC/online"
run_case "$CASE" set 0 --recover-invalid --force
assert_eq "recovery missing AC force: refuses" "1" "$RC"
assert_contains "recovery missing AC force: explains AC" "AC power is missing"
assert_not_exists "recovery missing AC force: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "recovery missing AC force: no backups" "0" "$(bin_count "$CASE/backups")"

new_case esccommandfailure 0
MOCK_SUDO_RC=2 run_escalation_case "$CASE" set 1
assert_eq "escalation command error: preserves exit code" "2" "$RC"
assert_not_contains "escalation command error: no false authentication claim" "authentication denied"

new_case dryrun 0
sha_before="$(file_sha "$CASE/efivars/$VAR_NAME")"
predicted="$(python3 - "$CASE/efivars/$VAR_NAME" <<'PY'
import hashlib, sys
b = bytearray(open(sys.argv[1], "rb").read())
b[102] = 2
print(hashlib.sha256(b).hexdigest())
PY
)"
run_case "$CASE" set 2 --dry-run
assert_eq "dry-run: exit 0" "0" "$RC"
assert_contains "dry-run: labels itself" "dry-run"
assert_contains "dry-run: old mode" "old: 0 (MSHYBRID"
assert_contains "dry-run: new mode" "new: 2 (iGPU-only"
assert_contains "dry-run: offset" "offset: 102"
assert_contains "dry-run: old byte" "0x00"
assert_contains "dry-run: new byte" "0x02"
assert_contains "dry-run: predicted sha" "$predicted"
assert_contains "dry-run: no changes statement" "no files changed"
assert_eq "dry-run: var unchanged" "$sha_before" "$(file_sha "$CASE/efivars/$VAR_NAME")"
assert_eq "dry-run: no backups" "0" "$(bin_count "$CASE/backups")"
assert_not_exists "dry-run: no chattr" "$CASE/mocklog/chattr.log"
assert_not_exists "dry-run: no immutable marker" "$CASE/efivars/$VAR_NAME.immutable"
assert_not_exists "dry-run: no log" "$CASE/gpu-mode.log"

new_case dryrunac 0
printf '0\n' > "$CASE/sys/class/power_supply/AC/online"
run_case "$CASE" set 2 --dry-run
assert_eq "dry-run offline AC: still previews" "0" "$RC"
assert_contains "dry-run offline AC: warns" "ac_power: offline"

new_case dryrunalready 0
run_case "$CASE" set 0 --dry-run
assert_eq "dry-run same mode: exit 0" "0" "$RC"
assert_contains "dry-run same mode: already" "already in mode 0"

new_case dryrunforce 0
run_case "$CASE" set 0 --dry-run --force
assert_eq "dry-run --force same mode: exit 0" "0" "$RC"
assert_contains "dry-run --force: still previews" "dry-run"
assert_contains "dry-run --force: old byte" "0x00"

new_case dryrundoor 0
create_door "$CASE/efivars/$DOOR_NAME" 0
run_case "$CASE" set 2 --dry-run
assert_eq "dry-run door=0: exit 1" "1" "$RC"
assert_contains "dry-run door=0: door message" "door"
assert_contains "dry-run door=0: no auto write" "not write"

new_case dryrunreboot 0
run_case "$CASE" set 1 --dry-run --reboot
assert_eq "dry-run --reboot: exit 0" "0" "$RC"
assert_contains "dry-run --reboot: says reboot requested" "reboot"
assert_not_exists "dry-run --reboot: systemctl not called" "$CASE/mocklog/systemctl.log"

# ---------------------------------------------------------------------------
# 4. set (actual write, mock files)
# ---------------------------------------------------------------------------
new_case set2 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
cp -- "$CASE/efivars/$DOOR_NAME" "$CASE/original-door.bin"
run_case "$CASE" set 2
assert_eq "set 2: exit 0" "0" "$RC"
assert_mode "set 2: mode byte" "$CASE/efivars/$VAR_NAME" 2
assert_only_mode_changed "set 2: only offset 102 changed" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME" 2
assert_found_file "set 2: variable backup created" "$CASE/backups" 'OemMagicVariable-0-*.bin'
assert_found_file "set 2: door backup created" "$CASE/backups" 'OemMagicDoor-*.bin'
assert_eq "set 2: two .bin backups" "2" "$(bin_count "$CASE/backups")"
assert_eq "set 2: two .sha256 files" "2" "$(sha_count "$CASE/backups")"
assert_eq "set 2: var backup size" "184" "$(file_size "$CASE/backups/$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicVariable-0-*.bin' -printf '%f\n' | head -n 1)")"
assert_eq "set 2: door backup size" "5" "$(file_size "$CASE/backups/$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicDoor-*.bin' -printf '%f\n' | head -n 1)")"
assert_file_eq "set 2: var backup equals pre-write" "$CASE/original-var.bin" "$CASE/backups/$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicVariable-0-*.bin' -printf '%f\n' | head -n 1)"
assert_file_eq "set 2: door backup equals pre-write" "$CASE/original-door.bin" "$CASE/backups/$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicDoor-*.bin' -printf '%f\n' | head -n 1)"
assert_eq "set 2: backup permissions" "600" "$(stat -c %a -- "$CASE/backups/$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicVariable-0-*.bin' -printf '%f\n' | head -n 1)")"
var_bak="$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicVariable-0-*.bin' -printf '%p\n' | head -n 1)"
door_bak="$(find "$CASE/backups" -maxdepth 1 -type f -name 'OemMagicDoor-*.bin' -printf '%p\n' | head -n 1)"
assert_eq "set 2: var backup .sha256 matches" "$(file_sha "$var_bak")" "$(cat "$var_bak.sha256")"
assert_eq "set 2: door backup .sha256 matches" "$(file_sha "$door_bak")" "$(cat "$door_bak.sha256")"
assert_exists "set 2: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "set 2: chattr -i called" "-i" "$(chattr_calls)"
assert_contains "set 2: chattr +i called" "+i" "$(chattr_calls)"
assert_exists "set 2: log written" "$CASE/gpu-mode.log"
assert_contains "set 2: log old mode" "old=0" "$(cat "$CASE/gpu-mode.log")"
assert_contains "set 2: log new mode" "new=2" "$(cat "$CASE/gpu-mode.log")"
assert_not_exists "set 2: systemctl not called" "$CASE/mocklog/systemctl.log"

new_case set0 1
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 0
assert_eq "set 0 from 1: exit 0" "0" "$RC"
assert_mode "set 0 from 1: mode byte" "$CASE/efivars/$VAR_NAME" 0
assert_only_mode_changed "set 0 from 1: only offset 102 changed" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME" 0
assert_eq "set 0 from 1: two .bin backups" "2" "$(bin_count "$CASE/backups")"
assert_contains "set 0 from 1: backup uses old mode" "OemMagicVariable-1-" "$(find "$CASE/backups" -maxdepth 1 -type f -name '*.bin' -printf '%f\n' | sort | tr '\n' ' ')"
assert_exists "set 0 from 1: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "set 0 from 1: log old mode" "old=1" "$(cat "$CASE/gpu-mode.log")"
assert_contains "set 0 from 1: log new mode" "new=0" "$(cat "$CASE/gpu-mode.log")"

new_case set1 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 1
assert_eq "set 1 from 0: exit 0" "0" "$RC"
assert_mode "set 1 from 0: mode byte" "$CASE/efivars/$VAR_NAME" 1
assert_only_mode_changed "set 1 from 0: only offset 102 changed" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME" 1
assert_eq "set 1 from 0: two .bin backups" "2" "$(bin_count "$CASE/backups")"
assert_contains "set 1 from 0: backup uses old mode" "OemMagicVariable-0-" "$(find "$CASE/backups" -maxdepth 1 -type f -name '*.bin' -printf '%f\n' | sort | tr '\n' ' ')"
assert_exists "set 1 from 0: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "set 1 from 0: log old mode" "old=0" "$(cat "$CASE/gpu-mode.log")"
assert_contains "set 1 from 0: log new mode" "new=1" "$(cat "$CASE/gpu-mode.log")"

new_case dryrun0 1
run_case "$CASE" set 0 --dry-run
assert_eq "dry-run 1->0: exit 0" "0" "$RC"
assert_contains "dry-run 1->0: old mode" "old: 1 (dGPU-only"
assert_contains "dry-run 1->0: new mode" "new: 0 (MSHYBRID"
assert_contains "dry-run 1->0: bytes" "0x01 -> 0x00"
assert_eq "dry-run 1->0: no backups" "0" "$(bin_count "$CASE/backups")"
assert_not_exists "dry-run 1->0: no chattr" "$CASE/mocklog/chattr.log"

new_case setalready 2
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "set same mode: exit 0" "0" "$RC"
assert_contains "set same mode: already" "already in mode 2"
assert_file_eq "set same mode: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_eq "set same mode: no backups" "0" "$(bin_count "$CASE/backups")"
assert_not_exists "set same mode: no chattr" "$CASE/mocklog/chattr.log"

new_case setforce 2
run_case "$CASE" set 2 --force
assert_eq "set same mode --force: exit 0" "0" "$RC"
assert_mode "set same mode --force: mode byte" "$CASE/efivars/$VAR_NAME" 2
assert_eq "set same mode --force: backups made" "2" "$(bin_count "$CASE/backups")"
assert_exists "set same mode --force: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"

new_case setdoor 0
create_door "$CASE/efivars/$DOOR_NAME" 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "set door=0: exit 1" "1" "$RC"
assert_contains "set door=0: explains door" "door"
assert_file_eq "set door=0: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "set door=0: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "set door=0: no backups" "0" "$(bin_count "$CASE/backups")"

new_case setdoorforce 0
create_door "$CASE/efivars/$DOOR_NAME" 0
run_case "$CASE" set 2 --force
assert_eq "set door=0 --force: exit 1 (force never writes door)" "1" "$RC"

new_case setdoormissing 0
rm -f "$CASE/efivars/$DOOR_NAME"
run_case "$CASE" set 2
assert_eq "set door missing: exit 1" "1" "$RC"
assert_contains "set door missing: not found" "not found"
assert_not_exists "set door missing: no chattr" "$CASE/mocklog/chattr.log"

new_case setdoorsize 0
printf '\x07\x00\x00\x00' > "$CASE/efivars/$DOOR_NAME"
run_case "$CASE" set 2
assert_eq "set door wrong size: exit 1" "1" "$RC"
assert_contains "set door wrong size: size message" "size"
assert_not_exists "set door wrong size: no chattr" "$CASE/mocklog/chattr.log"

new_case chattrfail 0
write_mock "$CASE/mockbin/chattr" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "chattr -i failure: exit 3" "3" "$RC"
assert_contains "chattr -i failure: message" "chattr -i"
assert_file_eq "chattr -i failure: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "chattr -i failure: immutable not claimed" "$CASE/efivars/$VAR_NAME.immutable"

new_case chattrfailcleanup 0
write_mock "$CASE/mockbin/chattr" <<'MOCK'
#!/usr/bin/env bash
set -u
flag=""
path=""
for a in "$@"; do
  case "$a" in
    -i) flag=minus ;;
    +i) flag=plus ;;
  esac
  path="$a"
done
printf '%s\n' "$*" >> "${MOCK_LOG:-/dev/null}/chattr.log"
case "$flag" in
  minus) exit 1 ;;
  plus) : > "${path}.immutable" ;;
  *) exit 2 ;;
esac
MOCK
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "chattr -i failure cleanup: exit 3" "3" "$RC"
assert_contains "chattr -i failure cleanup: +i attempted" "+i" "$(chattr_calls)"
assert_exists "chattr -i failure cleanup: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_file_eq "chattr -i failure cleanup: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"

new_case chattrplusfail 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
MOCK_CHATTR_PLUS_FAIL=1 run_case "$CASE" set 2
assert_eq "chattr +i failure: exit 2" "2" "$RC"
assert_contains "chattr +i failure: says immutable" "immutable"
assert_contains "chattr +i failure: retried by exit cleanup" "+i" "$(chattr_calls)"
assert_not_exists "chattr +i failure: flag really not restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_exists "chattr +i failure: failure logged" "$CASE/gpu-mode.log"
assert_contains "chattr +i failure: log records it" "immutable" "$(cat "$CASE/gpu-mode.log")"

new_case chattrterm 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_chattr_signal_case "$CASE" set 2
assert_eq "chattr race: exit 143" "143" "$RC"
assert_contains "chattr race: TERM handled" "SIGTERM"
assert_exists "chattr race: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "chattr race: +i called" "+i" "$(chattr_calls)"
assert_file_eq "chattr race: no write started" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"

new_case logfail 0
mkdir -p "$CASE/log-as-directory"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
TEST_LOG_FILE="$CASE/log-as-directory" run_case "$CASE" set 2
assert_eq "log write failure: write still succeeds" "0" "$RC"
assert_contains "log write failure: warns on stderr" "failed to write log"
assert_mode "log write failure: mode byte" "$CASE/efivars/$VAR_NAME" 2

new_case signalterm 0
add_signal_python_wrapper "$CASE"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_signal_case "$CASE" set 2
assert_eq "SIGTERM: exit 143" "143" "$RC"
assert_contains "SIGTERM: handler named" "SIGTERM"
assert_contains "SIGTERM: EXIT cleanup ran" "restored immutable flag"
assert_exists "SIGTERM: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "SIGTERM: chattr +i called" "+i" "$(chattr_calls)"
assert_file_eq "SIGTERM: no partial write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "SIGTERM: no systemctl" "$CASE/mocklog/systemctl.log"

new_case writesignal 0
add_write_then_signal_python_wrapper "$CASE"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_write_signal_case "$CASE" set 2
assert_eq "write signal: exit 143" "143" "$RC"
assert_contains "write signal: warns unverified" "unverified write"
assert_contains "write signal: state unknown" "state is unknown"
assert_contains "write signal: suggests status" "gpu-mode status"
assert_contains "write signal: suggests restore" "gpu-mode restore"
assert_exists "write signal: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "write signal: +i called" "+i" "$(chattr_calls)"
assert_mode "write signal: write may have landed" "$CASE/efivars/$VAR_NAME" 2
assert_contains "write signal: warning logged" "attempted-unverified" "$(cat "$CASE/gpu-mode.log")"

if [ "$ENV_DEFAULT_SIGNAL" = 1 ]; then
  new_case signalquit 0
  add_signal_python_wrapper "$CASE"
  cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
  SIGNAL_TO_SEND=QUIT run_signal_case "$CASE" set 2
  assert_eq "SIGQUIT: exit 131" "131" "$RC"
  assert_contains "SIGQUIT: handler named" "SIGQUIT"
  assert_contains "SIGQUIT: EXIT cleanup ran" "restored immutable flag"
  assert_exists "SIGQUIT: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
  assert_contains "SIGQUIT: chattr +i called" "+i" "$(chattr_calls)"
  assert_file_eq "SIGQUIT: no partial write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
  assert_not_exists "SIGQUIT: no systemctl" "$CASE/mocklog/systemctl.log"

  new_case writesignalquit 0
  add_write_then_signal_python_wrapper "$CASE"
  cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
  SIGNAL_TO_SEND=QUIT run_write_signal_case "$CASE" set 2
  assert_eq "write SIGQUIT: exit 131" "131" "$RC"
  assert_contains "write SIGQUIT: warns unverified" "unverified write"
  assert_contains "write SIGQUIT: state unknown" "state is unknown"
  assert_contains "write SIGQUIT: suggests status" "gpu-mode status"
  assert_contains "write SIGQUIT: suggests restore" "gpu-mode restore"
  assert_exists "write SIGQUIT: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
  assert_contains "write SIGQUIT: +i called" "+i" "$(chattr_calls)"
  assert_mode "write SIGQUIT: write may have landed" "$CASE/efivars/$VAR_NAME" 2
  assert_contains "write SIGQUIT: warning logged" "attempted-unverified" "$(cat "$CASE/gpu-mode.log")"
else
  skip "SIGQUIT: exit 131" "env --default-signal unavailable"
  skip "write SIGQUIT: unverified warning" "env --default-signal unavailable"
fi

new_case setac 0
printf '0\n' > "$CASE/sys/class/power_supply/AC/online"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "set AC offline: exit 1" "1" "$RC"
assert_contains "set AC offline: AC message" "AC"
assert_file_eq "set AC offline: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "set AC offline: no chattr" "$CASE/mocklog/chattr.log"

new_case setacforce 0
printf '0\n' > "$CASE/sys/class/power_supply/AC/online"
run_case "$CASE" set 2 --force
assert_eq "set AC offline --force: exit 0" "0" "$RC"
assert_mode "set AC offline --force: mode byte" "$CASE/efivars/$VAR_NAME" 2

new_case setacmissing 0
rm -rf "$CASE/sys/class/power_supply"
run_case "$CASE" set 2
assert_eq "set AC missing: exit 1" "1" "$RC"
assert_contains "set AC missing: AC message" "AC"

new_case setro 0
MOCK_FINDMNT_OPTS=ro run_case "$CASE" set 2
assert_eq "set ro efivarfs: exit 3" "3" "$RC"
assert_contains "set ro efivarfs: read-only message" "read-only"
assert_not_exists "set ro efivarfs: no chattr" "$CASE/mocklog/chattr.log"

new_case setsize 0
truncate -s 183 "$CASE/efivars/$VAR_NAME"
run_case "$CASE" set 2
assert_eq "set wrong size: exit 1" "1" "$RC"
assert_contains "set wrong size: size message" "184"
assert_not_exists "set wrong size: no chattr" "$CASE/mocklog/chattr.log"

new_case setattrs 0
set_byte "$CASE/efivars/$VAR_NAME" 0 6
run_case "$CASE" set 2
assert_eq "set wrong attrs: exit 1" "1" "$RC"
assert_contains "set wrong attrs: attr message" "attributes"
assert_not_exists "set wrong attrs: no chattr" "$CASE/mocklog/chattr.log"

new_case setmode 0
set_byte "$CASE/efivars/$VAR_NAME" 102 9
run_case "$CASE" set 2
assert_eq "set invalid current byte: exit 1" "1" "$RC"
assert_contains "set invalid current byte: mode message" "0x62"
assert_not_exists "set invalid current byte: no chattr" "$CASE/mocklog/chattr.log"

new_case setwritefail 0
chmod 0444 "$CASE/efivars/$VAR_NAME"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
if [ "$(id -u)" -eq 0 ]; then
  skip "set write failure: exit 2" "running as root ignores mode bits"
else
  assert_eq "set write failure: exit 2" "2" "$RC"
  assert_file_eq "set write failure: var unchanged" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
  assert_exists "set write failure: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
fi

new_case rollback 0
add_corrupting_python_wrapper "$CASE"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "readback mismatch: exit 2" "2" "$RC"
assert_contains "readback mismatch: reported" "readback"
assert_file_eq "readback mismatch: rolled back" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_mode "readback mismatch: mode restored" "$CASE/efivars/$VAR_NAME" 0
assert_exists "readback mismatch: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"

new_case rebootmock 0
run_case "$CASE" set 2 --reboot
assert_eq "set --reboot in testing mode: exit 0" "0" "$RC"
assert_contains "set --reboot in testing mode: no real reboot" "testing"
assert_contains "set --reboot in testing mode: says would reboot" "would run: systemctl reboot"
assert_not_exists "set --reboot in testing mode: systemctl not called" "$CASE/mocklog/systemctl.log"

# ---------------------------------------------------------------------------
# 5. self-test
# ---------------------------------------------------------------------------
new_case selftest 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
sha_before="$(file_sha "$CASE/efivars/$VAR_NAME")"
run_case "$CASE" self-test
assert_eq "self-test: exit 0" "0" "$RC"
assert_contains "self-test: success" "self-test OK"
assert_eq "self-test: sha unchanged" "$sha_before" "$(file_sha "$CASE/efivars/$VAR_NAME")"
assert_file_eq "self-test: bytes unchanged" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_mode "self-test: mode still 0" "$CASE/efivars/$VAR_NAME" 0
assert_eq "self-test: backups made" "2" "$(bin_count "$CASE/backups")"
assert_exists "self-test: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_contains "self-test: chattr -i called" "-i" "$(chattr_calls)"
assert_contains "self-test: chattr +i called" "+i" "$(chattr_calls)"

new_case selftestdoor 0
create_door "$CASE/efivars/$DOOR_NAME" 0
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" self-test
assert_eq "self-test door=0: exit 1" "1" "$RC"
assert_file_eq "self-test door=0: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "self-test door=0: no chattr" "$CASE/mocklog/chattr.log"

new_case selftestrollback 0
add_corrupting_python_wrapper "$CASE"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
sha_before="$(file_sha "$CASE/efivars/$VAR_NAME")"
run_case "$CASE" self-test
assert_eq "self-test readback mismatch: exit 2" "2" "$RC"
assert_file_eq "self-test readback mismatch: rolled back" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_eq "self-test readback mismatch: sha restored" "$sha_before" "$(file_sha "$CASE/efivars/$VAR_NAME")"
assert_exists "self-test readback mismatch: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"

# ---------------------------------------------------------------------------
# 6. restore
# ---------------------------------------------------------------------------
new_case restore 2
create_var "$CASE/restore-source.bin" 1
set_byte "$CASE/restore-source.bin" 20 170
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" restore "$CASE/restore-source.bin"
assert_eq "restore: exit 0" "0" "$RC"
assert_contains "restore no sidecar: warns not verified" "backup integrity is NOT verified"
assert_contains "restore no sidecar: reports missing" "restore-sidecar: missing"
assert_file_eq "restore: wrote full 184-byte backup" "$CASE/restore-source.bin" "$CASE/efivars/$VAR_NAME"
assert_mode "restore: restored mode" "$CASE/efivars/$VAR_NAME" 1
assert_eq "restore: target byte 20 restored" "170" "$(get_byte "$CASE/efivars/$VAR_NAME" 20)"
assert_eq "restore: pre-restore backups made" "2" "$(bin_count "$CASE/backups")"
assert_exists "restore: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
assert_exists "restore: log written" "$CASE/gpu-mode.log"

new_case restoresidecarok 0
space_source="$CASE/backup file with spaces & 'quotes' ; \$dollar \`tick\` [br].bin"
create_var "$space_source" 1
set_byte "$space_source" 30 171
file_sha "$space_source" > "$space_source.sha256"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" restore "$space_source"
assert_eq "restore sidecar: exit 0" "0" "$RC"
assert_contains "restore sidecar: verified" "restore-sidecar: verified"
assert_file_eq "restore sidecar: wrote pinned bytes" "$space_source" "$CASE/efivars/$VAR_NAME"
assert_eq "restore sidecar: special byte restored" "171" "$(get_byte "$CASE/efivars/$VAR_NAME" 30)"
assert_eq "restore sidecar: post-restore backups made" "2" "$(bin_count "$CASE/backups")"
assert_exists "restore sidecar: immutable restored" "$CASE/efivars/$VAR_NAME.immutable"
pinned_leftover="$(find "$CASE/backups" -maxdepth 1 -name '.restore-source.*' -print -quit)"
assert_eq "restore sidecar: pinned copy cleaned up" "" "$pinned_leftover"

new_case restoresidecarbad 0
create_var "$CASE/bad-source.bin" 1
printf '%064d\n' 0 > "$CASE/bad-source.bin.sha256"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" restore "$CASE/bad-source.bin"
assert_eq "restore bad sidecar: exit 1" "1" "$RC"
assert_contains "restore bad sidecar: mismatch explained" "sidecar"
assert_contains "restore bad sidecar: says mismatch" "mismatch"
assert_file_eq "restore bad sidecar: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "restore bad sidecar: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "restore bad sidecar: no backup" "0" "$(bin_count "$CASE/backups")"

new_case restoresidecarformat 0
create_var "$CASE/inject-source.bin" 1
other="$CASE/other-file.bin"
printf 'not the restore source\n' > "$other"
{ file_sha "$other"; printf '  %s\n' "$other"; } > "$CASE/inject-source.bin.sha256"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" restore "$CASE/inject-source.bin"
assert_eq "restore malicious sidecar: exit 1" "1" "$RC"
assert_contains "restore malicious sidecar: format rejected" "invalid format"
assert_contains "restore malicious sidecar: no filename redirect" "filenames are not accepted"
assert_file_eq "restore malicious sidecar: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "restore malicious sidecar: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "restore malicious sidecar: no backup" "0" "$(bin_count "$CASE/backups")"

new_case restoresidecarsymlink 0
create_var "$CASE/symlink-source.bin" 1
file_sha "$CASE/symlink-source.bin" > "$CASE/real-sidecar"
ln -s "$CASE/real-sidecar" "$CASE/symlink-source.bin.sha256"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" restore "$CASE/symlink-source.bin"
assert_eq "restore sidecar symlink: exit 1" "1" "$RC"
assert_contains "restore sidecar symlink: not a regular file" "not a regular file"
assert_file_eq "restore sidecar symlink: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
assert_not_exists "restore sidecar symlink: no chattr" "$CASE/mocklog/chattr.log"
assert_eq "restore sidecar symlink: no backup" "0" "$(bin_count "$CASE/backups")"

new_case restoremissing 0
run_case "$CASE" restore "$CASE/no-such.bin"
assert_eq "restore missing file: exit 1" "1" "$RC"
assert_not_exists "restore missing file: no chattr" "$CASE/mocklog/chattr.log"

new_case restoresize 0
head -c 183 /dev/zero > "$CASE/bad.bin"
run_case "$CASE" restore "$CASE/bad.bin"
assert_eq "restore wrong size: exit 1" "1" "$RC"
assert_contains "restore wrong size: size message" "184"
assert_not_exists "restore wrong size: no chattr" "$CASE/mocklog/chattr.log"

new_case restoreattrs 0
create_var "$CASE/bad.bin" 1
set_byte "$CASE/bad.bin" 0 6
run_case "$CASE" restore "$CASE/bad.bin"
assert_eq "restore wrong attrs: exit 1" "1" "$RC"
assert_contains "restore wrong attrs: attr message" "attributes"
assert_not_exists "restore wrong attrs: no chattr" "$CASE/mocklog/chattr.log"

new_case restoremode 0
create_var "$CASE/bad.bin" 1
set_byte "$CASE/bad.bin" 102 9
run_case "$CASE" restore "$CASE/bad.bin"
assert_eq "restore invalid target byte: exit 1" "1" "$RC"
assert_contains "restore invalid target byte: mode message" "0x62"
assert_not_exists "restore invalid target byte: no chattr" "$CASE/mocklog/chattr.log"

# ---------------------------------------------------------------------------
# 7. lock
# ---------------------------------------------------------------------------
new_case lock 0
exec 7>"$CASE/backups/.gpu-mode.lock"
flock -n 7 || fail "lock: could not take test lock" "flock failed"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" set 2
assert_eq "lock: concurrent run refused" "1" "$RC"
assert_contains "lock: lock message" "another gpu-mode"
assert_file_eq "lock: no write" "$CASE/original-var.bin" "$CASE/efivars/$VAR_NAME"
exec 7>&-
assert_not_exists "lock: no chattr" "$CASE/mocklog/chattr.log"

# ---------------------------------------------------------------------------
# 8. backup retention and read-only `backups` path command
# ---------------------------------------------------------------------------
new_case rotate4 0
for ts in 20200101-000000-000000001 20200102-000000-000000002 \
          20200103-000000-000000003 20200104-000000-000000004; do
  create_backup_group "$CASE/backups" "$ts" 0
done
run_case "$CASE" set 2
assert_eq "retention: 4 old + new keeps 3 groups (exit)" "0" "$RC"
assert_eq "retention: exactly 3 groups of .bin" "6" "$(bin_count "$CASE/backups")"
assert_eq "retention: exactly 3 groups of .sha256" "6" "$(sha_count "$CASE/backups")"
assert_not_exists "retention: oldest var bin removed" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200101-000000-000000001.bin"
assert_not_exists "retention: oldest door bin removed" "$CASE/backups/${BACKUP_DOOR_PREFIX}-20200101-000000-000000001.bin"
assert_not_exists "retention: oldest var sidecar removed" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200101-000000-000000001.bin.sha256"
assert_not_exists "retention: oldest door sidecar removed" "$CASE/backups/${BACKUP_DOOR_PREFIX}-20200101-000000-000000001.bin.sha256"
assert_not_exists "retention: second oldest group removed" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200102-000000-000000002.bin"
assert_exists "retention: third newest kept" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200103-000000-000000003.bin"
assert_exists "retention: fourth newest kept" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200104-000000-000000004.bin"
assert_found_file "retention: new variable group kept" "$CASE/backups" 'OemMagicVariable-0-*.bin'
assert_found_file "retention: new door group kept" "$CASE/backups" 'OemMagicDoor-*.bin'

new_case rotateunknown 0
for ts in 20200101-000000-000000001 20200102-000000-000000002 \
          20200103-000000-000000003 20200104-000000-000000004; do
  create_backup_group "$CASE/backups" "$ts" 0
done
printf 'keep me\n' > "$CASE/backups/notes.txt"
printf 'keep me\n' > "$CASE/backups/${BACKUP_DOOR_PREFIX}-not-a-timestamp.bin"
printf 'keep me\n' > "$CASE/backups/${BACKUP_VAR_PREFIX}-9-20200101-000000-000000009.bin"
printf 'keep me\n' > "$CASE/backups/.restore-source.123.456"
run_case "$CASE" set 2
assert_eq "retention unknown: exit 0" "0" "$RC"
assert_eq "retention unknown: 3 groups plus unknown .bin kept" "8" "$(bin_count "$CASE/backups")"
assert_exists "retention unknown: unrelated file kept" "$CASE/backups/notes.txt"
assert_exists "retention unknown: non-timestamp door file kept" "$CASE/backups/${BACKUP_DOOR_PREFIX}-not-a-timestamp.bin"
assert_exists "retention unknown: invalid-mode var file kept" "$CASE/backups/${BACKUP_VAR_PREFIX}-9-20200101-000000-000000009.bin"
assert_exists "retention unknown: pinned restore file kept" "$CASE/backups/.restore-source.123.456"

new_case rotateincomplete 0
for ts in 20200102-000000-000000002 20200103-000000-000000003 \
          20200104-000000-000000004; do
  create_backup_group "$CASE/backups" "$ts" 0
done
inc_var="$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200101-000000-000000001.bin"
create_var "$inc_var" 0
file_sha "$inc_var" > "$inc_var.sha256"
run_case "$CASE" set 2
assert_eq "retention incomplete: exit 0" "0" "$RC"
assert_contains "retention incomplete: warns" "incomplete backup group"
assert_exists "retention incomplete: variable bin kept" "$inc_var"
assert_exists "retention incomplete: variable sidecar kept" "$inc_var.sha256"
assert_not_exists "retention incomplete: door still absent" "$CASE/backups/${BACKUP_DOOR_PREFIX}-20200101-000000-000000001.bin"
assert_not_exists "retention incomplete: old complete group still rotated" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200102-000000-000000002.bin"

new_case rotatesource 0
create_backup_group "$CASE/backups" 20200101-000000-000000001 1
create_backup_group "$CASE/backups" 20200102-000000-000000002 0
create_backup_group "$CASE/backups" 20200103-000000-000000003 0
create_backup_group "$CASE/backups" 20200104-000000-000000004 0
rotate_source="$CASE/backups/${BACKUP_VAR_PREFIX}-1-20200101-000000-000000001.bin"
cp -- "$CASE/efivars/$VAR_NAME" "$CASE/original-var.bin"
run_case "$CASE" restore "$rotate_source"
assert_eq "retention restore source: exit 0" "0" "$RC"
assert_exists "retention restore source: source bin kept" "$rotate_source"
assert_exists "retention restore source: source sidecar kept" "$rotate_source.sha256"
assert_exists "retention restore source: source door kept" "$CASE/backups/${BACKUP_DOOR_PREFIX}-20200101-000000-000000001.bin"
assert_exists "retention restore source: source door sidecar kept" "$CASE/backups/${BACKUP_DOOR_PREFIX}-20200101-000000-000000001.bin.sha256"
assert_not_exists "retention restore source: unprotected old group removed" "$CASE/backups/${BACKUP_VAR_PREFIX}-0-20200102-000000-000000002.bin"
assert_file_eq "retention restore source: restore wrote source bytes" "$rotate_source" "$CASE/efivars/$VAR_NAME"

new_case backupscmd 0
run_backups_missing_dir "$CASE" backups
assert_eq "backups: exit 0" "0" "$RC"
assert_eq "backups: absolute path for cd" "$CASE/fresh-backups/" "$LAST_OUTPUT"
assert_eq "backups: stdout is one line" "1" "$(wc -l < "$OUTPUT_FILE" | tr -d ' ')"
assert_not_exists "backups: does not create directory" "$CASE/fresh-backups"
assert_not_exists "backups: does not create lock" "$CASE/mocklog/.gpu-mode.lock"
assert_not_exists "backups: does not write log" "$CASE/mocklog/gpu-mode.log"
assert_not_exists "backups: no sudo" "$CASE/mocklog/sudo.log"
assert_not_exists "backups: no chattr" "$CASE/mocklog/chattr.log"

new_case backupsbad 0
run_case "$CASE" backups extra
assert_eq "backups extra arg: exit 1" "1" "$RC"
assert_contains "backups extra arg: explained" "backups takes no arguments"
assert_not_exists "backups extra arg: no sudo" "$CASE/mocklog/sudo.log"

new_case backupsnosudo 0
run_escalation_case "$CASE" backups
assert_eq "backups non-testing: exit 0" "0" "$RC"
assert_eq "backups non-testing: production path" "/var/lib/gpu-mode/backups/" "$LAST_OUTPUT"
assert_not_exists "backups non-testing: never escalates" "$CASE/mocklog/sudo.log"

# ---------------------------------------------------------------------------
# 9. Final sandbox assertion
# ---------------------------------------------------------------------------
if [ "$SANDBOX" = 1 ]; then
  count="$(find /sys/firmware/efi/efivars -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
  assert_eq "sandbox: host efivarfs still empty after tests" "0" "$count"
fi

printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -ne 0 ]; then
  printf 'failed tests:\n' >&2
  printf '  - %s\n' "${FAILED_NAMES[@]}" >&2
  exit 1
fi
exit 0
