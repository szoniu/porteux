#!/usr/bin/env bash
# tests/test_progress.sh — when the disk may be partitioned, and when never
#
# The real screen_progress. Only the steps that touch a disk are stubbed; each
# leaves a trace, so the assertions are about what would have happened, in order.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _PORTEUX_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=0
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk hooks preset; do
    source "${LIB_DIR}/${_m}.sh"
done
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}
assert_contains() {
    if [[ "$3" == *"$2"* ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — '$2' not in: ${3:0:300}"; (( FAIL++ )) || true
    fi
}

# The code checks [[ -b ]], so it takes a real device node. Nothing opens it:
# mounting and partitioning are stubbed.
R=$(lsblk -dnpo NAME 2>/dev/null | head -1) || true
if [[ ! -b "${R:-}" ]]; then
    echo "  FAIL: this test needs a machine with a block device"; exit 1
fi

# _go <mode> <checkpoints> <root in the config> <what mounting gives: root|other|nothing> <answer to "Resume?"> [VAR=value...]
_go() {
    (
        MODE="$1" ROOT_PARTITION="$3" ESP_PARTITION=/dev/x1 TARGET_DISK=/dev/x PARTITION_SCHEME=auto
        local gives="$4" answer="$5" c v
        RESUME_FOUND_PARTITION=""; if [[ "${MODE}" == resume ]]; then RESUME_FOUND_PARTITION="$3"; fi
        # LEFT: an earlier attempt in this session, still mounted from this device
        LEFT=""
        rm -rf "${T}/cp" "${MOUNTPOINT}"; mkdir -p "${T}/cp" "${MOUNTPOINT}"
        for c in $2; do touch "${T}/cp/${c}"; done
        : > "${T}/trace"
        shift 5; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        _t() { echo "$1" >> "${T}/trace"; }
        if [[ -n "${LEFT}" ]]; then
            mkdir -p "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"
            for c in ${LEFT_CPS:-preflight disks iso_extract}; do touch "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/${c}"; done
        fi

        disk_execute_plan() {
            _t FORMAT; gives=root; ROOT_PARTITION="${R}"
            # The real one unmounts what was left there; this is where it goes
            if [[ -n "${LEFT}" ]]; then rm -rf "${T}/old"; mv "${MOUNTPOINT}" "${T}/old"; mkdir "${MOUNTPOINT}"; LEFT=""; fi
        }
        mount_filesystems() { local c; _t mount; for c in ${APPEARS:-}; do mkdir -p "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"; touch "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/${c}"; done; }
        lsblk() { case "$*" in "-nrpo NAME,FSTYPE "*) if [[ "${ON_DISK:-}" == broken ]]; then return 1; fi; echo "/dev/x"; echo "/dev/x2 ${ON_DISK:-ext4}" ;; "-nrpo NAME /dev/x2") echo /dev/x2 ;; "-nsrpo NAME,TYPE /dev/x"*) echo "/dev/x disk" ;; "-nsrpo NAME,TYPE"*) echo "/dev/y disk" ;; esac; }
        _mounted_root_device() {
            if [[ -n "${LEFT}" ]]; then echo "${LEFT}"; return 0; fi
            grep -q mount "${T}/trace" || return 0
            case "${gives}" in root) echo "${ROOT_PARTITION}" ;; other) echo /dev/other2 ;; esac
        }
        mountpoint() { [[ -n "$(_mounted_root_device)" ]]; }
        get_uuid() { echo "uuid-of-$1"; }
        # What lies on the disk while it is not mounted: ON_DISK its kind, HAS the checkpoints
        with_installed_root() { local c d="${T}/used"; [[ -z "${UNMOUNTABLE:-}" ]] || return 32; rm -rf "${d}"; mkdir -p "${d}${CHECKPOINT_DIR_SUFFIX}" "${d}/lost+found" "${d}/home"; touch "${d}/lost+found/x"
            if [[ -n "${LEFT}" ]]; then d="${MOUNTPOINT}"; fi
            for c in ${HAS:-}; do touch "${d}${CHECKPOINT_DIR_SUFFIX}/${c}"; done; [[ -z "${OS:-}" ]] || { mkdir -p "${d}/${OS%/*}"; ln -s /gone "${d}/${OS}"; }; "${@:3}" "${d}"; }
        dialog_inputbox() { echo "${TYPED:-}"; }
        journal_knows_more() { [[ -n "${DIRTY:-}" ]]; }; fstype_on() { echo "${2:-}"; }
        preflight_checks() { :; }
        iso_download() { _t iso; }; _show_phase_status() { :; }; log_relocate_to_target() { :; }
        for v in iso_verify iso_extract bootloader_install persistence_setup modules_download_optional \
                 system_configure system_create_users umpc_apply_quirks system_finalize; do eval "${v}() { :; }"; done
        modules_list_installed() { _t end; }
        iso_cleanup() { echo "cleanup $([[ -e "${CHECKPOINT_DIR}/iso_extract" ]] && echo after || echo before)" > "${T}/iso"; }
        dialog_infobox() { :; }; dialog_msgbox() { :; }
        dialog_yesno() { [[ "${answer}" == yes ]]; }
        screen_progress
    ) >/dev/null 2>"${T}/err" || echo "STOP" >> "${T}/trace"
    paste -sd' ' "${T}/trace"
}

echo "=== New installation ==="
assert_eq "partitions once, then the rest" "FORMAT mount iso end" "$(_go full "" "" root yes)"

assert_eq "the ISO goes only when its extraction is recorded" "cleanup after" "$(cat "${T}/iso")"

echo "=== --resume never partitions (porteux#7) ==="
# The first mount is for looking at the checkpoints, the second is the disks phase,
# which is skipped when its checkpoint is there
assert_eq "the disks checkpoint is there" "mount iso end" "$(_go resume disks "${R}" root yes)"
assert_eq "it is missing, the installation is not" "mount mount iso end" "$(_go resume users "${R}" root yes)"
assert_eq "no checkpoint that would prove anything: still only mounts" "mount mount iso end" "$(_go resume preflight "${R}" root yes)"
assert_eq "the partition cannot be mounted: stop" "mount STOP" "$(_go resume "disks users" "${R}" nothing yes)"
assert_contains "…with a reason" "cannot be mounted" "$(cat "${T}/err")"
# Dropping them would run every phase again over a finished system
assert_eq "…and the checkpoints stay" "disks users" "$(command ls "${T}/cp" | paste -sd' ' -)"
assert_eq "something else is mounted there: stop" "mount STOP" "$(_go resume disks "${R}" other yes)"
assert_eq "no such partition: stop" "STOP" "$(_go resume disks /dev/none2 root yes)"
assert_eq "unattended: the same" "mount STOP" "$(_go resume disks "${R}" nothing yes NON_INTERACTIVE=1)"
assert_eq "answer No: stop, a new installation goes through the wizard" "mount STOP" "$(_go resume disks "${R}" root no)"
assert_contains "…with a reason" "Nothing was changed" "$(cat "${T}/err")"

echo "=== The next run in the same session ==="
_left() { command ls "${T}/old${CHECKPOINT_DIR_SUFFIX}" 2>/dev/null | paste -sd' ' -; }
assert_eq "stopped before partitioning: partitions" "FORMAT mount iso end" "$(_go install preflight "" root yes)"
# A copy left in /tmp says nothing about the disk chosen now
assert_eq "checkpoints of another disk in /tmp are not ours" "FORMAT mount iso end" "$(_go full "disks users" "" root yes)"
assert_eq "…nor on an existing partition" "FORMAT mount iso end" "$(_go full "disks users" "${R}" root yes)"

assert_eq "still mounted, the config names that root: goes on" "iso end" "$(_go install "" "${R}" root yes LEFT="${R}")"
assert_eq "…also when the disks checkpoint has gone missing" "mount iso end" \
    "$(LEFT_CPS="preflight iso_extract" _go install "" "${R}" root yes LEFT="${R}")"
assert_eq "still mounted, the config does not name it: stop, not FORMAT" "STOP" "$(_go install "" "" root yes LEFT=/dev/x2)"
assert_contains "…and points to --resume" "install.sh --resume" "$(cat "${T}/err")"
# The wizard has just asked for ERASE on that disk; --install asks nothing at all, and SSH
# lost at the very end leaves a finished system mounted
assert_eq "a finished system mounted there is not progress: no question" "FORMAT mount iso end" \
    "$(LEFT_CPS="preflight disks finalize" _go full "" "" root yes LEFT=/dev/x2)"
assert_eq "--install over it, no ERASE typed: stop" "STOP" "$(LEFT_CPS="disks finalize" _go install "" "" root yes LEFT=/dev/x2)"
assert_contains "…with a reason" "holds a finished system" "$(cat "${T}/err")"
assert_eq "…also when the config names it, and nobody can be asked" "STOP" \
    "$(LEFT_CPS="preflight disks finalize" _go install "" "${R}" root yes LEFT="${R}" NON_INTERACTIVE=1 TYPED=ERASE)"
# At the end of an installation the target is unmounted before the last window, so this
# is how the disk looks after a lost connection
assert_eq "not mounted any more: the same" "STOP" "$(HAS="disks finalize" _go install "" "" root yes)"
assert_eq "…ERASE typed: goes on" "FORMAT mount iso end" "$(HAS="disks finalize" _go install "" "" root yes TYPED=ERASE)"
assert_eq "…unattended: stop, whatever is typed" "STOP" "$(HAS="disks finalize" _go install "" "" root yes TYPED=ERASE NON_INTERACTIVE=1)"
assert_eq "…the wizard has asked already" "FORMAT mount iso end" "$(HAS="disks finalize" _go full "" "" root yes)"
assert_eq "an interrupted one, or a system of somebody else: no question" "FORMAT mount iso end" "$(HAS="disks users" _go install "" "" root yes)"
assert_eq "a closed encrypted partition could hold one: asks too" "STOP" "$(ON_DISK=crypto_LUKS _go install "" "" root yes)"
assert_eq "the disk cannot be looked at: stop" "STOP" "$(ON_DISK=broken _go install "" "" root yes)"
assert_eq "a root that cannot be mounted could be one: asks too" "STOP" "$(UNMOUNTABLE=1 _go install "" "" root yes)"
assert_eq "…FAT32 as well, after a power cut it can be damaged" "STOP" "$(UNMOUNTABLE=1 ON_DISK=vfat _go install "" "" root yes)"
assert_eq "…swap could not: no question" "FORMAT mount iso end" "$(UNMOUNTABLE=1 ON_DISK=swap _go install "" "" root yes)"
assert_eq "LVM that is not active: asks too" "STOP" "$(ON_DISK=LVM2_member UNMOUNTABLE=1 _go install "" "" root yes)"
assert_eq "dual-boot into free space would install a second one: asks too" "STOP" "$(HAS="disks finalize" _go install "" "" root yes PARTITION_SCHEME=dual-boot)"
assert_eq "…any other neighbour is why it is a dual boot" "FORMAT mount iso end" "$(ON_DISK=crypto_LUKS _go install "" "" root yes PARTITION_SCHEME=dual-boot)"
assert_eq "start fresh: partitions" "FORMAT mount iso end" "$(_go install "" "" root no LEFT=/dev/x2)"
# The manual scheme formats nothing, so all phases would go over the system that is there
# _used <scheme> — HAS: the checkpoints that lie on the root partition
_used() { _go install "" "${R}" root yes PARTITION_SCHEME="$1"; }
assert_eq "manual scheme, a finished system on the root partition: stop" "STOP" "$(HAS="disks finalize" _used manual)"
assert_contains "…with a reason" "format the partition" "$(cat "${T}/err")"
assert_eq "…an interrupted one: the same, --resume is for that" "STOP" "$(HAS="disks users" _used manual)"
assert_eq "…it cannot be read: that is not \"empty\", and mounting it would write to it" "STOP" "$(UNMOUNTABLE=1 _used manual)"
assert_contains "…with a reason" "cannot be looked into" "$(cat "${T}/err")"
assert_eq "…nothing is seen, but it was not shut down properly: stop before mounting it writes to it" "STOP" "$(DIRTY=1 HAS="" _used manual)"
assert_contains "…with a reason" "was not shut down properly" "$(cat "${T}/err")"
# A new partition nobody has formatted: README says that before_disks is the place to do it
_hooked() { HOOKS_DIR="${T}/hooks"; mkdir -p "${HOOKS_DIR}"; printf '#!/bin/sh\nexit 0\n' > "${HOOKS_DIR}/before_disks.sh"; chmod +x "${HOOKS_DIR}/before_disks.sh"; }
blkid() { [[ -z "${BLANK:-}" ]] || return 2; }
assert_eq "…nothing on it yet, and a hook to format it: goes on, looked into once it is mounted" "FORMAT mount iso end" "$(_hooked; BLANK=1 UNMOUNTABLE=1 _used manual)"
assert_eq "…BitLocker under an old blkid looks the same: stop before the hook" "STOP" "$(_hooked; _is_bitlocker() { return 0; }; BLANK=1 UNMOUNTABLE=1 _used manual)"
assert_eq "…and a system that is there then: stop" "STOP" "$(_hooked; BLANK=1 UNMOUNTABLE=1 APPEARS="disks finalize" _used manual | sed 's/.* //')"
assert_eq "…no hook: stop" "STOP" "$(HOOKS_DIR="${T}/none"; BLANK=1 UNMOUNTABLE=1 _used manual)"
assert_eq "…a hook, and something on it that cannot be read: stop" "STOP" "$(_hooked; UNMOUNTABLE=1 _used manual)"
assert_eq "…a clean one: goes on" "FORMAT mount iso end" "$(HAS="" _used manual)"
assert_eq "…any other installed system: the same" "STOP" "$(OS=etc/os-release _used manual)"
assert_eq "…somebody's files: the same" "STOP" "$(OS=home/photos/1.jpg _used manual)"
assert_eq "…a system kept in snapshots (openSUSE): the same" "STOP" "$(OS=.snapshots/1/snapshot _used manual)"
assert_contains "…and it says what is there" "(.snapshots/1/snapshot)" "$(cat "${T}/err")"
assert_eq "…a @home that is kept on purpose: goes on" "FORMAT mount iso end" "$(OS=@home/jan/.bashrc BTRFS_SUBVOLUMES=@:/:@home:/home _used manual)"
assert_eq "…what Windows leaves on a disk just formatted: goes on" "FORMAT mount iso end" "$(OS="System Volume Information/WPSettings.dat" _used manual)"
assert_eq "…a /home that is mounted there already: goes on" "FORMAT mount iso end" \
    "$(printf '%s\n' "/dev/zz3 ${T}/used/home ext4 rw 0 0" > "${T}/mounts"; PROC_MOUNTS="${T}/mounts" OS=home/jan/.bashrc _used manual)"
assert_eq "hashes: every copy of the config, and nothing else" "code.sh" \
    "$( CHROOT_INSTALLER_DIR=/tmp/inst; d="${T}/hs"; mkdir -p "${d}/tmp/inst/sub"; for f in "${d}${CONFIG_ON_TARGET}" "${d}${CONFIG_ON_TARGET}.Ab12Cd" "${d}/tmp/inst/laptop.cfg" "${d}/tmp/inst/sub/x.conf"; do echo "ROOT_PASSWORD_HASH='x'" > "${f}"; done
        echo 'echo "${ROOT_PASSWORD_HASH}"' > "${d}/tmp/inst/code.sh"; remove_config_copies "${d}"; find "${d}" -type f | sed 's|.*/||' )"
assert_eq "…closed encrypted partition, seen only once it is open and mounted: stop" "FORMAT mount STOP" "$(APPEARS="disks finalize" _used manual)"
assert_eq "…'No' to resuming does not get around it" "STOP" "$(_go install "" "${R}" root no LEFT="${R}" PARTITION_SCHEME=manual)"
assert_eq "dual-boot onto that partition formats it: asks for ERASE" "STOP" "$(HAS="disks finalize" _used dual-boot)"
# Another disk is chosen now. Nobody asks about the old one and nothing on it is
# touched, so --resume can still find it.
assert_eq "left mounted from another disk: no question" "FORMAT mount iso end" "$(_go full "" "" root no LEFT=/dev/y2)"
assert_eq "…and its checkpoints stay" "disks iso_extract preflight" "$(_left)"

echo "=== What --resume will find on the disk ==="
_saved() {
    ( MOUNTPOINT="${T}/target"; mkdir -p "${MOUNTPOINT}/tmp"; CONFIG_FILE="${T}/my own.conf"
      ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 SWAP_PARTITION=/dev/sda3 SWAP_TYPE="$1" ESP_UUID=old SWAP_UUID=old
      mountpoint() { return 0; }; get_uuid() { echo "uuid-of-$1"; }
      _save_config_to_target ) 2>/dev/null
    grep -E "^(ROOT|ESP|SWAP)_UUID=" "${T}/target${CONFIG_ON_TARGET}" | paste -sd' ' -
}
assert_eq "UUIDs of the root, the ESP and swap, under the name --resume looks for" \
    "ROOT_UUID='uuid-of-/dev/sda2' ESP_UUID='uuid-of-/dev/sda1' SWAP_UUID='uuid-of-/dev/sda3'" "$(_saved partition)"
assert_eq "no swap partition: no UUID left from before" "ROOT_UUID='uuid-of-/dev/sda2' ESP_UUID='uuid-of-/dev/sda1' SWAP_UUID=''" "$(_saved zram)"
assert_eq "nothing left over from writing it" "porteux-installer.conf" "$(command ls "${T}/target/tmp")"
# The only copy there is: a crash while writing must not leave half of it
( config_save "${T}/keep.conf"; sync() { return 0; }; mv() { exit 9; }; HOSTNAME=changed; config_save "${T}/keep.conf" ) >/dev/null 2>&1 || true
assert_eq "interrupted while saving: the previous file is whole" "0 1" \
    "$(grep -c "HOSTNAME='changed'" "${T}/keep.conf" || true) $(grep -c '^# Version' "${T}/keep.conf")"

echo "=== Hooks (porteux#8) ==="
# The user's own scripts. In void and gentoo a dry run left them alone, elsewhere it ran them
mkdir -p "${T}/hooks"
for _h in {before,after}_{install,disks}; do
    printf '#!/bin/sh\necho "%s" >> "%s/trace"\n' "${_h}" "${T}" > "${T}/hooks/${_h}.sh"; chmod +x "${T}/hooks/${_h}.sh"
done
_H="HOOKS_DIR=${T}/hooks"
assert_contains "around the phase" "before_disks FORMAT mount after_disks" "$(_go full "" "" root yes "${_H}")"
# What such a hook prepares a disk for does not happen: the installation is on it
assert_eq "--resume partitions nothing: no before_disks" "after_disks" "$(_go resume users "${R}" root yes "${_H}" | grep -oE '(before|after)_disks' | paste -sd' ')"
assert_eq "a dry run runs none" "0" "$(_go full "" "" root yes "${_H}" DRY_RUN=1 | grep -cE '(before|after)_' || true)"
# In a config file there is no "export", and a hook is a program of its own
printf '#!/bin/sh\necho "at ${MOUNTPOINT:-none} ${TARGET_DISK:-none} ${ROOT_PASSWORD_HASH:-no-hash}" >> "%s/trace"\n' "${T}" > "${T}/hooks/before_disks.sh"
assert_contains "it knows the settings and where the new system is, and no password hash" "at ${MOUNTPOINT} /dev/x no-hash" \
    "$(export -n MOUNTPOINT TARGET_DISK; export ROOT_PASSWORD_HASH='$6$secret'; _go full "" "" root yes "${_H}")"
# --install once more after a finished installation: the disk is still that of a whole system
printf '#!/bin/sh\necho WIPED >> "%s/trace"\n' "${T}" > "${T}/hooks/before_disks.sh"
assert_eq "not before somebody has typed ERASE" "0" "$(HAS="disks finalize" _go install "" "" root yes "${_H}" | grep -c WIPED || true)"
assert_eq "…typed: it runs, once" "1" "$(HAS="disks finalize" _go install "" "" root yes TYPED=ERASE "${_H}" | grep -o WIPED | wc -l)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
