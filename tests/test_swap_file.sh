#!/usr/bin/env bash
# tests/test_swap_file.sh — swap chosen in the wizard has to end with swap that is on (porteux#8)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0
: > "${LOG_FILE}"
for _m in constants logging utils resume disk system; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
# _configure [VAR=value...] — the system_config phase on an empty target; prints what made the file
_configure() {
    rm -rf "${T:?}/mnt"; mkdir -p "${T}/mnt"; : > "${T}/calls"
    ( export MOUNTPOINT="${T}/mnt"; ROOT_PARTITION=/dev/x2 SWAP_TYPE=file SWAP_SIZE_MIB=3 PERSISTENCE_MODE=changes FS=ext4; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
      for f in hostname timezone locale keymap term_fallback polkit_wheel_admin sudoers_wheel; do eval "system_set_${f}() { :; }"; done
      get_uuid() { case "$1" in /dev/x2) echo root-uuid ;; /dev/x1) echo ESP-UUID ;; /dev/x3) echo swap-uuid ;; esac; }; ESP_PARTITION=/dev/x1; findmnt() { echo "${FS}"; }; try() { shift; "$@"; }
      mkswap() { echo "mkswap $(stat -c '%s %a' "$1")" >> "${T}/calls"; [[ -n "${BROKEN:-}" ]] || printf 'SWAPSPACE2' | dd of="$1" bs=1 seek=4086 conv=notrunc 2>/dev/null; }
      btrfs() { echo "btrfs $*" >> "${T}/calls"; head -c 4086 /dev/zero > "${*: -1}"; printf 'SWAPSPACE2' >> "${*: -1}"; }
      df() { printf '%s\n' "Filesystem 1M-blocks Used Available Use% Mounted" "/dev/x2 9999 1 ${FREE:-9000} 1% /"; }
      if [[ -n "${NOHD:-}" ]]; then mkdir -p "${T}/mnt/boot/porteux"; echo 'APPEND nohd from=UUID:root-uuid' > "${T}/mnt/boot/porteux/porteux.cfg"; fi
      system_configure; if [[ -n "${AGAIN:-}" ]]; then system_configure; fi ) >/dev/null 2>&1
    sed "s|${T}/mnt|T|" "${T}/calls" | paste -sd'|'
}

echo "=== The file ==="
assert_eq "of the size that was asked for, only for root" "mkswap $(( 3 * 1024 * 1024 )) 600" "$(_configure)"
C=$(dirname "$(dirname "$(dirname "$(dirname "$(find "${T}/mnt" -name porteux-swapfile)")")")")
assert_eq "turned on from rc.local" "1 yes" "$(grep -c '^\[ -x /usr/local/sbin/porteux-swapfile \]' "${C}/etc/rc.d/rc.local") $([[ -x "${C}/etc/rc.d/rc.local" ]] && echo yes)"
assert_eq "…once, also when the phase runs a second time" "1" "$(AGAIN=1 _configure >/dev/null; grep -c '^\[ -x.*porteux-swapfile' "${C}/etc/rc.d/rc.local")"
assert_eq "btrfs has a way of its own" "btrfs filesystem mkswapfile --size 3m T/swapfile" "$(_configure FS=btrfs)"
assert_eq "not chosen: nothing" " no" "$(_configure SWAP_TYPE=none) $([[ -e "${T}/mnt/swapfile" ]] && echo yes || echo no)"
assert_eq "without persistence nothing would turn it on, so there is none" " no" "$(_configure PERSISTENCE_MODE=none) $([[ -e "${T}/mnt/swapfile" ]] && echo yes || echo no)"

assert_eq "no room for it: no file, and that is said at the end" " no 1" "$(: > "${SKIPPED_LOG}"; _configure FREE=514) $([[ -e "${T}/mnt/swapfile" ]] && echo yes || echo no) $(grep -c 'do not fit, only 514 MiB' "${SKIPPED_LOG}")"
assert_eq "…just enough" "mkswap $(( 3 * 1024 * 1024 )) 600" "$(_configure FREE=515)"
assert_eq "it could not be formatted, and the user went on: not turned on at every start" "no 1" "$(: > "${SKIPPED_LOG}"; _configure BROKEN=1 >/dev/null; [[ -e "${T}/mnt/swapfile" ]] && echo yes || echo no) $(grep -c 'could not be made' "${SKIPPED_LOG}")"
echo "=== What is accepted ==="
_valid() { ( source "${LIB_DIR}/config.sh"; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done; out=$(validate_config 2>/dev/null || true); grep -o 'SWAP_SIZE_MIB=.*must be a number\|requires SWAP_SIZE_MIB\|does not work on FILESYSTEM=fat32' <<< "${out}" || echo fine ); }
assert_eq "a number of MiB" fine "$(_valid SWAP_TYPE=file SWAP_SIZE_MIB=4096)"
assert_eq "4G would be 4 Gi blocks of 1 MiB" "SWAP_SIZE_MIB='4G' — must be a number" "$(_valid SWAP_TYPE=file SWAP_SIZE_MIB=4G)"
assert_eq "none at all" "requires SWAP_SIZE_MIB" "$(_valid SWAP_TYPE=file SWAP_SIZE_MIB=)"
assert_eq "zero, written longer" "requires SWAP_SIZE_MIB" "$(_valid SWAP_TYPE=file SWAP_SIZE_MIB=000)"
assert_eq "Linux does not swap to a file on FAT" "does not work on FILESYSTEM=fat32" "$(_valid SWAP_TYPE=file SWAP_SIZE_MIB=512 FILESYSTEM=fat32)"
# _screen <answers...> — "file" chosen, then the sizes typed in
_screen() { ( source "${SCRIPT_DIR}/tui/swap_config.sh"; printf '%s\n' "$@" > "${T}/answers"; : > "${T}/said"; dialog_radiolist() { echo "$*" > "${T}/offered"; echo file; }; dialog_msgbox() { echo "$1" >> "${T}/said"; }
              dialog_inputbox() { head -1 "${T}/answers"; sed -i 1d "${T}/answers"; }; screen_swap_config >/dev/null 2>&1; echo "${SWAP_SIZE_MIB} $(grep -c . "${T}/said")" ); }
assert_eq "the screen asks until it is a number" "2048 2" "$(_screen 2G 0 2048)"
FILESYSTEM=fat32 _screen 1 >/dev/null
assert_eq "…and does not offer a file on FAT" "0" "$(grep -c 'Swap file' "${T}/offered" || true)"
# _offers [VAR=value...] — what the screen offers, with a * at what it starts from
_offers() {
    ( unset RESUME_FOUND_PARTITION SWAP_TYPE; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done; same_device() { [[ "$1" == "$2" ]]; }; whole_disk_of() { echo "${1%[0-9]}"; }
      source "${SCRIPT_DIR}/tui/swap_config.sh"; : > "${T}/offered"
      dialog_radiolist() { shift; while [[ $# -gt 0 ]]; do if [[ "$3" == on ]]; then echo "*$1"; else echo "$1"; fi; shift 3; done > "${T}/offered"; return 1; }
      screen_swap_config >/dev/null 2>&1 || true; paste -sd' ' "${T}/offered" )
}
assert_eq "a swap partition: with the whole disk and by hand" "*none partition file, none *partition file" "$(_offers PARTITION_SCHEME=auto), $(_offers PARTITION_SCHEME=manual SWAP_TYPE=partition)"
# The dual-boot scheme adds the root and nothing else
assert_eq "…not next to another system, where none is made" "*none file" "$(_offers PARTITION_SCHEME=dual-boot)"
assert_eq "…one chosen before the scheme: none, never a list without a choice" "*none file" "$(_offers PARTITION_SCHEME=dual-boot SWAP_TYPE=partition)"
assert_eq "…on FAT32 only 'none' is left" "*none" "$(_offers PARTITION_SCHEME=dual-boot SWAP_TYPE=partition FILESYSTEM=fat32)"
assert_eq "--resume: the disk can have one already" "none *partition file" "$(_offers PARTITION_SCHEME=dual-boot SWAP_TYPE=partition RESUME_FOUND_PARTITION=/dev/sda2 ROOT_PARTITION=/dev/sda2 TARGET_DISK=/dev/sda)"
assert_eq "…another disk chosen there is a new installation" "*none file" "$(_offers PARTITION_SCHEME=dual-boot RESUME_FOUND_PARTITION=/dev/sda2 ROOT_PARTITION= TARGET_DISK=/dev/sdb)"
# A preset goes past the screen, and the summary would promise what nobody makes
_preset() { ( unset RESUME_FOUND_PARTITION; same_device() { [[ "$1" == "$2" ]]; }; whole_disk_of() { echo "${1%[0-9]}"; }; source "${LIB_DIR}/config.sh"; for v in SWAP_TYPE=partition SWAP_SIZE_MIB=4096 "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
              out=$(validate_config 2>/dev/null || true); grep -o 'SWAP_TYPE=partition does not work with PARTITION_SCHEME=dual-boot' <<< "${out}" || echo fine ); }
assert_eq "a preset with a swap partition: stopped before the summary" "SWAP_TYPE=partition does not work with PARTITION_SCHEME=dual-boot" "$(_preset PARTITION_SCHEME=dual-boot)"
assert_eq "…only there" "fine fine fine" "$(_preset PARTITION_SCHEME=auto) $(_preset PARTITION_SCHEME=manual) $(_preset PARTITION_SCHEME=dual-boot SWAP_TYPE=file)"
assert_eq "…and not when an installation is continued" "fine" "$(_preset PARTITION_SCHEME=dual-boot RESUME_FOUND_PARTITION=/dev/sda2 ROOT_PARTITION=/dev/sda2 TARGET_DISK=/dev/sda)"
echo "=== --resume ==="
_after() { ( mkdir -p "${T}/mnt"; export MOUNTPOINT="${T}/mnt"; SWAP_TYPE="$1"; rm -f "${T}/mnt/swapfile"; [[ -z "${2:-}" ]] || : > "${T}/mnt/swapfile"; if checkpoint_validate system_config; then echo done; else echo again; fi ); }
assert_eq "chosen only in this run: the phase that makes it runs again" "again done done" "$(_after file) $(_after file there) $(_after none)"
assert_eq "its size is read from the disk" "file 3" "$(mkdir -p "${T}/i"; head -c 3145728 /dev/zero > "${T}/i/swapfile"; unset SWAP_TYPE SWAP_SIZE_MIB; _infer_swap_type "${T}/i"; echo "${SWAP_TYPE} ${SWAP_SIZE_MIB:-}")"
assert_eq "…not of one that was only begun" "file " "$(: > "${T}/i/swapfile"; unset SWAP_TYPE SWAP_SIZE_MIB; _infer_swap_type "${T}/i"; echo "${SWAP_TYPE} ${SWAP_SIZE_MIB:-}")"

echo "=== At the start of the computer ==="
_configure >/dev/null; mkdir -p "${T}/mnt/bin" "${T}/disk"; : > "${T}/disk/swapfile"
printf '#!/bin/sh\n[ "$*" = "-U root-uuid" ] && echo /dev/sdq7\n' > "${T}/mnt/bin/blkid"; printf '#!/bin/sh\necho "swapon $*"\n' > "${T}/mnt/bin/swapon"; chmod +x "${T}"/mnt/bin/*
printf '%s\n' "/dev/sda1 /mnt/sda1 ext4 rw 0 0" "/dev/sdq7 ${T}/disk ext4 rw 0 0" > "${T}/mounts"
sed "s|/sbin/|${T}/mnt/bin/|g; s|/proc/mounts|${T}/mounts|" "${C}/usr/local/sbin/porteux-swapfile" > "${T}/script"
assert_eq "found by the UUID of its partition, whatever the disk is called today" "swapon ${T}/disk/swapfile" "$(sh "${T}/script")"

# Started with "nohd" nothing is under /mnt, and porteux-update-modules looks there
printf '#!/bin/sh\ncase "$*" in "-U root-uuid") echo /dev/sdq7 ;; "-U ESP-UUID") echo /dev/sdq1 ;; *) exit 2 ;; esac\n' > "${T}/mnt/bin/blkid"; printf '#!/bin/sh\necho "mount $*"\n' > "${T}/mnt/bin/mount"; chmod +x "${T}"/mnt/bin/*
_own() { printf '%s\n' "$@" > "${T}/mounts"; sed "s|/sbin/|${T}/mnt/bin/|g; s|/proc/mounts|${T}/mounts|; s|dir=/mnt/|dir=${T}/own/|" "${C}/usr/local/sbin/porteux-own-disks" > "${T}/script"; grep '=/mnt/' "${T}/script" && return 1; sh "${T}/script" | sed "s|${T}/own|/mnt|" | paste -sd'|'; }
assert_eq "its own partitions go where they always are" "mount /dev/sdq7 /mnt/sdq7|mount /dev/sdq1 /mnt/sdq1" "$(_own "/dev/sdq7 /mnt/live/mnt/sdq7 ext4 rw 0 0")"
assert_eq "…when they are not there already" "" "$(_own "/dev/sdq7 ${T}/own/sdq7 ext4 rw 0 0" "/dev/sdq1 ${T}/own/sdq1 vfat rw 0 0")"
rm -rf "${T:?}/own/sdq7"; ln -s "${T}/disk" "${T}/own/sdq7"
assert_eq "…nor where PorteuX has put a link by itself" "mount /dev/sdq1 /mnt/sdq1" "$(_own "/dev/sdq7 /mnt/live/mnt/sdq7 ext4 rw 0 0")"
assert_eq "…before the swap file, which looks for its own" "porteux-own-disks porteux-swapfile" "$(grep -o 'porteux-own-disks$\|porteux-swapfile$' "${C}/etc/rc.d/rc.local" | paste -sd' ' -)"

# PorteuX turns on the swap of every disk it looks at, and with "nohd" it looks at none
echo "=== The swap partition ==="
S="${C}/usr/local/sbin/porteux-swap-partition"
printf '#!/bin/sh\ncase "$*" in "-U swap-uuid") echo /dev/sdq3 ;; "-p -o value -s TYPE /dev/sdq3") echo "${KIND:-swap}" ;; *) exit 2 ;; esac\n' > "${T}/blkid"; chmod +x "${T}/blkid"
# _partition [VAR=value...] — the configuration phase with a swap partition chosen
_partition() { _configure SWAP_TYPE=partition SWAP_PARTITION=/dev/x3 "$@" >/dev/null; }
# _start <kernel command line> — what the script does at the start of the computer
_start() {
    [[ -x "${S}" ]] || { echo "no script"; return 0; }
    mkdir -p "${T}/sbin"; cp "${T}/blkid" "${T}/sbin/"; printf '#!/bin/sh\necho "swapon $*"\n' > "${T}/sbin/swapon"; chmod +x "${T}/sbin/swapon"
    echo "$1" > "${T}/cmdline"; sed "s|/sbin/|${T}/sbin/|g; s|/proc/cmdline|${T}/cmdline|" "${S}" > "${T}/script"
    sh "${T}/script"
}
_partition
assert_eq "next to another system: turned on, by its UUID" "swapon -p 1 /dev/sdq3" "$(_start "quiet nohd from=UUID:root-uuid changes=/porteux")"
assert_eq "…from rc.local, once" "1" "$(AGAIN=1 _partition; grep -c '^\[ -x /usr/local/sbin/porteux-swap-partition \]' "${C}/etc/rc.d/rc.local" || true)"
assert_eq "alone on the computer: PorteuX does it by itself" "" "$(_start "quiet changes=/porteux")"
assert_eq "'noswap' in the boot line: off" "" "$(_start "nohd noswap from=UUID:root-uuid")"
# swapon would write a new signature over it, and the other system would lose its session
assert_eq "another system is hibernated in it: left alone" "" "$(KIND=swsuspend _start "nohd from=UUID:root-uuid")"
# _said [VAR=value...] — what the end of the installation says about it, and is there a script?
_said() { : > "${SKIPPED_LOG}"; _partition "$@"; echo "$(cut -f2 "${SKIPPED_LOG}") $([[ -e "${S}" ]] && echo script || echo none)"; }
assert_eq "it can be turned on: nothing to say" " script" "$(_said NOHD=1)"
assert_eq "without persistence, next to another system: nothing can turn it on, and that is said" \
    "Swap partition: next to another system only a system that keeps its changes can turn it on none" "$(_said PERSISTENCE_MODE=none NOHD=1)"
assert_eq "…alone on the computer PorteuX does it" " none" "$(_said PERSISTENCE_MODE=none)"
assert_eq "chosen, but there is none: said as well" "Swap partition: none was made none" "$(_said SWAP_PARTITION=)"
assert_eq "not chosen: nothing" " none" "$(_said SWAP_TYPE=none)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
