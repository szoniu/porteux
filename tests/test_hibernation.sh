#!/usr/bin/env bash
# tests/test_hibernation.sh — a hibernated PorteuX comes back, or the desktop does not offer it
#
# PorteuX turns its swap partition on and offers hibernation, but nothing said at the start where
# the session lies: the computer went off and started from zero (measured with 3.0 on 2027-01-01).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
: > "${LOG_FILE}"
for _m in constants logging utils persistence disk bootloader; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# /dev/zz3 is our swap, of /dev/zz9 nobody knows the PARTUUID
blkid() { if [[ "$*" == "-s PARTUUID -o value /dev/zz3" ]]; then echo swap-part-3; else return 2; fi; }
lsblk() {
    case "$*" in
        "-nsrpo NAME,TYPE /dev/zz"?) printf '%s part\n/dev/zz disk\n' "${*: -1}" ;;
        "-dnro TRAN /dev/zz") echo "${TRAN}" ;;
        "-lnpo PATH,TYPE /dev/zz") if [[ "${ON_DISK}" == broken ]]; then return 1; fi; printf '%s\n' "/dev/zz disk" "/dev/zz1 part" "/dev/zz2 part" "/dev/zz3 part" ${ON_DISK:+"${ON_DISK}"} ;;
        *) return 1 ;;
    esac
}

# _start [VAR=value...] — what the two boot menus tell the kernel: in every entry the same, once
_start() {
    ( MOUNTPOINT="$(mktemp -d -p "${T}")" SWAP_TYPE=partition SWAP_PARTITION=/dev/zz3 TRAN=nvme PARTITION_SCHEME=auto ROOT_PARTITION=/dev/zz2 ESP_PARTITION=/dev/zz1 ON_DISK="" PERSISTENCE_MODE=changes BOOT_MODE=normal USERNAME=jan
      for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
      mkdir -p "${MOUNTPOINT}/boot/grub" "${MOUNTPOINT}/boot/porteux"
      printf '%s\n' 'menuentry "Graphics Mode" {' '	linux /boot/porteux/vmlinuz changes=EXIT:/porteux kvm.enable_virt_at_load=0' '}' \
          'menuentry "Always Fresh" {' '	linux /boot/porteux/vmlinuz baseonly norootcopy' '}' > "${MOUNTPOINT}/boot/grub/grub.cfg"
      printf '%s\n' 'TIMEOUT 30' 'LABEL graphical' 'KERNEL /boot/porteux/vmlinuz' 'APPEND changes=EXIT:/porteux kvm.enable_virt_at_load=0' \
          'LABEL fresh' 'KERNEL /boot/porteux/vmlinuz' "APPEND ${OLD_PARAM:-}baseonly norootcopy" > "${MOUNTPOINT}/boot/porteux/porteux.cfg"
      # Twice, as after an interruption
      _apply_boot_config "${MOUNTPOINT}"; _apply_boot_config "${MOUNTPOINT}"
      awk '$1=="linux" || $1=="APPEND" { n=0; for (i=2; i<=NF; i++) if ($i ~ /^(no)?resume/) { printf "%s%s", (n++ ? "+" : ""), $i }; print (n ? "" : "nothing") }' \
          "${MOUNTPOINT}/boot/grub/grub.cfg" "${MOUNTPOINT}/boot/porteux/porteux.cfg" | sort | uniq -c | awk '{ print $1, $2 }' | paste -sd'|' >&3 ) 3>&1 >/dev/null 2>&1
}

echo "=== Where the kernel looks for a saved session ==="
assert_eq "a swap partition of our own: there, in every entry of both menus" "4 resume=PARTUUID=swap-part-3" "$(_start)"
assert_eq "a SATA disk: the same" "4 resume=PARTUUID=swap-part-3" "$(_start TRAN=sata)"

echo "=== Nowhere: elogind reads noresume, and nobody offers hibernation ==="
assert_eq "a swap file: it lies inside a system that is not there yet" "4 noresume" "$(_start SWAP_TYPE=file SWAP_PARTITION=)"
assert_eq "no swap of our own, PorteuX turns on that of other systems" "4 noresume" "$(_start SWAP_TYPE=none SWAP_PARTITION=)"
assert_eq "a partition left from an earlier choice" "4 noresume" "$(_start SWAP_TYPE=file)"
assert_eq "a partition without PARTUUID" "4 noresume" "$(_start SWAP_PARTITION=/dev/zz9)"
# The kernel looks for the session by itself, before the first stage, and does not wait for these
assert_eq "a USB disk shows up too late" "4 noresume" "$(_start TRAN=usb)"
assert_eq "so does an eMMC or a card" "4 noresume" "$(_start TRAN=mmc)"
assert_eq "nobody can say what disk it is" "4 noresume" "$(_start TRAN=)"
assert_eq "installed again with another swap: the old parameter is gone" "4 noresume" "$(_start SWAP_TYPE=none "OLD_PARAM=resume=PARTUUID=old ")"

echo "=== A swap partition that another system can be using as well ==="
# Hibernated, it has its session there. Told to look, the kernel finds it, cannot use it and wipes it out
assert_eq "typed in by hand: nobody knows whose it is" "4 noresume" "$(_start PARTITION_SCHEME=manual)"
assert_eq "something else on the disk, and --resume was told to share it" "4 noresume" "$(_start "ON_DISK=/dev/zz4 part")"
assert_eq "only partitions count, not what lies on ours" "4 resume=PARTUUID=swap-part-3" "$(_start "ON_DISK=/dev/mapper/x crypt")"
assert_eq "nobody can say what is on the disk" "4 noresume" "$(_start ON_DISK=broken)"

echo "=== Next to another system, which PorteuX is told to leave alone ==="
# _next_to_windows — the whole lines of both entries, after two runs
_next_to_windows() {
    ( MOUNTPOINT="$(mktemp -d -p "${T}")" SWAP_TYPE=partition SWAP_PARTITION=/dev/zz3 TRAN=nvme PARTITION_SCHEME=auto ROOT_PARTITION=/dev/zz2 ESP_PARTITION=/dev/zz1 ON_DISK="" PERSISTENCE_MODE=changes BOOT_MODE=normal USERNAME=jan
      _other_systems_here() { return 0; }; get_uuid() { echo ROOT-1; }
      mkdir -p "${MOUNTPOINT}/boot/grub" "${MOUNTPOINT}/boot/porteux"; touch "${MOUNTPOINT}/boot/porteux/initrd.zst"
      printf '%s\n' 'menuentry "Graphics Mode" {' '	linux /boot/porteux/vmlinuz changes=EXIT:/porteux' '}' 'menuentry "Always Fresh" {' '	linux /boot/porteux/vmlinuz baseonly' '}' > "${MOUNTPOINT}/boot/grub/grub.cfg"
      _apply_boot_config "${MOUNTPOINT}"; _apply_boot_config "${MOUNTPOINT}"
      awk '$1=="linux" { $1=$2=""; sub(/^ +/, ""); print }' "${MOUNTPOINT}/boot/grub/grub.cfg" | paste -sd'|' >&3 ) 3>&1 >/dev/null 2>&1
}
assert_eq "both parameters, each once" \
    "nohd from=UUID:ROOT-1 changes=/porteux login=jan resume=PARTUUID=swap-part-3|nohd from=UUID:ROOT-1 baseonly resume=PARTUUID=swap-part-3" "$(_next_to_windows)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
