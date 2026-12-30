#!/usr/bin/env bash
# tests/test_upgrade_base.sh — porteux-update-modules --upgrade-base swaps every copy of the
# kernel together with the base, and nothing that belongs to somebody else (porteux#5)
#
# On directories: what is mounted where and on which disk comes from stubs.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

M="${T}/mnt" B="${T}/bin"; mkdir -p "${B}" "${T}/efi"
printf '#!/bin/sh\necho 0\n' > "${B}/id"; printf '#!/bin/sh\ncat "%s/loops" 2>/dev/null; true\n' "${T}" > "${B}/losetup"
# lsblk -no PKNAME <partition> and lsblk -nrpo NAME,FSTYPE <disk>: zz1 is on zz, a whole disk on nothing
cat > "${B}/lsblk" <<STUB
#!/bin/sh
[ -z "\${NO_LSBLK:-}" ] || exit 1
for last; do :; done
case "\$*" in
    *PKNAME*) case "\$last" in *[0-9]) basename "\${last%%[0-9]*}" ;; *) echo ;; esac ;;
    *FSTYPE*) cat "${T}/parts" ;;
esac
STUB
chmod +x "${B}"/*

# _boot <root> <boot/syslinux|boot/porteux> <what> — kernel, initrd, microcode, settings and loader
_boot() {
    mkdir -p "$1/$2" "$1/EFI/BOOT"
    for f in vmlinuz initrd.zst intel-ucode.img amd-ucode.img; do echo "$3" > "$1/$2/${f}"; done
    echo "settings $3" > "$1/$2/porteux.cfg"; echo "$3" > "$1/EFI/BOOT/bootx64.efi"
}
# _system <release of the installation: 2|3> <release of the ISO: 2|3> [one] — one: no kernel on zz1
_system() {
    local k=([2]=boot/syslinux [3]=boot/porteux) n
    rm -rf "${M}" "${T}/iso" "${T}/loops"; mkdir -p "${M}/zz2/porteux/"{base,changes,modules} "${T}/iso/porteux/base"
    for n in 000-kernel-1 001-core-1 002-gui-1 002-xtra-1 003-lxqt-1; do echo old > "${M}/zz2/porteux/base/${n}.xzm"; done
    for n in 000-kernel-2 001-core-2 002-gui-2 002-xtra-2 003-lxqt-2; do echo new > "${T}/iso/porteux/base/${n}.xzm"; done
    echo mine > "${M}/zz2/porteux/changes/file"
    _boot "${M}/zz2" "${k[$1]}" old; mkdir -p "${M}/zz1"; [[ -n "${3:-}" ]] || _boot "${M}/zz1" "${k[$1]}" old; _boot "${T}/iso" "${k[$2]}" new
    printf '%s\n' "/dev/zz1 ${M}/zz1 vfat rw 0 0" "/dev/zz2 ${M}/zz2 ext4 rw 0 0" > "${T}/mounts"
    printf '%s\n' "/dev/zz" "/dev/zz1 vfat" "/dev/zz2 ext4" > "${T}/parts"
}
# _upgrade [arguments] — its code; what it said is in ${T}/out
_upgrade() {
    local rc=0
    PATH="${B}:${PATH}" MNT_DIR="${M}" PROC_MOUNTS="${T}/mounts" EFI_DIR="${EFI-${T}/efi}" bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" \
        --upgrade-base --base-dir "${M}/zz2/porteux/base" --iso "${T}/iso" "$@" > "${T}/out" 2>&1 || rc=$?
    echo "${rc}"
}
# _state <root> <kernel directory> — vmlinuz, initrd, both microcodes, settings, loader
_state() { ( cd "$1"; cat "$2"/{vmlinuz,initrd.zst,intel-ucode.img,amd-ucode.img,porteux.cfg} EFI/BOOT/bootx64.efi ) 2>&1 | paste -sd, -; }
_base() { ( cd "${M}/zz2/porteux/base"; printf '%s ' *; cat ./*.xzm | sort -u ) | paste -sd' ' -; }
NEW="new,new,new,new,settings old,new" OLD="old,old,old,old,settings old,old"
NEW_BASE="000-kernel-2.xzm 001-core-2.xzm 002-gui-2.xzm 002-xtra-2.xzm 003-lxqt-2.xzm new"
OLD_BASE="000-kernel-1.xzm 001-core-1.xzm 002-gui-1.xzm 002-xtra-1.xzm 003-lxqt-1.xzm old"

echo "=== 3.0 to a newer one ==="
_system 3 3
assert_eq "goes through" 0 "$(_upgrade)"
assert_eq "the base is the new one" "${NEW_BASE}" "$(_base)"
assert_eq "kernel, initrd, microcode and loader on the ESP too, with the settings kept" "${NEW}" "$(_state "${M}/zz1" boot/porteux)"
assert_eq "…and on the data partition" "${NEW}" "$(_state "${M}/zz2" boot/porteux)"
assert_eq "the changes of the user are left alone" "mine" "$(cat "${M}/zz2/porteux/changes/file")"
echo "=== Rollback, with the commands it has printed ==="
sed -n '/^ROLLBACK/,/^  sync/p' "${T}/out" | sed 1d > "${T}/rollback.sh"
assert_eq "they run without an error" 0 "$(rc=0; bash -e "${T}/rollback.sh" >/dev/null 2>&1 || rc=$?; echo "${rc}")"
assert_eq "the old base" "${OLD_BASE}" "$(_base)"
assert_eq "the old boot files, both copies" "${OLD}|${OLD}" "$(_state "${M}/zz1" boot/porteux)|$(_state "${M}/zz2" boot/porteux)"

echo "=== 2.x to 3.0 ==="
# Its syslinux loads any kernel. The GRUB of 3.0 would look for boot/porteux and end at "grub>".
_system 2 3
assert_eq "goes through" 0 "$(_upgrade)"
assert_eq "the new kernel where syslinux looks for it, and syslinux stays" "new,new,new,new,settings old,old" "$(_state "${M}/zz1" boot/syslinux)"
assert_eq "…on the data partition too" "new,new,new,new,settings old,old" "$(_state "${M}/zz2" boot/syslinux)"
assert_eq "the base is the new one" "${NEW_BASE}" "$(_base)"
_system 2 2
assert_eq "2.x to a newer 2.x: as before, with the loader" "0 ${NEW} ${NEW}" "$(_upgrade) $(_state "${M}/zz1" boot/syslinux) $(_state "${M}/zz2" boot/syslinux)"

echo "=== What belongs to somebody else ==="
_system 3 3
_boot "${M}/yy1" boot/porteux old; echo "/dev/yy1 ${M}/yy1 vfat rw 0 0" >> "${T}/mounts"                 # a PorteuX stick
mkdir -p "${M}/zz5/EFI/BOOT"; echo theirs > "${M}/zz5/EFI/BOOT/bootx64.efi"; echo "/dev/zz5 ${M}/zz5 vfat rw 0 0" >> "${T}/mounts"   # an ESP without PorteuX
assert_eq "goes through" 0 "$(_upgrade)"
assert_eq "a PorteuX stick keeps its kernel: its base is not touched either" "${OLD}" "$(_state "${M}/yy1" boot/porteux)"
assert_eq "…and that is said" 1 "$(grep -c -- "--esp ${M}/yy1" "${T}/out" || true)"
assert_eq "the loader of another system is left alone" "theirs" "$(cat "${M}/zz5/EFI/BOOT/bootx64.efi")"
# _elsewhere — the only other kernel is on another disk: a stick, or the ESP it starts from?
_elsewhere() { _system 3 3 one; _boot "${M}/yy1" boot/porteux old; printf '%s\n' "/dev/yy1 ${M}/yy1 vfat rw 0 0" "/dev/zz2 ${M}/zz2 ext4 rw 0 0" > "${T}/mounts"; echo "/dev/zz2 ext4" > "${T}/parts"; }
_elsewhere
assert_eq "the only other kernel is on another disk: asks, in BIOS mode too" "1 ${OLD_BASE} ${OLD}" "$(EFI=/nowhere _upgrade) $(_base) $(_state "${M}/yy1" boot/porteux)"
assert_eq "…naming it" 1 "$(grep -c -- "--esp ${M}/yy1" "${T}/out" || true)"
assert_eq "…named with --esp it gets the new kernel" "0 ${NEW}" "$(_upgrade --esp "${M}/yy1") $(_state "${M}/yy1" boot/porteux)"
_elsewhere
assert_eq "…with --no-esp it does not" "0 ${OLD}" "$(_upgrade --no-esp) $(_state "${M}/yy1" boot/porteux)"
# Two sticks without a partition table: neither has a disk above it
_system 3 3 one; _boot "${M}/yy" boot/porteux old; printf '%s\n' "/dev/zz ${M}/zz2 ext4 rw 0 0" "/dev/yy ${M}/yy vfat rw 0 0" > "${T}/mounts"; echo "/dev/zz ext4" > "${T}/parts"
assert_eq "two disks without partitions are not one disk" "1 ${OLD}" "$(EFI=/nowhere _upgrade) $(_state "${M}/yy" boot/porteux)"
_system 3 3
assert_eq "nobody can say which disk it is: nothing is taken for granted" "1 ${OLD_BASE} ${OLD}" "$(NO_LSBLK=1 _upgrade) $(_base) $(_state "${M}/zz1" boot/porteux)"
_system 3 3; mv "${M}/zz1" "${M}/my esp"; printf '%s\n' "/dev/zz1 ${M}/my\\040esp vfat rw 0 0" "/dev/zz2 ${M}/zz2 ext4 rw 0 0" > "${T}/mounts"
assert_eq "a space in the name of the directory" "0 ${NEW}" "$(_upgrade) $(_state "${M}/my esp" boot/porteux)"
sed -n '/^ROLLBACK/,/^  sync/p' "${T}/out" | sed 1d > "${T}/rollback.sh"; bash -e "${T}/rollback.sh" >/dev/null 2>&1 || true
assert_eq "…also in the rollback" "${OLD}" "$(_state "${M}/my esp" boot/porteux)"

echo "=== A copy that was not found is a reason to stop ==="
# _nothing <arguments> — code, and is everything as it was?
_nothing() { echo "$(_upgrade "$@") $(_base) $(_state "${M}/zz2" boot/porteux)"; }
_not_mounted() { _system 3 3 one; echo "/dev/zz2 ${M}/zz2 ext4 rw 0 0" > "${T}/mounts"; }
_not_mounted
assert_eq "UEFI, the ESP is not mounted" "1 ${OLD_BASE} ${OLD}" "$(_nothing)"
assert_eq "BIOS: the disk has a FAT partition, and it is not mounted" "1 ${OLD_BASE} ${OLD}" "$(EFI=/nowhere _nothing)"
assert_eq "…which is named" 1 "$(grep -c '/dev/zz1' "${T}/out" || true)"
# Older versions of the installer left it empty in BIOS mode
_system 3 3 one
assert_eq "BIOS: it is mounted and empty, so there is only one kernel" "0 ${NEW}" "$(EFI=/nowhere _upgrade) $(_state "${M}/zz2" boot/porteux)"
_not_mounted; echo "/dev/zz2 ext4" > "${T}/parts"
assert_eq "BIOS and no such partition: goes on" "0 ${NEW}" "$(EFI=/nowhere _upgrade) $(_state "${M}/zz2" boot/porteux)"
# Everything on one FAT32 partition: that is the one it starts from
_not_mounted; echo "/dev/zz2 ${M}/zz2 vfat rw 0 0" > "${T}/mounts"; echo "/dev/zz2 vfat" > "${T}/parts"
assert_eq "BIOS and one FAT partition with everything on it: goes on" 0 "$(EFI=/nowhere _upgrade)"
_not_mounted
assert_eq "told that there is none: goes on" 0 "$(_upgrade --no-esp)"
_system 3 3; rm "${T}/iso/boot/porteux/vmlinuz"
assert_eq "an ISO without a kernel" "1 ${OLD_BASE} ${OLD}" "$(_nothing)"
_system 3 3; echo "/dev/loop1: [2049]:12 (${M}/zz2/porteux/base/001-core-1.xzm)" > "${T}/loops"
assert_eq "the base is in use" "1 ${OLD_BASE} ${OLD}" "$(_nothing)"

echo "=== Interrupted in the middle ==="
_system 3 3; printf '#!/bin/sh\ncase "$*" in *iso/boot/porteux/vmlinuz*zz1*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v cp)" > "${B}/cp"; chmod +x "${B}/cp"
assert_eq "the ESP cannot be written: it stops" 1 "$(_upgrade)"
rm "${B}/cp"; sed -n '/^ROLLBACK/,/^  sync/p' "${T}/out" | sed 1d > "${T}/rollback.sh"; bash -e "${T}/rollback.sh" >/dev/null 2>&1 || true
assert_eq "…and what it prints brings everything back" "${OLD_BASE} ${OLD} ${OLD}" "$(_base) $(_state "${M}/zz1" boot/porteux) $(_state "${M}/zz2" boot/porteux)"

_system 3 3; printf '#!/bin/sh\ncase "$1" in *base/001*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "${B}/mv"; chmod +x "${B}/mv"
assert_eq "the old base cannot be moved away: it stops" 1 "$(_upgrade)"
rm "${B}/mv"; sed -n '/^ROLLBACK/,/^  sync/p' "${T}/out" | sed 1d > "${T}/rollback.sh"; bash -e "${T}/rollback.sh" >/dev/null 2>&1 || true
assert_eq "…and the rollback does not remove what is still there" "${OLD_BASE} ${OLD}" "$(_base) $(_state "${M}/zz2" boot/porteux)"

echo "=== Started with nohd: the partition of PorteuX is a link in /mnt ==="
_system 3 3; mkdir -p "${M}/live/mnt"; mv "${M}/zz2" "${M}/live/mnt/zz2"; ln -s "${M}/live/mnt/zz2" "${M}/zz2"; sed -i "s|${M}/zz2|${M}/live/mnt/zz2|" "${T}/mounts"
assert_eq "both copies, each once" "0 ${NEW} ${NEW} 2" "$(_upgrade) $(_state "${M}/zz1" boot/porteux) $(_state "${M}/zz2" boot/porteux) $(find "${M}/live/mnt/zz2/porteux/" -maxdepth 2 -path '*/.upgrade-backup-*/boot-*' | wc -l | tr -d ' ')"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
