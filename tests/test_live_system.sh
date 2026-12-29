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
# Without lsblk for made-up devices: the name without the number, and one mapped device
whole_disk_of() { case "$1" in /dev/mapper/px) echo /dev/zz ;; *) echo "${1%%[0-9]*}" ;; esac; }
_on() { _live_system_on "$1" && echo yes || echo no; }

echo "=== Where this system runs from ==="
_from /mnt/zz2/porteux/base/000-kernel.xzm /mnt/zz2/porteux/base/001-core.xzm
assert_eq "from this disk" yes "$(_on /dev/zz)"
assert_eq "not from the one with a longer name" no "$(_on /dev/zzz)"
_from /mnt/sr0/porteux/base/001-core.xzm
assert_eq "from the medium" no "$(_on /dev/zz)"
_from /memory/copy2ram/porteux/base/001-core.xzm
assert_eq "from RAM (copy2ram)" no "$(_on /dev/zz)"
echo "/dev/zz2 ${MOUNTPOINT} ext4 rw 0 0" >> "${PROC_MOUNTS}"
_from "${MOUNTPOINT}/tmp/porteux-3.0.iso"
assert_eq "the ISO that the installer has mounted is no running system" no "$(_on /dev/zz)"
_from /mnt/zz2/iso/porteux-3.0.iso
assert_eq "an ISO on the disk (from=)" yes "$(_on /dev/zz)"
_from /memory/copy2ram/porteux/base/001-core.xzm
mkdir -p "${SYSFS}/fs/aufs/si_1"; echo "/mnt/zz2/porteux/changes=rw" > "${SYSFS}/fs/aufs/si_1/br0"; echo 64 > "${SYSFS}/fs/aufs/si_1/brid0"
assert_eq "modules in RAM, but the changes go to the disk" yes "$(_on /dev/zz)"
echo "/dev/mapper/px /mnt/px ext4 rw 0 0" >> "${PROC_MOUNTS}"; _from /mnt/px/porteux/base/001-core.xzm
assert_eq "from a mapped device on the disk" yes "$(_on /dev/zz)"

echo "=== Nothing is touched ==="
# Impossible device names, and everything that could change a disk only leaves a trace
_run() { ( TARGET_DISK=/dev/zz ROOT_PARTITION=/dev/zz2 ISO_FILE="${T}/x.iso" ISO_FILENAME=x.iso; : > "${ISO_FILE}"; : > "${T}/trace"
    umount() { echo umount >> "${T}/trace"; }; swapoff() { echo swapoff >> "${T}/trace"; }; mount() { echo mount >> "${T}/trace"; }; cp() { echo cp >> "${T}/trace"; }
    if [[ -n "${BUSY:-}" ]]; then umount() { echo "umount" >> "${T}/trace"; return 1; }; fi
    "$1" ) > "${T}/out" 2>&1 && echo "went on" || echo "$(grep -o 'runs from /dev/zz' "${T}/out") $(paste -sd' ' "${T}/trace")"; }
_from /mnt/zz2/porteux/base/001-core.xzm
assert_eq "partitioning: stop before the first umount" "runs from /dev/zz " "$(_run cleanup_target_disk)"
assert_eq "copying the ISO over the files in use: the same" "runs from /dev/zz " "$(_run iso_extract)"
assert_eq "…it says what to do" "1" "$(grep -c 'Copy To RAM' "${T}/out" || true)"
_from /mnt/sr0/porteux/base/001-core.xzm
assert_eq "from the medium: goes on" "went on" "$(_run cleanup_target_disk)"
assert_eq "something else holds the disk: stop before the partition table" " umount" "$(BUSY=1 _run cleanup_target_disk)"
echo '/dev/zz3 /media/Disk\0401 ext4 rw 0 0' >> "${PROC_MOUNTS}"
assert_eq "a path with a space: found busy as well" "1" "$(BUSY=1 _run cleanup_target_disk >/dev/null; grep -c 'in use' "${T}/out" || true)"
assert_eq "…and unmounted by its real name" "1" "$( ( _run() { :; }; TARGET_DISK=/dev/zz; umount() { echo "[$1]"; }; swapoff() { :; }; whole_disk_of() { echo /dev/other; }; cleanup_target_disk ) 2>/dev/null | grep -cF '[/media/Disk 1]' || true)"
assert_eq "…and it says what" "1" "$(grep -c 'is in use and cannot be unmounted' "${T}/out" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
