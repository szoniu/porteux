#!/usr/bin/env bash
# tests/test_resume_flow.sh — --resume from the command line to the wizard, and what
# has to survive on the target disk for it to work (porteux#7)
#
# No disk is touched: device names do not exist here, umount and mount are stubs.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _PORTEUX_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=1 TMPDIR="${T}"
: > "${LOG_FILE}"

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

# _installer <commands> — install.sh with its functions, but without main: the last
# line of the script is replaced, so everything above it is the real thing.
_installer() {
    { sed '$d' "${SCRIPT_DIR}/install.sh"; echo "$1"; } > "${T}/install-under-test.sh"
    # SCRIPT_DIR is computed from the location of the script
    sed -i "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|" "${T}/install-under-test.sh"
    shift
    bash "${T}/install-under-test.sh" "$@" 2>&1 < /dev/null
}
assert_eq "the last line of install.sh is the call this test replaces" 'main "$@"' "$(tail -1 "${SCRIPT_DIR}/install.sh")"

echo "=== --resume does not overwrite the user's file ==="
echo "mine" > "${T}/mine.conf"
rc=0; out=$(bash "${SCRIPT_DIR}/install.sh" --resume --config "${T}/mine.conf" 2>&1 < /dev/null) || rc=$?
assert_eq "--resume with --config is refused" "1 mine" "${rc} $(cat "${T}/mine.conf")"
assert_contains "…with a reason" "cannot be combined with --config" "${out}"

echo "=== --install does not take a config somebody else has left in /tmp ==="
# Not run as code any more, it could still name the disk to erase and the password of root
foreign="${T}/foreign.conf"; printf '%s\n' "KEYMAP='pl'" > "${foreign}"
# Only root can give a file away, so ls says it for this one
mkdir -p "${T}/owner"
printf '#!/bin/sh\nPATH="${PATH#*:}" ls "$@" | awk '\''/foreign.conf/ { $3 = 4321 } { print }'\''\n' > "${T}/owner/ls"; chmod +x "${T}/owner/ls"
_install_with() {
    { PATH="${T}/owner:${PATH}" CONFIG_FILE="$1" _installer 'config_load() { echo "LOADED $1"; exit 0; }; main "$@"' --install --dry-run "${@:2}" || true; } |
        grep -oE 'LOADED .*|was not written by root or by you|Configuration file not found' | paste -sd' ' -
}
assert_eq "a file of another user is refused" "was not written by root or by you" "$(_install_with "${foreign}")"
ln -s "${T}/mine.conf" "${T}/link.conf"
assert_eq "a link is refused" "was not written by root or by you" "$(_install_with "${T}/link.conf")"
chmod 666 "${T}/mine.conf"
assert_eq "one's own that others can write to is refused" "was not written by root or by you" "$(_install_with "${T}/mine.conf")"
chmod 600 "${T}/mine.conf"
# Let through, somebody could put it there before it is read
assert_eq "none at all: stopped before anything is loaded" "Configuration file not found" "$(_install_with "${T}/absent.conf")"
assert_eq "one's own is taken" "LOADED ${T}/mine.conf" "$(_install_with "${T}/mine.conf")"
assert_eq "any file given by --config is taken" "LOADED ${foreign}" "$(_install_with "${T}/mine.conf" --config "${foreign}")"

echo "=== --install with a file that has no passwords ==="
# A preset has none unless asked for. The disk would be erased and nobody could log in.
printf '%s\n' "KEYMAP='pl'" "USERNAME='jan'" > "${T}/preset.conf"
# _account <file> <what the screen for the account does> [options] — how far it gets, and the file after it
_account() {
    { _installer 'take_lock() { :; }; init_dialog() { :; }; run_post_install() { :; }; dialog_msgbox() { :; }; is_root() { :; }; has_terminal() { [[ -z "${ALONE:-}" ]]; }
        screen_user_config() { echo ASKED; '"$2"'; }
        screen_progress() { echo "STARTS ${USERNAME:-nobody} ${ROOT_PASSWORD_HASH:-none} ${USER_PASSWORD_HASH:-none}"; }; main "$@"' --install --config "$1" "${@:3}" || true; } |
        grep -oE 'ASKED|STARTS .*|no account in it|Nothing was changed' | paste -sd' ' -
}
ANSWERS="USERNAME=ewa ROOT_PASSWORD_HASH='\$6\$r' USER_PASSWORD_HASH='\$6\$u'"
_ask() { NON_INTERACTIVE=0 _account "$@"; }
assert_eq "asked before the disk is touched, and it goes on with the answers" 'ASKED STARTS ewa $6$r $6$u' "$(_ask "${T}/preset.conf" "${ANSWERS}")"
assert_eq "…which are not written into the preset" "0" "$(grep -c PASSWORD "${T}/preset.conf" || true)"
assert_eq "…given up: nothing happens" "ASKED Nothing was changed" "$(_ask "${T}/preset.conf" "return 1")"
assert_eq "…Enter in the empty fields is no answer: asked again" 'ASKED ASKED STARTS ewa $6$r $6$u' \
    "$(_ask "${T}/preset.conf" 'if [[ -e "'"${T}"'/again" ]]; then '"${ANSWERS}"'; else touch "'"${T}"'/again"; USERNAME=ewa; fi')"
assert_eq "…but not for ever: a password that cannot be made is no reason to ask again and again" "ASKED ASKED ASKED Nothing was changed" "$(_ask "${T}/preset.conf" :)"
assert_eq "no terminal, so every question would answer itself: stops" "no account in it Nothing was changed" "$(ALONE=1 _ask "${T}/preset.conf" :)"
# What lies in /tmp is not about this disk, and is deleted a moment later
mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/users"
assert_eq "a checkpoint left by another run does not answer for it" "no account in it Nothing was changed" "$(_account "${T}/preset.conf" : --non-interactive)"
rm -f "${CHECKPOINT_DIR}/users"
assert_eq "nobody to ask: stops" "no account in it Nothing was changed" "$(_account "${T}/preset.conf" : --non-interactive)"
printf '%s\n' "ROOT_PASSWORD_HASH='\$6\$a'" "USER_PASSWORD_HASH='\$6\$b'" >> "${T}/preset.conf"
printf '%s\n' "KEYMAP='pl'" "PERSISTENCE_MODE='none'" > "${T}/kiosk.conf"
assert_eq "without saved changes there is no account of anybody: no question" "STARTS nobody none none" "$(_account "${T}/kiosk.conf" : --non-interactive)"
assert_eq "all there: no question" 'STARTS jan $6$a $6$b' "$(_ask "${T}/preset.conf" :)"

echo "=== The ISO is known before the disk is touched ==="
# Only the wizard asked for its address. --install with a config that names none
# partitioned the disk and stopped at the download.
# _preflight <ISO_URL> <checkpoints> <is the release list there>
_preflight() {
    rm -rf "${CHECKPOINT_DIR}"; mkdir -p "${CHECKPOINT_DIR}"; for c in $2; do touch "${CHECKPOINT_DIR}/${c}"; done
    _installer "is_root() { :; }; ensure_dns() { :; }; has_network() { :; }; is_efi() { :; }; check_dependencies() { :; }; pgrep() { :; }
        porteux_resolve_asset_url() { [[ $3 == yes ]] && echo https://example.org/porteux-9-current-lxqt-1-x86_64.iso; }
        DESKTOP_VARIANT=lxqt ISO_URL='$1'; preflight_checks; echo \"ISO=\${ISO_URL}\"" | grep -o 'ISO=.*\|Could not resolve' || true
}
assert_eq "not in the config: looked up" "ISO=https://example.org/porteux-9-current-lxqt-1-x86_64.iso" "$(_preflight "" "" yes)"
assert_eq "it cannot be found: stop here" "Could not resolve" "$(_preflight "" "" no)"
assert_eq "in the config: that one" "ISO=https://example.org/mine.iso" "$(_preflight https://example.org/mine.iso "" no)"
assert_eq "already on the disk: not needed" "ISO=" "$(_preflight "" "disks iso_extract" no)"
rm -rf "${CHECKPOINT_DIR}"
# _before <UEFI: true|false> <network: true|false> <ISO_URL> <checkpoints>   (more on BIOS: test_bios.sh)
_before() {
    rm -rf "${CHECKPOINT_DIR}"; mkdir -p "${CHECKPOINT_DIR}"; for c in $4; do touch "${CHECKPOINT_DIR}/${c}"; done
    _installer "is_root() { :; }; ensure_dns() { :; }; has_network() { $2; }; is_efi() { $1; }; check_dependencies() { :; }; pgrep() { :; }
        DESKTOP_VARIANT=lxqt ISO_URL='$3'; preflight_checks; echo WENT-ON" | grep -o 'WENT-ON\|Network connectivity required' || true
    rm -rf "${CHECKPOINT_DIR}"
}
assert_eq "BIOS: goes on" "WENT-ON" "$(_before false true https://example.org/porteux-3.0-current-lxqt-x86_64.iso "")"
assert_eq "UEFI: goes on" "WENT-ON" "$(_before true true https://example.org/porteux-3.0-current-lxqt-x86_64.iso "")"
assert_eq "no network, nothing downloaded yet: stop" "Network connectivity required" "$(_before true false https://example.org/porteux-3.0-x.iso "disks")"
assert_eq "…everything is on the disk already: goes on" "WENT-ON" "$(_before true false https://example.org/porteux-3.0-x.iso "disks iso_extract optional_modules")"

echo "=== The clock ==="
# _clock <what the program does> [the only program there is] — in --non-interactive, where try ends the installation
_clock() {
    local tool="${2:-ntpdate}"
    mkdir -p "${T}/clock-bin"; : > "${T}/clock"
    printf '#!/bin/sh\necho "%s:$(printf " [%%s]" "$@")" >> "%s"\n%s\n' "${tool}" "${T}/clock" "$1" > "${T}/clock-bin/${tool}"; chmod +x "${T}/clock-bin/${tool}"
    _installer "is_root() { :; }; ensure_dns() { :; }; has_network() { :; }; is_efi() { :; }; check_dependencies() { :; }; pgrep() { return 1; }
        command() { [[ \"\$1\" == -v && \" ntpdate sntp chronyd ntpd \" == *\" \$2 \"* ]] || { builtin command \"\$@\"; return; }; [[ \"\$2\" == '${tool}' ]]; }
        PATH='${T}/clock-bin':\"\${PATH}\"; CLOCK_TIMEOUT=1; NON_INTERACTIVE=1 DESKTOP_VARIANT=lxqt ISO_URL=https://e.pl/porteux-3.0-x.iso; preflight_checks; echo WENT-ON" > "${T}/clock-said" 2>&1 || true
    echo "$(cat "${T}/clock") $(grep -o 'WENT-ON\|could not be set' "${T}/clock-said" | paste -sd' ' - || true)"
}
assert_eq "set, not from port 123, which many networks block" "ntpdate: [-u] [pool.ntp.org] WENT-ON" "$(_clock true)"
assert_eq "it cannot be set: said, but no reason to stop" "ntpdate: [-u] [pool.ntp.org] could not be set WENT-ON" "$(_clock false)"
assert_eq "chrony waits for its server for ever: not here" "chronyd: [-q] [pool pool.ntp.org iburst] could not be set WENT-ON" "$(_clock "exec sleep 5" chronyd)"

echo "=== What main does with the result of the scan ==="
# _main <code of the scan> <found partition> [more stubs] — the real main in resume
# mode. The disk was /dev/sda when the config was written and it is /dev/sdb now.
_main() {
    _installer "is_root() { ${ROOT:-true}; }; init_dialog() { :; }
        try_resume_from_disk() {
            RESUME_PROBLEM='Several found.' RESUME_FOUND_PARTITION=$2 RESUME_FOUND_FSTYPE=ext4
            mkdir -p \"\${CHECKPOINT_DIR}\"; touch \"\${CHECKPOINT_DIR}/disks\"; echo \"DATA IN \${CHECKPOINT_DIR}\"
            printf '%s\\n' TARGET_DISK=/dev/sda ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 SWAP_TYPE=zram > \"\${CONFIG_FILE}\"; return $1; }
        infer_config_from_partition() { [[ -z \"\${INFER_FAILS:-}\" ]] || return 1; ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 TARGET_DISK=/dev/sda SWAP_TYPE=zram; }
        lsblk() { [[ \"\$1\" != -nsrpo ]] || echo \"\$(_partition_to_disk \"\${*: -1}\") disk\"; }
        dialog_msgbox() { return 1; }; run_wizard() { echo WIZARD; TARGET_DISK=\${WIZARD_DISK:-/dev/sdc}; ROOT_PARTITION=\${WIZARD_ROOT:-}; }; release_mountpoint() { :; }
        screen_progress() { echo \"SCHEME \${PARTITION_SCHEME:-} reuse=\${ESP_REUSE:-} windows=\${WINDOWS_DETECTED:-0} swap=\${SWAP_TYPE:-}\"; echo \"PROGRESS \${MODE} root=\${ROOT_PARTITION:-} esp=\${ESP_PARTITION:-} disk=\${TARGET_DISK} \$(command ls \"\${CHECKPOINT_DIR}\" 2>/dev/null) config=\$(grep -c ESP_PARTITION=./dev/sdb1 \"\${CONFIG_FILE}\")\"; }
        run_post_install() { :; }; ${3:-} main" --resume || echo "CODE $?"
}
_progress() { grep -o 'PROGRESS.*' <<< "$1" || true; }
# dialog_msgbox answers Esc all along: on a window that only informs it is no error
out=$(_main 0 /dev/sdb2)
assert_eq "config found: goes on with the names of today" "PROGRESS resume root=/dev/sdb2 esp=/dev/sdb1 disk=/dev/sdb disks config=1" "$(_progress "${out}")"
out=$(_main 0 /dev/sdb7)
assert_contains "config of another partition: stop" "CODE 1" "${out}"
assert_eq "…without going on" "" "$(_progress "${out}")"
assert_contains "…with a reason" "does not match the disks" "${out}"
dir=$(sed -n 's/^DATA IN //p' <<< "${out}")
assert_contains "what was copied off the disk lies in a directory of its own" "${T}/porteux-resume-data." "${dir}"
assert_eq "…which does not outlive the run" "no" "$([[ -e "${dir%/*}" ]] && echo yes || echo no)"
assert_eq "…and the usual places stay empty" "" "$(command ls -d "${CHECKPOINT_DIR}" "${CONFIG_FILE}" 2>/dev/null || true)"
out=$(INFER_FAILS=1 WIZARD_DISK=/dev/sdb WIZARD_ROOT=/dev/sdb2 _main 1 /dev/sdb2)
assert_contains "wizard, that partition kept: still a resume" "PROGRESS resume root=/dev/sdb2" "${out}"
out=$(INFER_FAILS=1 _main 1 /dev/sdb2 "NON_INTERACTIVE=1;")
assert_contains "wizard with nobody to fill it in: stop, with a reason" "nobody to ask. Nothing was changed" "${out}"
assert_eq "…without opening it" "0" "$(grep -c 'WIZARD\|PROGRESS' <<< "${out}" || true)"
out=$(INFER_FAILS=1 _main 1 /dev/sdb2)
assert_eq "wizard, another disk: a new installation without the old checkpoints" "PROGRESS full root= esp= disk=/dev/sdc" \
    "$(_progress "${out}" | sed 's/esp=[^ ]*/esp=/; s/  *config=.*//')"
# The one that could not be looked into can be the right one, so it is said where the
# user is about to say yes
_shows='RESUME_UNREADABLE=/dev/sda7; dialog_msgbox() { echo "BOX $2"; };'
assert_contains "a partition that cannot be mounted is named before going on" "cannot be mounted: /dev/sda7" "$(_main 0 /dev/sdb2 "${_shows}" | grep BOX)"
assert_contains "…also when the wizard has to fill in the rest" "cannot be mounted: /dev/sda7" "$(_main 1 /dev/sdb2 "${_shows}" | grep BOX)"
rm -f "${CONFIG_FILE}"
out=$(_main 2 "")
assert_contains "nothing found: stop" "No interrupted installation was found" "${out}"
assert_eq "…and no wizard: --resume does not lead to partitioning" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"
out=$(ROOT=false _main 0 /dev/sdb2)
assert_contains "not root: said before anything is looked for" "Must run as root" "${out}"
assert_eq "…and nothing is" "0" "$(grep -c 'DATA IN' <<< "${out}" || true)"
out=$(_main 3 "")
assert_contains "no answer: stop with the reason" "Several found. Nothing was changed" "${out}"
assert_eq "…no wizard either" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"

echo "=== A dry run leaves a real installation alone ==="
mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/disks"; echo "real" > "${CONFIG_FILE}"
out=$(_installer 'run_configuration_wizard() { config_save "${CONFIG_FILE}"; }
    screen_progress() { checkpoint_clear; checkpoint_set preflight; echo "MP ${MOUNTPOINT}"; }
    run_post_install() { :; }; main' --dry-run)
assert_eq "checkpoints and config are as they were" "disks real" "$(command ls "${CHECKPOINT_DIR}") $(cat "${CONFIG_FILE}")"
assert_eq "it works in a directory of its own" "0" "$(grep -c "MP ${MOUNTPOINT}\$" <<< "${out}" || true)"
assert_eq "…and removes it" "" "$(find "${T}" -maxdepth 1 -name 'porteux-dry-run.*')"
rm -rf "${CHECKPOINT_DIR}" "${CONFIG_FILE}"

# ---------------------------------------------------------------------------
for _m in constants logging utils resume dialog config hardware disk preset; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/summary.sh"
umount() { echo "umount ${*: -1}" >> "${T}/umounts"; }
swapoff() { :; }
unset SWAP_TYPE SWAP_PARTITION

echo "=== Mounting twice does not fail ==="
# --resume mounts to look at the checkpoints and again in the disks phase. The second
# mount of the same partition is an error, and it used to open the recovery menu.
_twice() {
    ( : > "${T}/umounts"; ROOT_PARTITION=/dev/zz2 ESP_PARTITION=/dev/zz1
      mountpoint() { grep -q " ${*: -1}\$" "${T}/umounts"; }; findmnt() { echo /dev/zz2; }
      try() { shift; echo "$*" >> "${T}/umounts"; }
      mount_filesystems; mount_filesystems ) >/dev/null 2>&1
    sed "s|${MOUNTPOINT}|T|" "${T}/umounts" | paste -sd'|'
}
assert_eq "each filesystem once" "mount /dev/zz2 T|mount /dev/zz1 T/boot/efi" "$(_twice)"

echo "=== unmount_filesystems does unmount ==="
_unmount() {
    ( export PROC_MOUNTS="${T}/mounts"; : > "${T}/umounts"
      printf '%s\n' "/dev/zz2 ${MOUNTPOINT} ext4 rw 0 0" "/dev/zz1 ${MOUNTPOINT}/boot/efi vfat rw 0 0" "/dev/zz9 /other ext4 rw 0 0" > "${PROC_MOUNTS}"
      unmount_filesystems >/dev/null 2>&1; paste -sd'|' "${T}/umounts" )
}
assert_eq "nested first, the root last, nothing else" "umount ${MOUNTPOINT}/boot/efi|umount ${MOUNTPOINT}" "$(_unmount)"
# Under set -e, as in install.sh: the log goes away together with the target
set +e; ( set -e; LOG_FILE="${T}/gone/var/log/x.log"; _unmount >/dev/null; einfo "still here" ) > /dev/null 2>"${T}/err"; rc=$?; set -e
assert_eq "messages after that do not end the run, although their log is gone" "0 1" "${rc} $(grep -c 'still here' "${T}/err" || true)"
_other_root() { ( mountpoint() { return 0; }; findmnt() { echo "/dev/zz7[/@]"; }; ROOT_PARTITION=/dev/zz2 FILESYSTEM=ext4; mount_filesystems ) 2>&1 || echo "CODE $?"; }
assert_contains "a root of another disk left at the mount point is not taken for ours" "CODE 1" "$(_other_root)"
assert_contains "…and it says which" "holds '/dev/zz7'" "$(_other_root)"

echo "=== What is mounted, on a live system without findmnt ==="
_no_findmnt() { ( command() { [[ "$*" == "-v findmnt" ]] && return 1; builtin command "$@"; }; export PROC_MOUNTS="${T}/mounts"
    printf '%s\n' "tmpfs / tmpfs rw 0 0" "/dev/zz2 ${MOUNTPOINT} ext4 rw 0 0" > "${PROC_MOUNTS}"; _mounted_root_device ); }
assert_eq "read from /proc/mounts" "/dev/zz2" "$(_no_findmnt)"

echo "=== Wizard opened by --resume: disk screen (porteux#7) ==="
# _screen <answers...> — one pass; prints the questions, then the result
_screen() {
    (
        ANSWERS="${T}/answers"; printf '%s\n' "$@" > "${ANSWERS}"; : > "${T}/said"
        _next() { head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { echo "menu:$1" >> "${T}/said"; [[ "$1" != *ESP* ]] || printf '%s\n' "${@:2}" > "${T}/esps"; _next; }
        dialog_inputbox() { echo "type:$1" >> "${T}/said"; _next; }
        dialog_msgbox() { echo "box:$1" >> "${T}/said"; }
        dialog_yesno() { echo "ask:$1" >> "${T}/said"; }
        lsblk() { if [[ "$1" == -nsrpo ]]; then echo "$(_partition_to_disk "${*: -1}") disk"; elif [[ "$*" == "-lnpo PATH,FSTYPE "* ]]; then printf '%s swap\n' ${SWAPS:-}
                  elif [[ "$*" == "-lnpo PATH,TYPE,FSTYPE "* ]]; then printf '%s\n' "/dev/dysk disk" "/dev/dysk1 part vfat" "/dev/dysk5 part ext4" ${FOREIGN:+"/dev/dysk4 part ${FOREIGN}"} ${SWAPS:+"${SWAPS} part swap"}; fi; }
        _get_partition_info_for_dialog() { part_items=(/dev/dysk2 "x"); declare -gA DANGEROUS_PARTITIONS=(); }
        AVAILABLE_DISKS=("dysk|60G|test|sata" "stary|60G|test|sata") LINUX_DETECTED=1 WINDOWS_DETECTED=0 LIVE_MEDIUM_DISK=""
        RESUME_FSTAB="${FSTAB:-}"; declare -gA DETECTED_OSES=(); if [[ -n "${OS_ON:-}" ]]; then DETECTED_OSES["${OS_ON}"]=Windows; fi
        read -ra ESP_PARTITIONS <<< "${ESPS:-}"; unset PARTITION_SCHEME ESP_REUSE SHRINK_PARTITION
        ROOT_PARTITION="${RESUME_FOUND_PARTITION:-}" ESP_PARTITION="${READ_ESP:-}" SWAP_PARTITION="${READ_SWAP:-}" ROOT_UUID=old
        disk_get_free_space_mib() { echo 999999; }
        SWAP_TYPE="${READ_TYPE:-}" SWAP_SIZE_MIB=""; [[ -n "${SWAP_TYPE}" ]] || unset SWAP_TYPE
        resume_remember; if [[ -n "${PRESET_TYPE:-}" ]]; then SWAP_TYPE="${PRESET_TYPE}" SWAP_SIZE_MIB=7; fi
        while [[ -s "${ANSWERS}" ]]; do
            before=$(wc -l < "${ANSWERS}"); rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
            [[ $(wc -l < "${ANSWERS}") -lt ${before} ]] || break
        done
        if [[ -n "${SHOW_SWAP:-}" ]]; then echo "${SWAP_TYPE:-unknown}:${SWAP_PARTITION:-}${SWAP_SIZE_MIB:+ ${SWAP_SIZE_MIB}}"; exit 0; fi
        echo "$(paste -sd'|' "${T}/said") => rc=${rc} ${PARTITION_SCHEME:-} esp=${ESP_PARTITION:-} root=${ROOT_PARTITION:-} swap=${SWAP_PARTITION:-} uuid=${ROOT_UUID:-}"
    )
}
export RESUME_FOUND_PARTITION=/dev/dysk5
assert_eq "the disk it was found on: goes on with that partition, asks for no scheme" \
    "menu:Select Target Disk|box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5 swap=/dev/dysk3 uuid=old" \
    "$(READ_ESP=/dev/dysk1 READ_SWAP=/dev/dysk3 _screen /dev/dysk)"
assert_contains "next to Windows on the same disk: dual-boot, or GRUB would not list it" "=> rc=0 dual-boot esp=/dev/dysk1 root=/dev/dysk5" \
    "$(OS_ON=/dev/dysk4 READ_ESP=/dev/dysk1 _screen /dev/dysk)"
assert_contains "the half-installed system itself is not another one" "=> rc=0 auto esp=/dev/dysk1" "$(OS_ON=/dev/dysk5 READ_ESP=/dev/dysk1 _screen /dev/dysk)"
assert_contains "a system on another disk says nothing about how this one was divided" "=> rc=0 auto esp=/dev/dysk1" "$(OS_ON=/dev/stary4 READ_ESP=/dev/dysk1 _screen /dev/dysk)"
_read_swap() { SHOW_SWAP=1 READ_ESP=/dev/dysk1 _screen /dev/dysk; }
assert_eq "swap known from fstab: a preset does not change it" "partition:/dev/dysk3" "$(READ_TYPE=partition READ_SWAP=/dev/dysk3 PRESET_TYPE=file _read_swap)"
assert_eq "swap not known, a swap partition on a disk that was only ours: it was asked for" "partition:/dev/dysk3" "$(SWAPS=/dev/dysk3 _read_swap)"
assert_eq "…next to an encrypted partition it can be of the system in there" "unknown:" "$(FOREIGN=crypto_LUKS SWAPS=/dev/dysk3 _read_swap)"
assert_eq "…next to another system nobody knows whose it is" "unknown:" "$(SWAPS=/dev/dysk3 OS_ON=/dev/dysk4 _read_swap)"
assert_eq "no swap partition: still not known, the screen asks" "unknown:" "$(_read_swap)"
assert_eq "the only ESP of the disk is taken when nothing says which" \
    "menu:Select Target Disk|box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5 swap= uuid=old" \
    "$(ESPS="/dev/dysk1 /dev/inny1" _screen /dev/dysk)"
assert_eq "fstab names one that is not connected: not replaced by another" \
    "menu:Select Target Disk|box:ESP Not Connected => rc=1  esp= root=/dev/dysk5 swap= uuid=old" \
    "$(ESPS=/dev/dysk1 FSTAB='UUID=GONE /boot/efi vfat x 0 2' _screen /dev/dysk)"
assert_eq "an ESP on another disk means dual-boot" \
    "menu:Select Target Disk|menu:Which ESP Does This Installation Use?|box:Resuming => rc=0 dual-boot esp=/dev/inny1 root=/dev/dysk5 swap= uuid=old" \
    "$(ESPS=/dev/inny1 _screen /dev/dysk /dev/inny1)"
assert_eq "another disk: asks, and nothing of the old installation is left" \
    "menu:Select Target Disk|ask:Different Disk|menu:Partition Scheme|ask:WARNING: Data Destruction => rc=0 auto esp= root= swap= uuid=" \
    "$(READ_ESP=/dev/dysk1 READ_SWAP=/dev/dysk3 _screen /dev/stary auto)"
assert_contains "another disk by mistake, then the right one: still resumes" \
    "box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5 swap=/dev/dysk3" \
    "$(READ_ESP=/dev/dysk1 READ_SWAP=/dev/dysk3 _screen /dev/stary auto /dev/dysk)"
# The old disk was promised to stay as it is, so its ESP is never taken silently
out=$(WINDOWS_ESP=/dev/dysk1 ESPS="/dev/dysk1 /dev/stary1" _screen /dev/stary dual-boot /dev/stary1 new)
assert_eq "another disk chosen, Windows ESP on the old one: asks which" "1" "$(grep -c 'menu:Select ESP' <<< "${out}" || true)"
assert_eq "…and says what would happen" "1" "$(grep -c 'INTERRUPTED installation will be replaced' "${T}/esps" || true)"
unset RESUME_FOUND_PARTITION
assert_eq "without --resume nothing changes: Windows ESP is taken without a question" "0" \
    "$(grep -c 'menu:Select ESP\|Different Disk\|Resuming' <<< "$(WINDOWS_ESP=/dev/dysk1 ESPS=/dev/dysk1 _screen /dev/dysk dual-boot new)" || true)"

echo "=== Summary when an installation is being continued ==="
# _summary <found partition> — the questions asked, then the filesystem it ends with
_summary() {
    (
        RESUME_FOUND_PARTITION="$1" RESUME_FOUND_FSTYPE=xfs ROOT_PARTITION=/dev/dysk5 TARGET_DISK=/dev/dysk
        PARTITION_SCHEME=auto FILESYSTEM=ext4; declare -A DETECTED_OSES=()
        validate_config() { :; }; countdown() { :; }
        dialog_msgbox() { echo "$1" >> "${T}/said"; }; dialog_yesno() { echo "ask: $1" >> "${T}/said"; }
        dialog_inputbox() { echo "type: $1" >> "${T}/said"; echo YES; }
        : > "${T}/said"; screen_summary >/dev/null 2>&1; echo "$(paste -sd'|' "${T}/said") ${FILESYSTEM}"
    )
}
assert_eq "no talk of erasing, and the filesystem that is on the disk" "Installation Summary|ask: Confirm xfs" "$(_summary /dev/dysk5)"
assert_eq "a new installation is confirmed as before" "Installation Summary|type: Confirm ext4" "$(_summary "")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
