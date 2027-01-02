#!/usr/bin/env bash
# tests/test_bootloader.sh — what the wizard chose reaches the file the machine boots from
#
# The two files are the ones from the ISO of PorteuX 3.0. Up to 2.9 the ISO had
# boot/syslinux with a porteux.cfg of the same format.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"
for _m in constants logging utils persistence bootloader iso; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

_grub_cfg() { cat << 'EOF'
menuentry "Graphics Mode" {
	linux /boot/porteux/vmlinuz changes=EXIT:/porteux kvm.enable_virt_at_load=0
	initrd /boot/porteux/intel-ucode.img /boot/porteux/amd-ucode.img /boot/porteux/initrd.zst
}

menuentry "Always Fresh" {
	linux /boot/porteux/vmlinuz baseonly norootcopy
	initrd /boot/porteux/initrd.zst
}

menuentry "Copy To RAM" {
	linux /boot/porteux/vmlinuz copy2ram kvm.enable_virt_at_load=0
	initrd /boot/porteux/intel-ucode.img /boot/porteux/amd-ucode.img /boot/porteux/initrd.zst
}

menuentry "Text Mode" {
	linux /boot/porteux/vmlinuz 3 kvm.enable_virt_at_load=0
	initrd /boot/porteux/intel-ucode.img /boot/porteux/amd-ucode.img /boot/porteux/initrd.zst
}

menuentry "Text Mode Fresh" {
	linux /boot/porteux/vmlinuz 3 baseonly norootcopy
	initrd /boot/porteux/initrd.zst
}
EOF
}
_syslinux_cfg() { cat << 'EOF'
TIMEOUT 30

LABEL graphical
MENU LABEL Graphics Mode
KERNEL /boot/porteux/vmlinuz
INITRD /boot/porteux/intel-ucode.img,/boot/porteux/amd-ucode.img,/boot/porteux/initrd.zst
APPEND changes=EXIT:/porteux kvm.enable_virt_at_load=0

LABEL fresh
MENU LABEL Always Fresh
KERNEL /boot/porteux/vmlinuz
INITRD /boot/porteux/initrd.zst
APPEND baseonly norootcopy

LABEL copy2ram
MENU LABEL Copy To RAM
KERNEL /boot/porteux/vmlinuz
INITRD /boot/porteux/intel-ucode.img,/boot/porteux/amd-ucode.img,/boot/porteux/initrd.zst
APPEND copy2ram kvm.enable_virt_at_load=0

LABEL text
MENU LABEL Text Mode
KERNEL /boot/porteux/vmlinuz
INITRD /boot/porteux/intel-ucode.img,/boot/porteux/amd-ucode.img,/boot/porteux/initrd.zst
APPEND 3 kvm.enable_virt_at_load=0

LABEL text-fresh
MENU LABEL Text Mode Fresh
KERNEL /boot/porteux/vmlinuz
INITRD /boot/porteux/initrd.zst
APPEND 3 baseonly norootcopy
EOF
}
_umpc_kernel_cmdline() { echo "${ROTATE:-}"; }
_hibernation_param() { :; }  # tests/test_hibernation.sh
try() { shift; "$@"; }
_configure_efi_boot_entry() { :; }

# _install <release> — the boot phase on a tree as the ISO leaves it
_install() {
    rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}/EFI/BOOT" "${MOUNTPOINT}/boot/efi"; touch "${MOUNTPOINT}/EFI/BOOT/bootx64.efi"
    if [[ "$1" == 3 ]]; then
        mkdir -p "${MOUNTPOINT}/boot/grub" "${MOUNTPOINT}/boot/porteux"
        _grub_cfg > "${MOUNTPOINT}/boot/grub/grub.cfg"; _syslinux_cfg > "${MOUNTPOINT}/boot/porteux/porteux.cfg"
    else
        mkdir -p "${MOUNTPOINT}/boot/syslinux"; _syslinux_cfg | sed 's|/boot/porteux/|/boot/syslinux/|g' > "${MOUNTPOINT}/boot/syslinux/porteux.cfg"
    fi
    _bootloader_install_efi > "${T}/said" 2>&1
}
# _args <file> <title or label> — kernel arguments of that entry
_args() {
    awk -v want="$2" '/^menuentry/ { split($0, q, "\""); cur=q[2] } $1=="LABEL" { cur=$2 }
        ($1=="linux" || $1=="APPEND") && cur==want { $1=""; sub(/^ (\/[^ ]* ?)?/, ""); print }' "$1"
}
G="${MOUNTPOINT}/boot/efi/boot/grub/grub.cfg"; P="${MOUNTPOINT}/boot/efi/boot/porteux/porteux.cfg"
export USERNAME=jan PERSISTENCE_MODE=changes BOOT_MODE=normal

echo "=== PorteuX 3.0: GRUB ==="
# With changes=EXIT: everything lives in RAM until a clean shutdown. A file saved and
# synced was gone after a power cut.
_install 3
assert_eq "the default entry saves to the disk all along" "changes=/porteux login=jan kvm.enable_virt_at_load=0" "$(_args "${G}" "Graphics Mode")"
assert_eq "…so do the others" "changes=/porteux login=jan copy2ram kvm.enable_virt_at_load=0|changes=/porteux login=jan 3 kvm.enable_virt_at_load=0" \
    "$(_args "${G}" "Copy To RAM")|$(_args "${G}" "Text Mode")"
assert_eq "…but not the ones that start fresh by design" "baseonly norootcopy|3 baseonly norootcopy" "$(_args "${G}" "Always Fresh")|$(_args "${G}" "Text Mode Fresh")"
assert_eq "kernel and initrd of every entry are as they were" "$(_grub_cfg | grep -c 'linux /boot/porteux/vmlinuz\|initrd /boot/porteux')" "$(grep -c 'linux /boot/porteux/vmlinuz\|initrd /boot/porteux' "${G}")"
assert_eq "the copy on the data partition says the same" "" "$(diff "${G}" "${MOUNTPOINT}/boot/grub/grub.cfg")"
assert_eq "porteux.cfg next to the kernel too" "changes=/porteux login=jan kvm.enable_virt_at_load=0" "$(_args "${P}" graphical)"
assert_eq "no warning that the settings were not applied" "0" "$(grep -c 'not applied' "${T}/said" || true)"
assert_eq "the default entry" 'set default="Graphics Mode"' "$(grep 'set default' "${G}")"
before=$(cat "${G}"); _bootloader_install_efi > /dev/null 2>&1; _apply_boot_config "${MOUNTPOINT}/boot/efi" > /dev/null 2>&1
assert_eq "run again: nothing piles up" "${before}" "$(cat "${G}")"
BOOT_MODE=text; _install 3
assert_eq "text mode chosen: it is the default" 'set default="Text Mode"' "$(grep 'set default' "${G}")"
BOOT_MODE=fresh; _install 3
assert_eq "fresh chosen as the default, with persistence: it gets it" "changes=/porteux login=jan baseonly norootcopy" "$(_args "${G}" "Always Fresh")"
BOOT_MODE=normal PERSISTENCE_MODE=none; _install 3
assert_eq "no persistence: nowhere" "0" "$(grep -c 'changes=' "${G}" || true)"
PERSISTENCE_MODE=changes; ROTATE="fbcon=rotate:1 video=eDP-1:panel_orientation=right_side_up" _install 3
assert_eq "a rotated screen: every entry" "5" "$(grep -c 'linux .*panel_orientation=' "${G}" || true)"

echo "=== PorteuX 2.x: syslinux ==="
_install 2; S="${MOUNTPOINT}/boot/efi/boot/syslinux/porteux.cfg"
assert_eq "as before" "changes=/porteux login=jan kvm.enable_virt_at_load=0|DEFAULT graphical" "$(_args "${S}" graphical)|$(grep DEFAULT "${S}")"
rm -rf "${MOUNTPOINT}/boot/efi/boot"
assert_eq "nothing to write to: it says so" "1" "$(_apply_boot_config "${MOUNTPOINT}/boot/efi" 2>&1 | grep -c 'not applied' || true)"

echo "=== porteux-update-modules --fix-persistence ==="
# For systems that the installer left with changes=EXIT:
F="${T}/fix/boot"; mkdir -p "${F}/grub"; _grub_cfg > "${F}/grub/grub.cfg"
ALLOW_NONROOT_FIX=1 bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --fix-persistence --cfg "${F}/grub/grub.cfg" > "${T}/fixed" 2>&1 || true
assert_eq "it knows grub.cfg" "changes=/porteux kvm.enable_virt_at_load=0|baseonly norootcopy" "$(_args "${F}/grub/grub.cfg" "Graphics Mode")|$(_args "${F}/grub/grub.cfg" "Always Fresh")"
assert_eq "…and leaves a backup" "1" "$(find "${F}/grub" -name 'grub.cfg.bak-*' | wc -l | tr -d ' ')"
_syslinux_cfg > "${F}/porteux.cfg"
ALLOW_NONROOT_FIX=1 bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --fix-persistence --cfg "${F}/porteux.cfg" > /dev/null 2>&1 || true
assert_eq "…and porteux.cfg as before" "changes=/porteux 3 kvm.enable_virt_at_load=0" "$(_args "${F}/porteux.cfg" text)"

echo "=== The checksum of the ISO ==="
# The release has had no sha256sum.txt since 3.0: nothing was verified
_verify() {
    ( ISO_FILE="${T}/porteux-9.iso" ISO_FILENAME=porteux-9.iso ISO_URL=https://github.com/porteux/porteux/releases/download/v9/porteux-9.iso; echo iso > "${ISO_FILE}"
      _PORTEUX_RELEASE_JSON='[{"name": "other.iso", "digest": "sha256:'"$(printf '%064d' 1)"'", "browser_download_url": "https://github.com/porteux/porteux/releases/download/v9/other.iso"},
        {"name": "porteux-9.iso", '"$1"'"browser_download_url": "https://github.com/porteux/porteux/releases/download/v9/porteux-9.iso"}]'
      curl() { return 22; }; stat() { echo 200000000; }
      iso_verify 2>&1 && echo OK || echo REFUSED ) | grep -o 'SHA256 verification passed\|SHA256 mismatch\|skipping verification\|^OK\|^REFUSED' | paste -sd' ' -
}
assert_eq "taken from the list of files of the release" "SHA256 verification passed OK" "$(_verify "\"digest\": \"sha256:$(echo iso | sha256sum | cut -d' ' -f1)\", ")"
assert_eq "a damaged file is refused" "SHA256 mismatch REFUSED" "$(_verify "\"digest\": \"sha256:$(printf '%064d' 0)\", ")"
assert_eq "none given: a warning, not the one of the file before it" "skipping verification OK" "$(_verify '"digest": null, ')"
assert_eq "…also when there is no such field at all" "skipping verification OK" "$(_verify '')"

echo "=== Boot configs that are not ours, or not as usual ==="
_foreign() { printf '%s\n' "menuentry 'Arch' {" "	linux /boot/vmlinuz-linux root=/dev/zz3" "}" "menuentry 'PorteuX' {" "	linux /boot/porteux/vmlinuz changes=EXIT:/porteux" "}"; }
_shared_esp() { mkdir -p "${T}/mnt/boot/efi/boot/grub"; _foreign > "${T}/mnt/boot/efi/boot/grub/grub.cfg"; }
( eval "$(declare -f _install | sed 's/_bootloader_install_efi > /_shared_esp; _bootloader_install_efi > /')"; _install 3 )
assert_eq "the menu of another system on a shared ESP stays" "" "$(diff <(_foreign) "${G}")"
assert_eq "…and PorteuX gets its settings all the same" "changes=/porteux login=jan kvm.enable_virt_at_load=0" "$(_args "${P}" graphical)"
_foreign > "${F}/grub/grub.cfg"
ALLOW_NONROOT_FIX=1 bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --fix-persistence --cfg "${F}/grub/grub.cfg" > /dev/null 2>&1 || true
assert_eq "--fix-persistence there: only the entry of PorteuX" "root=/dev/zz3|changes=/porteux" "$(_args "${F}/grub/grub.cfg" "x" ; awk '/vmlinuz-linux/ { print $3 }' "${F}/grub/grub.cfg")|$(awk '/porteux\/vmlinuz/ { print $3 }' "${F}/grub/grub.cfg")"
{ echo "DEFAULT text"; _syslinux_cfg; } > "${T}/porteux.cfg"; _rewrite_boot_config "${T}/porteux.cfg" >/dev/null 2>&1
assert_eq "DEFAULT in the first line: replaced, not lost" "DEFAULT graphical" "$(grep DEFAULT "${T}/porteux.cfg")"
mkdir -p "${T}/q"; _grub_cfg | tr '"' "'" > "${T}/q/grub.cfg"; _rewrite_boot_config "${T}/q/grub.cfg" >/dev/null 2>&1
assert_eq "names in single quotes: fresh stays fresh" "1" "$(grep -c 'vmlinuz baseonly norootcopy' "${T}/q/grub.cfg" || true)"
mkdir -p "${T}/fb" "${T}/m/zz2/porteux/base" "${T}/m/zz1/boot/grub" "${T}/m/yy1/porteux/base"
printf '#!/bin/sh\necho "${3%%%%[0-9]*}"\n' > "${T}/fb/lsblk"; chmod +x "${T}/fb/lsblk"
# _fixed <kind of the data partition> — its ESP is zz1; a FAT32 stick, yy1, is there too
_fixed() {
    printf '%s\n' "/dev/zz1 ${T}/m/zz1 vfat rw 0 0" "/dev/zz2 ${T}/m/zz2 $1 rw 0 0" "/dev/yy1 ${T}/m/yy1 vfat rw 0 0" > "${T}/fatmounts"; _grub_cfg > "${T}/m/zz1/boot/grub/grub.cfg"
    PATH="${T}/fb:${PATH}" ALLOW_NONROOT_FIX=1 PROC_MOUNTS="${T}/fatmounts" bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --fix-persistence --cfg "${T}/m/zz1/boot/grub/grub.cfg" > "${T}/fixed" 2>&1 || true
    _args "${T}/m/zz1/boot/grub/grub.cfg" "Copy To RAM"
}
# A folder on FAT32 cannot hold the changes: there they are in a file (porteux#5)
echo x > "${T}/m/zz2/porteux/changes.dat"
assert_eq "--fix-persistence on a FAT32 installation: the file with the changes" "changes=/porteux/changes.dat copy2ram kvm.enable_virt_at_load=0" "$(_fixed vfat)"
assert_eq "…and it says so" "1 0" "$(grep -c 'label has changes=/porteux/changes.dat$' "${T}/fixed" || true) $(grep -c 'no /porteux/changes.dat' "${T}/fixed" || true)"
assert_eq "…a file like that next to an ext4 installation is not used" "changes=/porteux copy2ram kvm.enable_virt_at_load=0" "$(_fixed ext4)"
# Only the ESP is mounted: whether the data is on FAT32 cannot be seen, but the config says it
_esp_only() { _grub_cfg | sed "s|EXIT:/porteux|$1|" > "${T}/m/zz1/boot/grub/grub.cfg"; echo "/dev/zz1 ${T}/m/zz1 vfat rw 0 0" > "${T}/fatmounts"
    PATH="${T}/fb:${PATH}" ALLOW_NONROOT_FIX=1 PROC_MOUNTS="${T}/fatmounts" bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --fix-persistence --cfg "${T}/m/zz1/boot/grub/grub.cfg" > "${T}/fixed" 2>&1 || true
    echo "$(_args "${T}/m/zz1/boot/grub/grub.cfg" "Copy To RAM") $(grep -c 'is not mounted' "${T}/fixed" || true)"; }
assert_eq "…the data partition is not mounted: a file named by one entry goes for all" "changes=/porteux/changes.dat copy2ram kvm.enable_virt_at_load=0 0" "$(_esp_only /porteux/changes.dat)"
assert_eq "…and nothing names one: a folder, but it says what it could not see" "changes=/porteux copy2ram kvm.enable_virt_at_load=0 1" "$(_esp_only EXIT:/porteux)"
mkdir -p "${T}/m/my disk"; mv "${T}/m/zz2/porteux" "${T}/m/my disk/porteux"; _grub_cfg > "${T}/m/zz1/boot/grub/grub.cfg"; printf '%s\n' "/dev/zz1 ${T}/m/zz1 vfat rw 0 0" "/dev/zz2 ${T}/m/my\\040disk vfat rw 0 0" > "${T}/fatmounts"
PATH="${T}/fb:${PATH}" ALLOW_NONROOT_FIX=1 PROC_MOUNTS="${T}/fatmounts" bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --fix-persistence --cfg "${T}/m/zz1/boot/grub/grub.cfg" > /dev/null 2>&1 || true
assert_eq "…mounted under a name with a space" "changes=/porteux/changes.dat copy2ram kvm.enable_virt_at_load=0" "$(_args "${T}/m/zz1/boot/grub/grub.cfg" "Copy To RAM")"
mv "${T}/m/my disk/porteux" "${T}/m/zz2/porteux"
rm "${T}/m/zz2/porteux/changes.dat"
assert_eq "…without the file nothing can be kept, and that is said" "changes=EXIT:/porteux copy2ram kvm.enable_virt_at_load=0 1 0" "$(_fixed vfat) $(grep -c 'no /porteux/changes.dat' "${T}/fixed" || true) $(grep -c 'label has changes=/porteux' "${T}/fixed" || true)"
assert_eq "…a FAT32 stick next to an ext4 installation changes nothing" "changes=/porteux copy2ram kvm.enable_virt_at_load=0" "$(_fixed ext4)"
FILESYSTEM=fat32; _install 3; unset FILESYSTEM
assert_eq "FAT32 cannot hold a folder of changes: they are in a file" "changes=/porteux/changes.dat login=jan kvm.enable_virt_at_load=0" "$(_args "${P}" graphical)"

echo "=== Cut off between the download and the extraction ==="
# Only iso_download said where the file is, and --resume skips it
_after_resume() {
    ( unset ISO_FILE ISO_FILENAME; ISO_URL=https://example.org/v9/porteux-9.iso; rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}/tmp"
      if [[ "$2" == yes ]]; then echo iso > "${MOUNTPOINT}/tmp/porteux-9.iso"; fi
      curl() { return 22; }; stat() { echo 200000000; }; mount() { echo "mount ${*: -2:1}" >&3; }; umount() { :; }; cp() { :; }; rmdir() { :; }; _release_asset_sha256() { :; }
      "$1" ) 3>&1 >/dev/null 2>"${T}/err" || grep -o 'is not on the disk' "${T}/err" || echo "stopped: $(tail -1 "${T}/err")"
}
assert_eq "the file is found again: verified" "" "$(_after_resume iso_verify yes)"
assert_eq "…and extracted" "mount ${MOUNTPOINT}/tmp/porteux-9.iso" "$(_after_resume iso_extract yes)"
assert_eq "it is not there: stop with a reason" "is not on the disk" "$(_after_resume iso_extract no)"

echo "=== What --resume checks again ==="
source "${SCRIPT_DIR}/tui/progress.sh"
# _kept <what is on the target> <checkpoints> — those that are left
_kept() {
    ( CHECKPOINT_DIR="${T}/cp"; ROOT_PARTITION=/dev/null ISO_URL=https://example.org/porteux-9.iso; rm -rf "${CHECKPOINT_DIR}" "${MOUNTPOINT}"; mkdir -p "${CHECKPOINT_DIR}" "${MOUNTPOINT}/tmp"
      for f in $1; do mkdir -p "$(dirname "${MOUNTPOINT}/${f}")"; touch "${MOUNTPOINT}/${f}"; done; for c in $2; do touch "${CHECKPOINT_DIR}/${c}"; done
      mountpoint() { :; }; _validate_and_clean_checkpoints >/dev/null 2>&1; command ls "${CHECKPOINT_DIR}" | paste -sd' ' - )
}
assert_eq "network and tools always, the rest is kept" "iso_download iso_verify" "$(_kept "tmp/porteux-9.iso" "preflight iso_download iso_verify")"
assert_eq "the ISO is gone (damaged, removed): download it" "" "$(_kept "" "preflight iso_download")"
assert_eq "…but not when it was removed because it is extracted" "iso_download iso_extract iso_verify users" \
    "$(_kept "porteux/base/001.xzm" "preflight iso_download iso_verify iso_extract users")"

echo "=== The disks of other systems ==="
# The first stage of PorteuX mounts every partition for writing, at every start
# _alone <what lsblk lists> [VAR=value...] — arguments of the entries Graphics Mode | Always Fresh
_alone() {
    ( rm -rf "${T}/alone"; mkdir -p "${T}/alone/boot/porteux" "${T}/alone/boot/grub"; [[ -n "${OLD:-}" ]] || touch "${T}/alone/boot/porteux/initrd.zst"; _grub_cfg > "${T}/alone/boot/grub/grub.cfg"
      MOUNTPOINT="${T}/alone" ROOT_PARTITION=/dev/zz2 DRY_RUN=0 PERSISTENCE_MODE=changes BOOT_MODE=normal; unset USERNAME; LIST="$1"; declare -A DETECTED_OSES=(); UNREADABLE_PARTITIONS=""
      detect_installed_oses() { [[ -z "${OS_ON:-}" ]] || DETECTED_OSES["${OS_ON}"]=Windows; UNREADABLE_PARTITIONS="${UNREADABLE:-}"; }
      lsblk() { [[ "${LIST}" != broken ]] || return 1; printf '%b' "${LIST}"; }; get_uuid() { echo ROOT-1; }; same_device() { [[ "$1" == "$2" ]]; }
      _apply_boot_config "${T}/alone"; [[ -z "${AGAIN:-}" ]] || _apply_boot_config "${T}/alone" ) >/dev/null 2>&1
    echo "$(_args "${T}/alone/boot/grub/grub.cfg" "Graphics Mode")|$(_args "${T}/alone/boot/grub/grub.cfg" "Always Fresh")"
}
N="nohd from=UUID:ROOT-1" U="changes=/porteux kvm.enable_virt_at_load=0|baseonly norootcopy" L='/dev/zz1 vfat\n/dev/zz2 ext4\n'
W="${N} changes=/porteux kvm.enable_virt_at_load=0|${N} baseonly norootcopy"
assert_eq "PorteuX alone: as it always was" "${U}" "$(_alone "${L}")"
assert_eq "its own partition is not another system" "${U}" "$(OS_ON=/dev/zz2 _alone "${L}")"
assert_eq "Windows next to it: no disk is mounted but its own, in every entry" "${W}" "$(OS_ON=/dev/zz5 _alone "${L}")"
assert_eq "…once, also when the phase runs again" "${W}" "$(AGAIN=1 OS_ON=/dev/zz5 _alone "${L}")"
assert_eq "something that cannot be read: the same" "${W}" "$(UNREADABLE=" /dev/zz6" _alone "${L}")"
assert_eq "an encrypted partition: the same, its /boot lies open next to it" "${W}" "$(_alone "${L}/dev/zz7 crypto_LUKS\n")"
assert_eq "a disk with files and no system: as it always was" "${U}" "$(_alone "${L}/dev/yy1 ext4\n")"
assert_eq "nobody can say what is there: better not" "${W}" "$(_alone broken)"
assert_eq "older releases: not known whether they can do it" "${U}" "$(OLD=1 OS_ON=/dev/zz5 _alone "${L}")"
_welcome() { ( source "${SCRIPT_DIR}/tui/welcome.sh"; printf '%s\n' "$@" > "${T}/live"; PROC_MOUNTS="${T}/live" _disks_mounted_for_writing ); }
assert_eq "the live system has mounted them: named on the first screen" "/dev/sda3 /dev/sdb1" \
    "$(_welcome "/dev/sdb1 /mnt/sdb1 ntfs3 rw,noatime 0 0" "/dev/sda3 /mnt/sda3 ext4 rw,noatime 0 0" "/dev/sda1 /mnt/sda1 vfat rw 0 0" "/dev/sr0 /mnt/sr0 iso9660 ro 0 0" "/dev/loop0 /mnt/live/x ext4 rw 0 0" "/dev/sdc1 /mnt/sdc1 ext4 ro 0 0")"
assert_eq "…started with nohd there are none" "" "$(_welcome "/dev/sr0 /mnt/sr0 iso9660 ro 0 0")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
