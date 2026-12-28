#!/usr/bin/env bash
# tests/test_dualboot_partition.sh — dual-boot formats only the partition it created
#
# Runs the real disk_execute_plan and the real sfdisk, but on an image FILE.
# mkfs is a stub that only records its arguments, and
# lsblk answers from the image, so no block device is ever touched.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

export _PORTEUX_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export TUI_DIR="${SCRIPT_DIR}/tui"
export LOG_FILE="${TEST_TMPDIR}/test.log"
export DRY_RUN=1
export NON_INTERACTIVE=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"
source "${TUI_DIR}/disk_select.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

assert_contains() {
    local desc="$1" needle="$2" haystack="$3"
    if [[ "${haystack}" == *"${needle}"* ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — '${needle}' not found in '${haystack}'"
        (( FAIL++ )) || true
    fi
}

SFDISK="$(PATH="${PATH}:/usr/sbin:/sbin" command -v sfdisk || true)"
if [[ -z "${SFDISK}" ]]; then
    echo "  FAIL: sfdisk (util-linux) is required by this test"
    exit 1
fi

# --- Stubs ------------------------------------------------------------------

# Destructive commands run as `bash -c "<cmd>"`, so they have to be shadowed
# through PATH — shell functions would not reach them.
STUBS="${TEST_TMPDIR}/bin"
DONE="${TEST_TMPDIR}/done"
mkdir -p "${STUBS}"
for _cmd in mkfs.ext4 mkfs.btrfs mkfs.xfs mkfs.vfat mkswap partprobe blockdev; do
    printf '#!/bin/sh\ncat >/dev/null 2>&1 </dev/null\necho "%s $*" >> "%s"\n' "${_cmd}" "${DONE}" \
        > "${STUBS}/${_cmd}"
done
# sfdisk is real unless a scenario asks for it to do nothing or to do too much
cat > "${STUBS}/sfdisk" <<STUB
#!/usr/bin/env bash
if [[ " \$* " == *" --append "* ]]; then
    : > "${TEST_TMPDIR}/appended"
    case "\${SFDISK_MODE:-real}" in
        nothing) cat >/dev/null; exit 0 ;;
        two)     printf 'size=12GiB\nsize=12GiB\n' | "${SFDISK}" -q --append --force --no-reread "\${!#}"; exit ;;
    esac
fi
exec "${SFDISK}" "\$@"
STUB
chmod +x "${STUBS}"/*
export PATH="${STUBS}:${PATH}"

cleanup_target_disk() { :; }
wait_for_block_device() { return 0; }
sleep() { :; }
# A stale signature left in the freed space; must not decide anything
blkid() { [[ -n "${STALE_SIGNATURE:-}" ]] && echo "${STALE_SIGNATURE}"; return 0; }
# The two queries the installer makes, answered from the image. LVM_HOLDER adds
# a volume that udev activates on somebody else's partition after partprobe.
lsblk() {
    local disk="${!#}" img="${TARGET_DISK}"
    if [[ "$*" == *SIZE* ]]; then
        "${SFDISK}" --dump "${img}" | awk -v p="${disk}" \
            '$1 == p { sub(/.*size= */, ""); sub(/,.*/, ""); print $0 * 512 }'
        return 0
    fi
    # -p gives full paths, plain NAME does not
    local strip="${img%/*}/"
    [[ "$1" == *p* || "$*" == *PATH* ]] && strip=""
    "${SFDISK}" --dump "${img}" | awk -v i="${img}" -v s="${strip}" \
        'index($1, i) == 1 { n = $1; if (s != "") sub(s, "", n); print n, "part" }'
    if [[ -n "${LVM_HOLDER:-}" && -e "${TEST_TMPDIR}/appended" ]]; then
        echo "/dev/mapper/someone-else lvm"
    fi
}

# _disk <hole|dense|tight> — 60 GiB image. "hole": partitions 1, 2, 4 and free
# space where 3 used to be; "dense": 1, 2 and free space after them; "tight":
# like "hole", but the only free space is 1 GiB.
_disk() {
    TARGET_DISK="${TEST_TMPDIR}/dysk"
    rm -f "${TARGET_DISK}" "${TEST_TMPDIR}/appended"; truncate -s 60G "${TARGET_DISK}"
    local layout='label: gpt\nstart=1MiB, size=512MiB, name=ESP\nsize=20GiB, name=windows\n'
    case "$1" in
        hole)  layout+='size=15GiB, name=deleted\nsize=10GiB, name=someone-else\n' ;;
        tight) layout+='size=1GiB, name=deleted\nname=someone-else\n' ;;
    esac
    printf '%b' "${layout}" | "${SFDISK}" -q "${TARGET_DISK}"
    if [[ "$1" != dense ]]; then "${SFDISK}" -q --delete "${TARGET_DISK}" 3; fi
}

# _run <layout> — real plan and real execution in a subshell. Prints what was
# formatted (paths relative to the image), then the final ROOT_PARTITION.
_run() {
    : > "${DONE}"
    (
        _disk "$1"
        unset ROOT_PARTITION SWAP_PARTITION BOOT_PARTITION SHRINK_PARTITION
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" ESP_REUSE=yes
        FILESYSTEM="${FS:-ext4}" SWAP_TYPE=none DISK_ACTIONS=() DISK_STDIN=() DRY_RUN=0
        disk_execute_plan > "${TEST_TMPDIR}/out" 2>&1
        echo "ROOT=${ROOT_PARTITION:-}" >> "${DONE}"
    ) || echo "ABORTED" >> "${DONE}"
    sed "s|${TEST_TMPDIR}/||g" "${DONE}" | grep -E '^(mkfs|ROOT=|ABORTED)' \
        | awk '/^ROOT=|^ABORTED/ { print; next } { print $1, $NF }' | paste -sd'|' -
}

# ---------------------------------------------------------------------------
echo "=== Dual-boot: a hole in the partition numbering ==="

# sfdisk --append reuses the first free NUMBER. With partitions 1, 2, 4 the new
# one is 3; "number of partitions + 1" and "last line of the dump" are both 4,
# which is somebody else's data.
assert_eq "partitions 1,2,4: only the new partition 3 is formatted" \
    "mkfs.ext4 dysk3|ROOT=dysk3" "$(_run hole)"
assert_eq "same with btrfs" \
    "mkfs.btrfs dysk3|ROOT=dysk3" "$(FS=btrfs _run hole)"
assert_eq "a volume activated by partprobe is not mistaken for a partition" \
    "mkfs.ext4 dysk3|ROOT=dysk3" "$(LVM_HOLDER=1 _run hole)"
assert_eq "partitions 1,2: the new partition is 3" \
    "mkfs.ext4 dysk3|ROOT=dysk3" "$(_run dense)"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: refuse before formatting when the result is unclear ==="

assert_eq "sfdisk created nothing: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=nothing _run hole)"
assert_contains "the message says why" "refusing to format" "$(cat "${TEST_TMPDIR}/out")"
assert_eq "two new partitions: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=two _run dense)"
assert_eq "free space below the minimum: abort, nothing formatted" "ABORTED" "$(_run tight)"
assert_eq "unknown filesystem: abort, nothing formatted" "ABORTED" "$(FS=reiserfs _run hole)"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: the plan never names a guessed partition ==="

_plan() {
    (
        _disk hole
        unset ROOT_PARTITION SHRINK_PARTITION
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" FILESYSTEM=ext4
        disk_plan_dualboot >/dev/null 2>&1
        echo "actions=${#DISK_ACTIONS[@]} root=[${ROOT_PARTITION:-}]"
    )
}
assert_eq "only sfdisk is planned, the partition is still unknown" "actions=1 root=[]" "$(_plan)"

# ---------------------------------------------------------------------------
echo "=== Wizard: an earlier choice does not survive 'new partition' ==="

# Answers are read in order from the arguments. The first pass picks an existing
# partition with an OS on it and does NOT confirm with ERASE; the second pass
# asks for a new partition. The refused partition must not be formatted.
_wizard() {
    (
        ANSWERS="${TEST_TMPDIR}/answers"
        printf '%s\n' "$@" > "${ANSWERS}"
        _next() { head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { _next; }
        dialog_inputbox() { _next; }
        dialog_msgbox() { :; }
        dialog_yesno() { return 0; }
        _get_partition_info_for_dialog() {
            part_items=(/dev/dysk2 "windows"); declare -gA DANGEROUS_PARTITIONS=([/dev/dysk2]=Windows)
        }
        disk_get_free_space_mib() { echo 999999; }
        AVAILABLE_DISKS=("dysk|60G|test|sata") ESP_PARTITIONS=(/dev/dysk1)
        WINDOWS_DETECTED=1 WINDOWS_ESP=/dev/dysk1
        SHRINK_PARTITION=/dev/inny7 SHRINK_PARTITION_FSTYPE=ntfs SHRINK_NEW_SIZE_MIB=100
        screen_disk_select >/dev/null 2>&1 || true
        screen_disk_select >/dev/null 2>&1 || true
        echo "root=[${ROOT_PARTITION:-}] shrink=[${SHRINK_PARTITION:-}]"
    )
}
assert_eq "ERASE refused, then 'new': nothing left to format or shrink" "root=[] shrink=[]" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 nie /dev/dysk dual-boot new)"
assert_eq "an existing partition confirmed with ERASE is kept" "root=[/dev/dysk2] shrink=[]" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 nie /dev/dysk dual-boot existing /dev/dysk2 ERASE)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
