#!/usr/bin/env bash
# tests/test_swap_file.sh — "swap file" in the wizard has to end with a swap file (porteux#8)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0
: > "${LOG_FILE}"
for _m in constants logging utils system; do source "${LIB_DIR}/${_m}.sh"; done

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
      get_uuid() { echo root-uuid; }; findmnt() { echo "${FS}"; }; try() { shift; "$@"; }
      mkswap() { echo "mkswap $(stat -c '%s %a' "$1")" >> "${T}/calls"; }; btrfs() { echo "btrfs $*" >> "${T}/calls"; : > "${*: -1}"; }
      system_configure; if [[ -n "${AGAIN:-}" ]]; then system_configure; fi ) >/dev/null 2>&1
    sed "s|${T}/mnt|T|" "${T}/calls" | paste -sd'|'
}

echo "=== The file ==="
assert_eq "of the size that was asked for, only for root" "mkswap $(( 3 * 1024 * 1024 )) 600" "$(_configure)"
C=$(dirname "$(dirname "$(dirname "$(dirname "$(find "${T}/mnt" -name porteux-swapfile)")")")")
assert_eq "turned on from rc.local" "1 yes" "$(grep -c '^\[ -x /usr/local/sbin/porteux-swapfile \]' "${C}/etc/rc.d/rc.local") $([[ -x "${C}/etc/rc.d/rc.local" ]] && echo yes)"
assert_eq "…once, also when the phase runs a second time" "1" "$(AGAIN=1 _configure >/dev/null; grep -c '^\[ -x' "${C}/etc/rc.d/rc.local")"
assert_eq "btrfs has a way of its own" "btrfs filesystem mkswapfile --size 3m T/swapfile" "$(_configure FS=btrfs)"
assert_eq "not chosen: nothing" " no" "$(_configure SWAP_TYPE=none) $([[ -e "${T}/mnt/swapfile" ]] && echo yes || echo no)"
assert_eq "without persistence nothing would turn it on, so there is none" " no" "$(_configure PERSISTENCE_MODE=none) $([[ -e "${T}/mnt/swapfile" ]] && echo yes || echo no)"

echo "=== At the start of the computer ==="
_configure >/dev/null; mkdir -p "${T}/mnt/bin" "${T}/disk"; : > "${T}/disk/swapfile"
printf '#!/bin/sh\n[ "$*" = "-U root-uuid" ] && echo /dev/sdq7\n' > "${T}/mnt/bin/blkid"; printf '#!/bin/sh\necho "swapon $*"\n' > "${T}/mnt/bin/swapon"; chmod +x "${T}"/mnt/bin/*
printf '%s\n' "/dev/sda1 /mnt/sda1 ext4 rw 0 0" "/dev/sdq7 ${T}/disk ext4 rw 0 0" > "${T}/mounts"
sed "s|/sbin/|${T}/mnt/bin/|g; s|/proc/mounts|${T}/mounts|" "${C}/usr/local/sbin/porteux-swapfile" > "${T}/script"
assert_eq "found by the UUID of its partition, whatever the disk is called today" "swapon ${T}/disk/swapfile" "$(sh "${T}/script")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
