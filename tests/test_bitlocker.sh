#!/usr/bin/env bash
# tests/test_bitlocker.sh — Windows under BitLocker is somebody's system: found, and formatted
# only after ERASE. Windows 11 encrypts by itself, so this is the usual case.
set -euo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _PORTEUX_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/log" DRY_RUN=0 NON_INTERACTIVE=1
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/disk_select.sh"; source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# LIST is what the kernel and blkid know: "path type fstype", one per line
lsblk() {
    case "$*" in
        *PARTTYPE*) ;;
        *TYPE,FSTYPE*) printf '%s\n' "${LIST}" ;;
        *NAME,SIZE,FSTYPE,LABEL*) printf '%s\n' "${LIST}" | awk '{ sub("/dev/", "", $1); print $1, "200G", $3 }' ;;
        *PATH,FSTYPE*|*NAME,FSTYPE*) printf '%s\n' "${LIST}" | awk '{ print $1, $3 }' ;;
        *) printf '%s\n' "${LIST}" | awk '{ print $1 }' | grep -xF -- "${*: -1}" || true ;;
    esac
}
mount_untouched() { return 32; }
findmnt() { return 1; }

echo "=== It is found ==="
printf 'xxx-FVE-FS-' > "${T}/locked"; printf 'xxxNTFS    ' > "${T}/open"; : > "${T}/blank"
# _scan <lines> — what is found, and is it Windows
_scan() { ( LIST="$1" ESP_PARTITIONS=() WINDOWS_DETECTED=0; declare -gA DETECTED_OSES; detect_installed_oses >/dev/null 2>&1
    for p in "${!DETECTED_OSES[@]}"; do echo -n "${p##*/}=${DETECTED_OSES[${p}]} "; done; echo "windows=${WINDOWS_DETECTED}" ); }
_found="Windows (BitLocker encrypted)"
assert_eq "by its name" "zz2=${_found} windows=1" "$(_scan "/dev/zz2 part BitLocker")"
assert_eq "by its header, where blkid has no name for it" "locked=${_found} windows=1" "$(_scan "${T}/locked part")"
assert_eq "…and where it calls it NTFS: once, without 'unreadable'" "locked=${_found} windows=1" "$(_scan "${T}/locked part ntfs")"
assert_eq "an empty partition is no Windows" "windows=0" "$(_scan "${T}/blank part")"
assert_eq "nor is any NTFS" "windows=0" "$(_scan "${T}/open part ntfs" | grep -o 'windows=.*')"
# Reading the first sector of a drive with a damaged disc takes tens of seconds
assert_eq "only partitions are read, no whole disks and no CDs" "windows=0" "$(_scan "${T}/locked rom"$'\n'"${T}/locked disk")"
assert_eq "what an earlier look or a preset says is gone" "windows=0" "$( ( declare -gA DETECTED_OSES=([/dev/old]="${_found}"); _scan "${T}/blank part" ) )"

echo "=== It is formatted only after ERASE ==="
# _list <fstype> [found] — is it on the list of what takes ERASE, and what does the list say
_list() { ( LIST=$'/dev/zz disk\n/dev/zz1 part vfat\n/dev/zz2 part '"$1"; declare -gA DETECTED_OSES=(); if [[ -n "${2:-}" ]]; then DETECTED_OSES[/dev/zz2]="$2"; fi
    _get_partition_info_for_dialog /dev/zz /dev/zz1 2>/dev/null; echo "[${!DANGEROUS_PARTITIONS[*]}] ${part_items[1]}" ); }
assert_eq "found: on the list, with a word about it" "[/dev/zz2] 200G BitLocker [${_found}]" "$(_list BitLocker "${_found}")"
assert_eq "nobody has looked: the same, by its type" "[/dev/zz2] 200G BitLocker [BitLocker, probably Windows]" "$(_list BitLocker)"
assert_eq "without a type, found by its header" "[/dev/zz2] 200G [${_found}]" "$(_list "" "${_found}")"
assert_eq "LUKS" "[/dev/zz2] 200G crypto_LUKS [encrypted data, possibly a whole system]" "$(_list crypto_LUKS)"
assert_eq "LVM" "[/dev/zz2] 200G LVM2_member [LVM, possibly a whole system]" "$(_list LVM2_member)"
assert_eq "an empty one: nothing to ask" "[] 200G" "$(_list "")"

echo "=== --install with a file asks too, or stops when nobody is there ==="
# _said <scheme> <root in the file> <lines>
_said() { ( LIST="$3" PARTITION_SCHEME="$1" TARGET_DISK=/dev/zz ROOT_PARTITION="$2"; _finished_systems 2>/dev/null ); }
assert_eq "on that partition" "/dev/zz2: BitLocker, a system in it cannot be seen" "$(_said dual-boot /dev/zz2 '/dev/zz2 part BitLocker')"
assert_eq "the whole disk" "/dev/zz2: BitLocker, a system in it cannot be seen" "$(_said auto "" $'/dev/zz disk\n/dev/zz2 part BitLocker')"
assert_eq "by its header" "${T}/locked: BitLocker, a system in it cannot be seen" "$(_said auto "" "${T}/locked part")"
assert_eq "in free space next to it: that is what a dual boot is" "" "$(_said dual-boot "" $'/dev/zz disk\n/dev/zz2 part BitLocker')"
assert_eq "an empty partition: nothing" "" "$(_said auto "" "${T}/blank part")"

echo "=== It is not offered for shrinking ==="
# An old blkid calls it NTFS, and the wizard went on to the end before the installation refused
assert_eq "called NTFS, but it is BitLocker: not on the list" "zz3" "$( (
    lsblk() { printf 'zz disk\nzz2 200G ntfs\nzz3 100G ntfs\n'; }; _partition_number() { echo 2; }; ntfsresize() { :; }; dialog_msgbox() { :; }
    _is_bitlocker() { [[ "$1" == /dev/zz2 ]]; }; dialog_radiolist() { shift; printf '%s\n' "$@" | grep '^/dev/' | sed 's|/dev/||' | paste -sd' ' - >&3; return 1; }
    declare -gA DETECTED_OSES=(); _shrink_wizard /dev/zz /dev/zz1 3>&1 >/dev/null 2>&1 ) )"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
