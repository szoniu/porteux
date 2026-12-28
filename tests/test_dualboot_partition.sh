#!/usr/bin/env bash
# tests/test_dualboot_partition.sh — dual-boot formats only the partition it created
#
# Runs the real disk_execute_plan and the real sfdisk, but on an image FILE.
# Everything else that writes is a stub that only records its arguments, so no
# block device is ever touched.
set -euo pipefail
shopt -s inherit_errexit   # as in install.sh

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
source "${TUI_DIR}/progress.sh"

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
for _cmd in mkfs.ext4 mkfs.btrfs mkfs.xfs mkfs.vfat mkswap partprobe udevadm e2fsck resize2fs; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\n' "${_cmd}" "${DONE}" > "${STUBS}/${_cmd}"
done
printf '#!/bin/sh\necho 512\n' > "${STUBS}/blockdev"   # sector size
# sfdisk is real unless a scenario asks for a failure
cat > "${STUBS}/sfdisk" <<STUB
#!/usr/bin/env bash
case "\${SFDISK_MODE:-real} \$*" in
    "unreadable "*--dump*) exit 1 ;;
    "nothing "*--append*)  cat >/dev/null; exit 0 ;;
    "two "*--append*)      printf 'size=12GiB\nsize=12GiB\n' | "${SFDISK}" -q --append --force --no-reread "\${!#}"; exit ;;
esac
exec "${SFDISK}" "\$@"
STUB
chmod +x "${STUBS}"/*
export PATH="${STUBS}:${PATH}"

cleanup_target_disk() { :; }
wait_for_block_device() { return 0; }
sleep() { :; }
disk_get_partition_used_mib() { echo 1000; }
# The kernel's view. udev re-reads the table on its own, and for a moment some
# partitions are missing: the first list here lacks the last one.
lsblk() {
    local table
    table="$("${SFDISK}" --dump "${TARGET_DISK}" \
        | awk -v i="${TARGET_DISK}" 'index($1, i) == 1 { print $1, "part" }')"
    if [[ -e "${TEST_TMPDIR}/kernel-ready" ]]; then
        printf '%s\n' "${table}"
    else
        : > "${TEST_TMPDIR}/kernel-ready"
        sed '$d' <<< "${table}"
    fi
}

# _disk <layout> — a 60 GiB image:
#   hole    partitions 1, 2, 4, free space where 3 used to be
#   tight   the same, but the free space is only 1 GiB
#   holes   free areas of 8 and 6 GiB
#   dense   partitions 1, 2, free space after them
#   full    partitions 1, 3, no free space (3 is to be shrunk)
_disk() {
    TARGET_DISK="${TEST_TMPDIR}/dysk"
    rm -f "${TARGET_DISK}" "${TEST_TMPDIR}/kernel-ready"; truncate -s 60G "${TARGET_DISK}"
    local layout='label: gpt\nstart=1MiB, size=512MiB, name=ESP\n' gone=""
    case "$1" in
        hole)  layout+='size=20GiB\nsize=15GiB, name=deleted\nsize=10GiB, name=someone-else\n'; gone=3 ;;
        tight) layout+='size=20GiB\nsize=1GiB, name=deleted\nname=someone-else\n'; gone=3 ;;
        holes) layout+='start=8705MiB, size=10GiB\nstart=25089MiB\n' ;;
        dense) layout+='size=20GiB\n' ;;
        full)  layout+='size=100MiB, name=deleted\nname=someone-else\n'; gone=2 ;;
    esac
    printf '%b' "${layout}" | "${SFDISK}" -q "${TARGET_DISK}"
    if [[ -n "${gone}" ]]; then "${SFDISK}" -q --delete "${TARGET_DISK}" "${gone}"; fi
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
        if [[ "$1" == full ]]; then
            SHRINK_PARTITION="${TARGET_DISK}3" SHRINK_PARTITION_FSTYPE=ext4 SHRINK_NEW_SIZE_MIB=30000
        fi
        disk_execute_plan > "${TEST_TMPDIR}/out" 2>&1
        echo "ROOT=${ROOT_PARTITION:-}" >> "${DONE}"
    ) || echo "ABORTED" >> "${DONE}"
    sed "s|${TEST_TMPDIR}/||g" "${DONE}" | awk '
        /^mkfs/                 { print $1, $NF }
        /^ROOT=/ || /^ABORTED/  { print }' | paste -sd'|' -
}
# _refused <text> — did the last run say why, and is the table as it was?
_refused() {
    if grep -qF "$1" "${TEST_TMPDIR}/out"; then echo -n "said why"; else tail -3 "${TEST_TMPDIR}/out"; fi
    echo ", partitions: $("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | grep -c "^${TEST_TMPDIR}/dysk")"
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
assert_eq "partitions 1,2: the new partition is 3" \
    "mkfs.ext4 dysk3|ROOT=dysk3" "$(_run dense)"
assert_eq "partition 3 shrunk first: the new partition is 2" \
    "mkfs.ext4 dysk2|ROOT=dysk2" "$(_run full)"
assert_eq "and 3 has the requested size" "$(( 30000 * 2048 ))" \
    "$("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk3 :.*size= *\([0-9]*\).*|\1|p')"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: refuse before formatting when the result is unclear ==="

# The kernel stub first hides partition 4 and then shows it. Taken from the
# kernel instead of the disk, that would look like the newly created one.
assert_eq "sfdisk created nothing: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=nothing _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "found 0")"
assert_eq "two new partitions: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=two _run dense)"
assert_eq "... with a reason" "said why, partitions: 4" "$(_refused "found 2")"
assert_eq "free space below the minimum: abort before changing the table" "ABORTED" "$(_run tight)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "no partition has been created")"
assert_eq "two free areas do not add up: the larger one counts" "8192" \
    "$(_disk holes; DRY_RUN=0 disk_get_free_space_mib "${TARGET_DISK}")"
assert_eq "unreadable table: abort before changing it" "ABORTED" "$(SFDISK_MODE=unreadable _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "refusing to change it")"
assert_eq "unknown filesystem: abort before changing the table" "ABORTED" "$(FS=reiserfs _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "Unsupported FILESYSTEM")"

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
echo "=== Wizard: an earlier choice does not survive a second pass ==="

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
        disk_get_free_space_mib() { echo "${FREE:-999999}"; }
        _shrink_wizard() { return 1; }
        AVAILABLE_DISKS=("dysk|60G|test|sata") ESP_PARTITIONS=(/dev/dysk1)
        WINDOWS_DETECTED=1 WINDOWS_ESP=/dev/dysk1
        # Left over from an earlier pass over another disk
        SWAP_PARTITION=/dev/other9
        SHRINK_PARTITION=/dev/other7 SHRINK_PARTITION_FSTYPE=ntfs SHRINK_NEW_SIZE_MIB=100
        checkpoint_reached() { [[ "$1" == "${REACHED:-}" ]]; }
        _resume_target_has_system() { [[ -n "${HAS_SYSTEM:-}" ]]; }
        screen_disk_select >/dev/null 2>&1 || true
        rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
        left=""
        for var in ROOT_PARTITION SWAP_PARTITION SHRINK_PARTITION SHRINK_PARTITION_FSTYPE \
                   SHRINK_NEW_SIZE_MIB; do
            left+="${!var:+ ${var}=${!var}}"
        done
        echo "rc=${rc}${left}"
    )
}
assert_eq "ERASE refused, then 'new': nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot new)"
assert_eq "an existing partition confirmed with ERASE is kept" "rc=0 ROOT_PARTITION=/dev/dysk2" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot existing /dev/dysk2 ERASE)"
assert_eq "dual-boot, then the whole disk: nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 ERASE /dev/dysk auto ERASE)"
_new=(/dev/dysk dual-boot new /dev/dysk dual-boot new)
_kept="rc=0 ROOT_PARTITION=/dev/dysk5 SWAP_PARTITION=/dev/other9"
assert_eq "--resume after the disks phase: goes on with that partition" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 REACHED=disks _wizard "${_new[@]}")"
assert_eq "--resume onto an installed system: goes on with that partition" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 HAS_SYSTEM=1 _wizard "${_new[@]}")"
assert_eq "... and does not ask to shrink anything" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 REACHED=disks FREE=0 _wizard "${_new[@]}")"
assert_eq "--resume, but another disk chosen: not the partition found on the old one" "rc=0" \
    "$(RESUME_FOUND_PARTITION=/dev/other2 REACHED=disks _wizard "${_new[@]}")"
# A run started from an installed Linux and stopped early leaves its checkpoints
# in that system's /tmp. Finding them there does not make the partition ours.
assert_eq "--resume, only early checkpoints: 'new' does not mean that partition" "rc=0" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 REACHED=preflight _wizard "${_new[@]}")"

# ---------------------------------------------------------------------------
echo "=== Disks phase: the root partition is never a guess ==="

# Next to another Linux on ext4. _at_disks_phase <checkpoint reached> <mode>
_at_disks_phase() {
    (
        reached="$1" MODE="$2"
        checkpoint_reached() { [[ "$1" == "${reached}" ]]; }
        _resume_target_has_system() { [[ -n "${HAS_SYSTEM:-}" ]]; }
        unset ROOT_PARTITION ESP_PARTITION; TARGET_DISK=/dev/dysk FILESYSTEM=ext4
        lsblk() { printf '%s\n' "/dev/dysk1 vfat c12a7328-f81f-11d2-ba4b-00a0c93ec93b" "/dev/dysk2 ext4"; }
        _detect_and_handle_resume() { :; }; _show_phase_status() { :; }; checkpoint_set() { :; }
        _execute_phase() { :; }; maybe_exec() { :; }; dialog_msgbox() { :; }
        screen_progress >/dev/null 2>&1 || true
        echo "esp=${ESP_PARTITION:-} root=${ROOT_PARTITION:-}"
    )
}
assert_eq "fresh install: ESP is found, the other Linux is not taken as root" \
    "esp=/dev/dysk1 root=" "$(_at_disks_phase none install)"
assert_eq "disks phase already done: root is recovered" \
    "esp=/dev/dysk1 root=/dev/dysk2" "$(_at_disks_phase disks install)"
assert_eq "--resume onto an installed system: root is where it was found" \
    "esp=/dev/dysk1 root=/dev/dysk3" "$(RESUME_FOUND_PARTITION=/dev/dysk3 HAS_SYSTEM=1 _at_disks_phase none resume)"
assert_eq "--resume, but another disk chosen: root is not on the old one" \
    "esp=/dev/dysk1 root=/dev/dysk2" "$(RESUME_FOUND_PARTITION=/dev/other3 _at_disks_phase disks resume)"
assert_eq "... and never a guess when the disks phase is still ahead" \
    "esp=/dev/dysk1 root=" "$(RESUME_FOUND_PARTITION=/dev/other3 HAS_SYSTEM=1 _at_disks_phase none resume)"
# The probe only needs some block device to exist; mounting it is a stub.
_any_dev="$(find /dev -type b 2>/dev/null | head -1 || true)"
_has_system() {
    (
        DRY_RUN=0 TARGET_DISK="$1" RESUME_FOUND_PARTITION="${_any_dev}"; unset ROOT_PARTITION
        mount() { mkdir -p "${!#}/porteux/modules"; }; umount() { rm -rf "${!#}/porteux"; }
        if _resume_target_has_system; then echo yes; else echo no; fi
    )
}
if [[ "${_any_dev}" =~ ^(.*[^0-9p])p?[0-9]+$ ]]; then
    assert_eq "a system found on the selected disk is not formatted" "yes" "$(_has_system "${BASH_REMATCH[1]}")"
    assert_eq "a system found on another disk does not stop the new install" "no" "$(_has_system /dev/other)"
else
    echo "  SKIP: no block device to probe"
fi
assert_eq "--resume, only early checkpoints: root stays unknown" \
    "esp=/dev/dysk1 root=" "$(RESUME_FOUND_PARTITION=/dev/dysk3 _at_disks_phase preflight resume)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
