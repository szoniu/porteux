#!/usr/bin/env bash
# tests/test_bios.sh — PorteuX on a computer started in BIOS mode (porteux#5)
#
# The real sfdisk and dd, but on an image FILE. No block device is touched.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 SCRIPT_DIR LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/log" DRY_RUN=0 MOUNTPOINT="${T}/mnt" NON_INTERACTIVE=1 TMPDIR="${T}" PATH="${PATH}:/usr/sbin:/sbin"
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config disk persistence bootloader; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
try() { shift; "$@"; }
blockdev() { case "$1" in --getsize64) echo "${SIZE:-21474836480}" ;; *) echo "${SECTOR:-512}" ;; esac; }
D="${T}/disk"

echo "=== The partition table ==="
# _table <efi|bios> <swap type> — the plan of the auto scheme, written to an image
_table() {
    ( if [[ "$1" == efi ]]; then is_efi() { :; }; else is_efi() { return 1; }; fi
      TARGET_DISK="${D}" FILESYSTEM=ext4 SWAP_TYPE="$2" SWAP_SIZE_MIB=1024; rm -f "${D}"; truncate -s 20G "${D}"
      disk_plan_auto >/dev/null 2>&1
      sfdisk -q --force --no-reread "${D}" <<< "${DISK_STDIN[0]}"
      sfdisk --dump "${D}" | awk -v d="${D}" '/^label:/ { print $2 } index($1, d) == 1 { gsub(/ |uuid=[^,]*,?/, ""); sub(/.*:/, ""); print }' | paste -sd'|' -
      echo "${ESP_PARTITION#"${D}"} ${SWAP_PARTITION#"${D}"} ${ROOT_PARTITION#"${D}"}" ) | paste -sd' ' -
}
G="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
assert_eq "UEFI: GPT, as before" "gpt|start=2048,size=1048576,type=${G^^},name=\"ESP\"|start=1050624,size=40890368,type=${GPT_TYPE_LINUX},name=\"linux\" 1  2" "$(_table efi none)"
# The boot loader of PorteuX 3.0 lies in the sectors after the first one, where GPT has its table
assert_eq "BIOS: an MS-DOS table with the same partitions, the first one active" \
    "dos|start=2048,size=1048576,type=ef,bootable|start=1050624,size=40892416,type=83 1  2" "$(_table bios none)"
assert_eq "…with swap" "dos|start=2048,size=1048576,type=ef,bootable|start=1050624,size=2097152,type=82|start=3147776,size=38795264,type=83 1 2 3" "$(_table bios partition)"

echo "=== What cannot start in BIOS mode is said before the disk is touched ==="
_problem() { ( TARGET_DISK=/dev/dysk; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done; bios_problem ); }
assert_eq "the whole disk: fine" "" "$(_problem PARTITION_SCHEME=auto)"
assert_eq "next to another system: its boot loader would be replaced" 1 "$(_problem PARTITION_SCHEME=dual-boot | grep -c 'whole disk' || true)"
assert_eq "by hand: the same" 1 "$(_problem PARTITION_SCHEME=manual | grep -c 'whole disk' || true)"
assert_eq "sectors of 4096 bytes: the loader cannot read them" 1 "$(_problem PARTITION_SCHEME=auto SECTOR=4096 | grep -c '512' || true)"
_table efi none > /dev/null
assert_eq "resumed, but partitioned in UEFI mode" 1 "$(_problem PARTITION_SCHEME=auto _KEEP_DISK=1 TARGET_DISK="${D}" | grep -c 'UEFI mode' || true)"
_table bios none > /dev/null
assert_eq "PorteuX 2.x without zstd: its loader could not be unpacked" "1 0" \
    "$(command() { [[ "$*" != "-v zstd" ]]; }; _problem ISO_URL=https://e.pl/porteux-2.9-current-lxqt-x86_64.iso | grep -c zstd || true) $(command() { [[ "$*" != "-v zstd" ]]; }; _problem ISO_URL=https://e.pl/porteux-3.0-current-lxqt-x86_64.iso | grep -c zstd || true)"
assert_eq "resumed in the same mode: fine" "" "$(_problem PARTITION_SCHEME=auto _KEEP_DISK=1 TARGET_DISK="${D}")"
# _preflight <efi|bios> <scheme> <iso>
_preflight() {
    { sed '$d' "${SCRIPT_DIR}/install.sh"; echo 'is_root() { :; }; ensure_dns() { :; }; has_network() { :; }; check_dependencies() { :; }; pgrep() { :; }; blockdev() { echo 512; }'
      if [[ "$1" == efi ]]; then echo 'is_efi() { :; }'; else echo 'is_efi() { return 1; }'; fi
      echo "PARTITION_SCHEME=$2 TARGET_DISK=/dev/dysk ISO_URL=https://e.pl/$3; preflight_checks"; } > "${T}/preflight.sh"
    sed -i "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|" "${T}/preflight.sh"
    CHECKPOINT_DIR="${T}/cp" bash "${T}/preflight.sh" 2>&1 < /dev/null | grep -oE 'Preflight checks passed|Nothing was changed' | paste -sd' ' - || true
}
assert_eq "3.0 on a BIOS computer goes on" "Preflight checks passed" "$(_preflight bios auto porteux-3.0-current-lxqt-2.5.1-x86_64.iso)"
assert_eq "…but not next to another system" "Nothing was changed" "$(_preflight bios dual-boot porteux-3.0-current-lxqt-2.5.1-x86_64.iso)"
assert_eq "UEFI: next to another system as before" "Preflight checks passed" "$(_preflight efi dual-boot porteux-3.0-current-lxqt-2.5.1-x86_64.iso)"

echo "=== The boot phase ==="
head -c 512 /dev/urandom > "${T}/boot.img"; head -c 300563 /dev/urandom > "${T}/core.img"; head -c 440 /dev/urandom > "${T}/mbr.bin"
# _install <3|2> <bios|efi> — on a tree as the ISO leaves it, over whatever table the image has
_install() {
    rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}/EFI/BOOT" "${MOUNTPOINT}/boot/efi"; touch "${MOUNTPOINT}/EFI/BOOT/bootx64.efi"; : > "${T}/calls"
    if [[ "$1" == 3 ]]; then
        mkdir -p "${MOUNTPOINT}/boot/grub" "${MOUNTPOINT}/boot/porteux"; cp "${T}/boot.img" "${T}/core.img" "${MOUNTPOINT}/boot/grub/"
        printf 'LABEL graphical\nAPPEND changes=EXIT:/porteux\n' > "${MOUNTPOINT}/boot/porteux/porteux.cfg"; touch "${MOUNTPOINT}/boot/porteux/"{vmlinuz,initrd.zst}
    else
        mkdir -p "${MOUNTPOINT}/boot/syslinux"; printf 'LABEL graphical\nAPPEND changes=EXIT:/porteux\n' > "${MOUNTPOINT}/boot/syslinux/porteux.cfg"
        # A self-extracting archive, like the one in the ISO
        cat > "${MOUNTPOINT}/boot/porteux-installer-for-linux.run" <<RUN
#!/bin/sh
echo "run \$*" >> "${T}/calls"
while [ "\$1" != --target ]; do shift; done
cp "${T}/mbr.bin" "\$2/"; printf '#!/bin/sh\necho "extlinux \$*" >> "${T}/calls"\n' > "\$2/extlinux.x64"; chmod +x "\$2/extlinux.x64"
RUN
    fi
    ( if [[ "$2" == efi ]]; then is_efi() { :; }; else is_efi() { return 1; }; fi
      TARGET_DISK="${D}" ESP_PARTITION="${D}1" ROOT_PARTITION="${D}2" PERSISTENCE_MODE=changes BOOT_MODE=normal
      _configure_efi_boot_entry() { echo "entry" >> "${T}/calls"; }; _other_systems_here() { return 1; }
      bootloader_install ) > "${T}/said" 2>&1 && echo OK || echo "STOPPED: $(grep -oE 'GPT|does not fit|no boot loader for BIOS|not the one that was written|is damaged' "${T}/said" | head -1)"
}
_bytes() { dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null | sha256sum | cut -c1-12; }
_table bios none > /dev/null
printf 'DISK PARAMETERS OF THE BIOS' | dd of="${D}" bs=1 seek=11 conv=notrunc 2>/dev/null
before="$(_bytes "${D}" 3 87) $(_bytes "${D}" 440 72)"; rest=$(_bytes "${D}" $(( 2048 * 512 )) 4096)
assert_eq "3.0: installed" OK "$(_install 3 bios)"
assert_eq "nothing of it stays in /tmp" "" "$(find "${T}" -name 'porteux-mbr.*')"
# Everybody can read the names in /tmp, and root would write where a link of theirs leads
assert_eq "a link put next to the temporary file: not followed" "OK mine" \
    "$(echo mine > "${T}/victim"; try() { case "$1" in Reading*) for f in "${T}"/porteux-mbr.*; do ln -s "${T}/victim" "${f}.new"; done ;; esac; shift; "$@"; }; _install 3 bios) $(cat "${T}/victim" | tr -d '\0' | head -c 40)"
find "${T}" -maxdepth 1 -name 'porteux-mbr.*' -exec rm -rf {} +
assert_eq "the loader lies right after the first sector" "$(sha256sum < "${T}/core.img")" "$(dd if="${D}" bs=512 skip=1 count=588 2>/dev/null | head -c 300563 | sha256sum)"
assert_eq "its first part in the first sector" "$(_bytes "${T}/boot.img" 0 3) $(_bytes "${T}/boot.img" 90 12) $(_bytes "${T}/boot.img" 104 336)" \
    "$(_bytes "${D}" 0 3) $(_bytes "${D}" 90 12) $(_bytes "${D}" 104 336)"
assert_eq "…told not to guess the drive, like grub-install does it" "9090" "$(dd if="${D}" bs=1 skip=102 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
assert_eq "the partition table and the parameters of the disk are as they were" "${before}" "$(_bytes "${D}" 3 87) $(_bytes "${D}" 440 72)"
assert_eq "…and so is the first partition" "${rest}" "$(_bytes "${D}" $(( 2048 * 512 )) 4096)"
assert_eq "kernel and settings on the FAT partition, where every GRUB can read them" "yes APPEND changes=/porteux noresume" \
    "$([[ -f "${MOUNTPOINT}/boot/efi/boot/porteux/vmlinuz" ]] && echo yes) $(grep APPEND "${MOUNTPOINT}/boot/efi/boot/porteux/porteux.cfg")"
assert_eq "no entry in a firmware that has none" "" "$(cat "${T}/calls")"

_table efi none > /dev/null; before=$(head -c 1M "${D}" | sha256sum)
assert_eq "GPT: refused, the loader would lie over the table" "STOPPED: GPT" "$(_install 3 bios)"
assert_eq "…and nothing is written" "${before}" "$(head -c 1M "${D}" | sha256sum)"
rm -f "${D}"; truncate -s 20G "${D}"; printf 'label: dos\nstart=63, size=1GiB, type=ef\ntype=83\n' | sfdisk -q --force "${D}" 2>/dev/null; before=$(head -c 1M "${D}" | sha256sum)
assert_eq "a partition that begins too early: refused" "STOPPED: does not fit" "$(_install 3 bios)"
assert_eq "…and nothing is written" "${before}" "$(head -c 1M "${D}" | sha256sum)"
# Whatever goes wrong on the way: no first sector that is half of one thing and half of another
_table bios none > /dev/null; before=$(head -c 1M "${D}" | sha256sum); cp "${T}/boot.img" "${T}/whole.img"
head -c 300 "${T}/whole.img" > "${T}/boot.img"; assert_eq "half a boot.img" "STOPPED: is damaged ${before}" "$(_install 3 bios) $(head -c 1M "${D}" | sha256sum)"
cp "${T}/whole.img" "${T}/boot.img"; mv "${T}/core.img" "${T}/whole.img"; : > "${T}/core.img"
assert_eq "…and nothing stays in /tmp then" "" "$(find "${T}" -name 'porteux-mbr.*')"
assert_eq "an empty core.img" "STOPPED: is damaged ${before}" "$(_install 3 bios) $(head -c 1M "${D}" | sha256sum)"
mv "${T}/whole.img" "${T}/core.img"
assert_eq "the first sector cannot be read, and the user goes on" "STOPPED: is damaged ${before}" \
    "$(try() { case "$1" in Reading*) return 0 ;; esac; shift; "$@"; }; _install 3 bios) $(head -c 1M "${D}" | sha256sum)"
assert_eq "what is on the disk is not what was written: not a success" "STOPPED: not the one that was written" \
    "$(try() { case "$1" in "Installing GRUB"*) return 0 ;; esac; shift; "$@"; }; _install 3 bios)"

_table efi none > /dev/null; before=$(head -c 1M "${D}" | sha256sum)
assert_eq "UEFI: the start of the disk is left alone" "OK entry ${before}" "$(_install 3 efi) $(cat "${T}/calls") $(head -c 1M "${D}" | sha256sum)"

_table bios none > /dev/null; before=$(_bytes "${D}" 440 72)
assert_eq "2.x: installed" OK "$(_install 2 bios)"
assert_eq "extlinux from the ISO, on the FAT partition" "extlinux --install ${MOUNTPOINT}/boot/efi/boot/syslinux" "$(grep '^extlinux' "${T}/calls")"
assert_eq "its settings, next to the kernel it starts" "APPEND changes=/porteux noresume" "$(grep APPEND "${MOUNTPOINT}/boot/efi/boot/syslinux/porteux.cfg")"
assert_eq "…its own installer is only unpacked, not run" 1 "$(grep -c '^run .*--noexec' "${T}/calls" || true)"
assert_eq "its first sector, with the partition table as it was" "$(_bytes "${T}/mbr.bin" 0 440) ${before}" "$(_bytes "${D}" 0 440) $(_bytes "${D}" 440 72)"
eval "$(declare -f _install | sed 's/^_install /_install_bare /; s/( if \[\[ "\$2" == efi/rm -rf "${MOUNTPOINT}\/boot\/"*.run "${MOUNTPOINT}\/boot\/grub"; &/')"
assert_eq "no loader in the ISO: it says so instead of leaving a system that does not start" "STOPPED: no boot loader for BIOS" "$(_install_bare 2 bios)"

echo "=== The wizard ==="
source "${TUI_DIR}/disk_select.sh"
# _schemes <efi|bios> — what is offered on a computer with Windows
_schemes() {
    ( if [[ "$1" == efi ]]; then is_efi() { :; }; else is_efi() { return 1; }; fi
      get_disk_list() { :; }; AVAILABLE_DISKS=("dysk|20G|X|sata") WINDOWS_DETECTED=1 WINDOWS_ESP=/dev/dysk1; resume_disk() { :; }; : > "${T}/offered"; : > "${T}/told"; : > "${T}/texts"
      dialog_menu() { if [[ "$1" == "Partition Scheme" ]]; then shift; while [[ $# -gt 0 ]]; do echo "$1" >> "${T}/offered"; shift 2; done; return 1; fi; echo /dev/dysk; }
      dialog_msgbox() { echo "$1" >> "${T}/told"; echo "$2" >> "${T}/texts"; }; dialog_yesno() { echo "$1" >> "${T}/told"; echo "$2" >> "${T}/texts"; return 0; }
      rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?; echo "${rc} $(paste -sd, "${T}/offered") $(paste -sd, "${T}/told") ${PARTITION_SCHEME:-}" )
}
assert_eq "UEFI: all of them" "1 dual-boot,auto,manual  " "$(_schemes efi)"
assert_eq "BIOS: only the whole disk, and why, before the question about erasing it" "0  BIOS Mode,WARNING: Data Destruction auto" "$(_schemes bios)"
assert_eq "a disk it cannot start from: said here, not after all the questions" "1  BIOS Mode " "$(SECTOR=4096 _schemes bios)"
assert_eq "4 TB: what is over 2 TiB stays unused, and that is said" 1 "$(SIZE=4000000000000 _schemes bios > /dev/null; grep -c '2 TiB' "${T}/texts" || true)"
assert_eq "…only then" 0 "$(_schemes bios > /dev/null; grep -c '2 TiB' "${T}/texts" || true)"

echo "=== The FAT partition in an MS-DOS table is found again ==="
source "${LIB_DIR}/hardware.sh"
# _esps <type of the partition> <filesystem of the whole disk>
_esps() {
    ( lsblk() { case "$*" in *PARTTYPE*) echo "/dev/dysk1 $1x" | sed 's/x$//' ;; *FSTYPE*) echo "${DISKFS}" ;; esac; }
      eval "$(declare -f lsblk | sed "s|\"/dev/dysk1 \$1x\"|\"/dev/dysk1 $1x\"|")"; DISKFS="$2"; mount() { return 1; }; whole_disk_of() { echo /dev/dysk; }
      detect_esp >/dev/null 2>&1; echo "${ESP_PARTITIONS[*]}" )
}
assert_eq "UEFI" "/dev/dysk1" "$(_esps c12a7328-f81f-11d2-ba4b-00a0c93ec93b "")"
assert_eq "BIOS" "/dev/dysk1" "$(_esps 0xef "")"
assert_eq "a live medium has one too, and it is no place to install to" "" "$(_esps 0xef iso9660)"
assert_eq "another partition" "" "$(_esps 0x83 "")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
