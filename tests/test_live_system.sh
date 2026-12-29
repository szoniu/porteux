#!/usr/bin/env bash
# tests/test_live_system.sh — the disk this system runs from is not written over
#
# A PorteuX medium that finds PorteuX on a disk starts that one, not itself. Installing
# on that disk made a new partition table and then failed at mkfs: the old system was
# gone and there was no new one.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
export SYSFS="${T}/sys" PROC_MOUNTS="${T}/mounts"
: > "${LOG_FILE}"
for _m in constants logging utils resume disk iso; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
# _from <file behind a loop device>... — what the running system is made of
_from() { rm -rf "${SYSFS}"; local n=0 f; for f in "$@"; do mkdir -p "${SYSFS}/block/loop${n}/loop"; echo "${f}" > "${SYSFS}/block/loop${n}/loop/backing_file"; n=$((n+1)); done; mkdir -p "${SYSFS}/block/loop9"; }
printf '%s\n' "aufs / aufs rw 0 0" "/dev/sr0 /mnt/sr0 iso9660 ro 0 0" "/dev/zz1 /mnt/zz1 vfat rw 0 0" "/dev/zz2 /mnt/zz2 ext4 rw 0 0" "/dev/zzz2 /mnt/zzz2 ext4 rw 0 0" > "${PROC_MOUNTS}"
_on() { _live_system_on "$1" && echo yes || echo no; }

echo "=== Where this system runs from ==="
_from /mnt/zz2/porteux/base/000-kernel.xzm /mnt/zz2/porteux/base/001-core.xzm
assert_eq "from this disk" yes "$(_on /dev/zz)"
assert_eq "not from the one with a longer name" no "$(_on /dev/zzz)"
_from /mnt/sr0/porteux/base/001-core.xzm
assert_eq "from the medium" no "$(_on /dev/zz)"
_from /memory/copy2ram/porteux/base/001-core.xzm
assert_eq "from RAM (copy2ram)" no "$(_on /dev/zz)"
_from /mnt/zz2/tmp/porteux-3.0.iso
assert_eq "an ISO mounted by the installer is no running system" no "$(_on /dev/zz)"

echo "=== Nothing is touched ==="
# Impossible device names, and everything that could change a disk only leaves a trace
_run() { ( TARGET_DISK=/dev/zz ROOT_PARTITION=/dev/zz2 ISO_FILE="${T}/x.iso" ISO_FILENAME=x.iso; : > "${ISO_FILE}"; : > "${T}/trace"
    umount() { echo umount >> "${T}/trace"; }; swapoff() { echo swapoff >> "${T}/trace"; }; mount() { echo mount >> "${T}/trace"; }; cp() { echo cp >> "${T}/trace"; }
    whole_disk_of() { echo /dev/zz; }
    "$1" ) > "${T}/out" 2>&1 && echo "went on" || echo "$(grep -o 'runs from /dev/zz' "${T}/out") $(paste -sd' ' "${T}/trace")"; }
_from /mnt/zz2/porteux/base/001-core.xzm
assert_eq "partitioning: stop before the first umount" "runs from /dev/zz " "$(_run cleanup_target_disk)"
assert_eq "copying the ISO over the files in use: the same" "runs from /dev/zz " "$(_run iso_extract)"
assert_eq "…it says what to do" "1" "$(grep -c 'Copy To RAM' "${T}/out" || true)"
_from /mnt/sr0/porteux/base/001-core.xzm
assert_eq "from the medium: goes on" "went on" "$(_run cleanup_target_disk)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
