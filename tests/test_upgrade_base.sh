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
# lsblk -nsrpo NAME,TYPE <device>: it and what it lies on; -nrpo NAME,FSTYPE <disk>: what is on it
cat > "${B}/lsblk" <<STUB
#!/bin/sh
[ -z "\${NO_LSBLK:-}" ] || exit 1
for last; do :; done
case "\$*" in
    *NAME,TYPE*) case "\$last" in
        *n[0-9]p[0-9]) echo "\$last part"; echo "\${last%p?} disk" ;;
        *[0-9]) echo "\$last part"; echo "\${last%%[0-9]*} disk" ;;
        *) echo "\$last disk" ;; esac ;;
    *NAME,FSTYPE*) cat "${T}/parts" ;;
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
# _rollback — run the script it names; the code
_rollback() {
    local rc=0 script
    script=$(sed -n 's/^ROLLBACK.*: *bash //p' "${T}/out" | head -1); eval "script=${script}"
    bash "${script:-/nowhere}" >/dev/null 2>&1 || rc=$?; echo "${rc}"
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
echo "=== Rollback, with the script it has left ==="
assert_eq "it runs without an error" 0 "$(_rollback)"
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
# A second PorteuX on the same disk has a kernel of its own, for its own base
_system 3 3; _boot "${M}/zz3" boot/porteux old; mkdir -p "${M}/zz3/porteux/base"; echo old > "${M}/zz3/porteux/base/001-core-1.xzm"; echo "/dev/zz3 ${M}/zz3 ext4 rw 0 0" >> "${T}/mounts"
assert_eq "another installation on the same disk" "0 ${NEW} ${OLD}" "$(_upgrade) $(_state "${M}/zz1" boot/porteux) $(_state "${M}/zz3" boot/porteux)"
_system 3 3 one; _boot "${M}/zz3" boot/porteux old; mkdir -p "${M}/zz3/porteux/base"; echo old > "${M}/zz3/porteux/base/001-core-1.xzm"; printf '%s\n' "/dev/zz2 ${M}/zz2 ext4 rw 0 0" "/dev/zz3 ${M}/zz3 ext4 rw 0 0" > "${T}/mounts"
assert_eq "…does not pass for the ESP that is not mounted" "1 ${OLD}" "$(_upgrade) $(_state "${M}/zz2" boot/porteux)"
_system 3 3; mv "${M}/zz1" "${T}/efi-dir"; printf '%s\n' "/dev/zz1 ${T}/efi-dir vfat rw 0 0" "/dev/zz2 ${M}/zz2 ext4 rw 0 0" > "${T}/mounts"
assert_eq "the ESP is mounted in an unusual place: found by its partition" "0 ${NEW}" "$(_upgrade) $(_state "${T}/efi-dir" boot/porteux)"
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
assert_eq "…--force is about a base in use, not about this" "1 ${OLD}" "$(_upgrade --force) $(_state "${M}/yy1" boot/porteux)"
assert_eq "…with --no-esp it does not" "0 ${OLD}" "$(_upgrade --no-esp) $(_state "${M}/yy1" boot/porteux)"
_elsewhere; mkdir -p "${M}/yy1/porteux/base"; echo old > "${M}/yy1/porteux/base/001-core-1.xzm"
assert_eq "a whole PorteuX named with --esp: refused, its base would not fit its kernel" "1 ${OLD_BASE} ${OLD}" "$(_upgrade --esp "${M}/yy1") $(_base) $(_state "${M}/yy1" boot/porteux)"
# Two sticks without a partition table: neither has a disk above it
_system 3 3 one; _boot "${M}/yy" boot/porteux old; printf '%s\n' "/dev/zz ${M}/zz2 ext4 rw 0 0" "/dev/yy ${M}/yy vfat rw 0 0" > "${T}/mounts"; echo "/dev/zz ext4" > "${T}/parts"
assert_eq "two disks without partitions are not one disk" "1 ${OLD}" "$(EFI=/nowhere _upgrade) $(_state "${M}/yy" boot/porteux)"
_system 3 3
assert_eq "nobody can say which disk it is: nothing is taken for granted" "1 ${OLD_BASE} ${OLD}" "$(NO_LSBLK=1 _upgrade) $(_base) $(_state "${M}/zz1" boot/porteux)"
_system 3 3; mv "${M}/zz1" "${M}/my esp"; printf '%s\n' "/dev/zz1 ${M}/my\\040esp vfat rw 0 0" "/dev/zz2 ${M}/zz2 ext4 rw 0 0" > "${T}/mounts"
assert_eq "a space in the name of the directory" "0 ${NEW}" "$(_upgrade) $(_state "${M}/my esp" boot/porteux)"
assert_eq "…its rollback runs to the end" 0 "$(_rollback)"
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
assert_eq "BIOS and one FAT partition with everything on it: goes on" "0 ${NEW}" "$(EFI=/nowhere _upgrade) $(_state "${M}/zz2" boot/porteux)"
_not_mounted
assert_eq "told that there is none: goes on" 0 "$(_upgrade --no-esp)"
_system 3 3; rm "${T}/iso/boot/porteux/vmlinuz"
assert_eq "an ISO without a kernel" "1 ${OLD_BASE} ${OLD}" "$(_nothing)"
_system 3 3; echo "/dev/loop1: [2049]:12 (${M}/zz2/porteux/base/001-core-1.xzm)" > "${T}/loops"
assert_eq "the base is in use" "1 ${OLD_BASE} ${OLD}" "$(_nothing)"

_system 3 3 one; mv "${M}/zz2/boot" "${T}/away"; mkdir "${M}/zz2/boot"
assert_eq "no kernel anywhere: a new base alone would not start" "1 ${OLD_BASE}" "$(EFI=/nowhere _upgrade --no-esp) $(_base)"
_system 3 3; mv "${T}/iso/boot/porteux/initrd.zst" "${T}/iso/boot/porteux/initrd.new"
assert_eq "an initrd of another name: the boot config would go on loading the old one" "1 ${OLD_BASE} ${OLD}" "$(_nothing)"

# On FAT32 the changes are a filesystem in a file. aufs in the kernel of 2.9 refuses the top
# directory of an ext4, and such a system ends in a rescue shell (porteux#5)
printf '#!/bin/sh\ncase "$*" in *changes.dat) echo "${DAT:-}" ;; esac\n' > "${B}/blkid"; chmod +x "${B}/blkid"
_dat() { _system 3 "$2"; echo x > "${M}/zz2/porteux/changes.dat"; DAT="$1" _upgrade; }
assert_eq "to 2.x with an ext4 in changes.dat: refused, nothing has changed" "1 ${OLD_BASE}" "$(_dat ext4 2) $(_base)"
assert_eq "…and it says why" 1 "$(grep -c 'changes.dat' "${T}/out" || true)"
assert_eq "…also with the blkid of busybox, which prints a whole line" "1" "$(_dat 'x: LABEL="changes" UUID="1" TYPE="ext4"' 2)"
assert_eq "…to 3.0, and with an xfs: goes on" "0 0 0" "$(_dat ext4 3) $(_dat xfs 2) $(_dat '/mnt/ext4/x: TYPE="xfs"' 2)"

echo "=== The ISO from the release ==="
# _from_net <sha256 in the list of files, or null> — without --iso; the file comes from a curl stub, and what
# "mount" gives is the tree of the ISO
_from_net() {
    _system 3 3; echo "an iso" > "${T}/new.iso"
    printf '[{"name":"porteux-9-current-lxqt-1-x86_64.iso","digest":%s,"browser_download_url":"https://e.pl/v9/porteux-9-current-lxqt-1-x86_64.iso"}]' "$1" > "${T}/json"
    printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" != -o ] || exec cp "%s/new.iso" "$2"; shift; done\ncat "%s/json"\n' "${T}" "${T}" > "${B}/curl"
    # The directory it is to be mounted on becomes a link to the tree
    printf '#!/bin/sh\nfor last; do :; done\nrmdir "$last" && ln -s "%s/iso" "$last"\n' "${T}" > "${B}/mount"; printf '#!/bin/sh\nrm "$1"\n' > "${B}/umount"; chmod +x "${B}"/{curl,mount,umount}
    local rc=0
    PATH="${B}:${PATH}" MNT_DIR="${M}" PROC_MOUNTS="${T}/mounts" EFI_DIR="${T}/efi" bash "${SCRIPT_DIR}/scripts/porteux-update-modules.sh" --upgrade-base --base-dir "${M}/zz2/porteux/base" > "${T}/out" 2>&1 || rc=$?
    rm "${B}"/{curl,mount,umount}; echo "${rc} $(find "${M}/zz2/tmp" -name '*.iso' | wc -l | tr -d ' ')"
}
assert_eq "its checksum fits: installed, and the file is not left on the disk" "0 0 ${NEW_BASE}" "$(_from_net "\"sha256:$(echo "an iso" | sha256sum | cut -d' ' -f1)\"") $(_base)"
assert_eq "it does not: nothing is changed, and the next run downloads it anew" "1 0 ${OLD_BASE} ${OLD}" "$(_from_net "\"sha256:$(printf '%064d' 1)\"") $(_base) $(_state "${M}/zz1" boot/porteux)"
assert_eq "none is given: goes on" "0 0" "$(_from_net null)"

echo "=== Interrupted in the middle ==="
_system 3 3; printf '#!/bin/sh\ncase "$*" in *iso/boot/porteux/vmlinuz*zz1*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v cp)" > "${B}/cp"; chmod +x "${B}/cp"
assert_eq "the ESP cannot be written: it stops" 1 "$(_upgrade)"
rm "${B}/cp"
assert_eq "…its rollback runs to the end" 0 "$(_rollback)"
assert_eq "…and what it prints brings everything back" "${OLD_BASE} ${OLD} ${OLD}" "$(_base) $(_state "${M}/zz1" boot/porteux) $(_state "${M}/zz2" boot/porteux)"

_system 3 3; printf '#!/bin/sh\ncase "$1" in *base/001*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "${B}/mv"; chmod +x "${B}/mv"
assert_eq "the old base cannot be moved away: it stops" 1 "$(_upgrade)"
rm "${B}/mv"
assert_eq "…its rollback runs to the end" 0 "$(_rollback)"
assert_eq "…and the rollback does not remove what is still there" "${OLD_BASE} ${OLD}" "$(_base) $(_state "${M}/zz2" boot/porteux)"

_system 3 3; printf '#!/bin/sh\ncase "$1" in *base/000*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "${B}/mv"; chmod +x "${B}/mv"
assert_eq "…not even the first module" 1 "$(_upgrade)"
rm "${B}/mv"
assert_eq "…its rollback runs to the end" "0 ${OLD_BASE}" "$(_rollback) $(_base)"

# A connection that breaks: SSH takes the shell down with SIGHUP
_system 3 3; printf '#!/bin/sh\ncase "$1" in *base/002*) kill -HUP "$PPID"; sleep 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "${B}/mv"; chmod +x "${B}/mv"
rc=$(_upgrade); rm "${B}/mv"
assert_eq "cut off by a signal: it does not go on, and leaves the way back" "yes 0 ${OLD_BASE} ${OLD}" "$([[ "${rc}" != 0 ]] && echo yes) $(_rollback) $(_base) $(_state "${M}/zz1" boot/porteux)"
# The same release again: the new files have the names of the old ones
_system 3 3; rm "${T}/iso/porteux/base/"*; for n in 000-kernel-1 001-core-1 002-gui-1 002-xtra-1 003-lxqt-1; do echo new > "${T}/iso/porteux/base/${n}.xzm"; done
printf '#!/bin/sh\ncase "$1" in *base/001*) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "${B}/mv"; chmod +x "${B}/mv"
rc=$(_upgrade); rm "${B}/mv"
assert_eq "the same release, stopped half way: nothing old is removed" "1 0 ${OLD_BASE}" "${rc} $(_rollback) $(_base)"
_system 3 3; for n in 000-kernel-1 001-core-1 002-gui-1 002-xtra-1 003-lxqt-1; do echo new > "${T}/iso/porteux/base/${n}.xzm"; done
assert_eq "…and after a whole one the old files are back" "0 0 ${OLD_BASE}" "$(_upgrade) $(_rollback) $(_base)"
_system 3 3; _boot "${T}/iso" boot/syslinux new
assert_eq "an ISO with both kernel directories" "0 ${NEW}" "$(_upgrade) $(_state "${M}/zz1" boot/porteux)"

echo "=== NVMe: the disk of a partition is not its name without digits ==="
_system 3 3; _boot "${M}/yy1" boot/porteux old; printf '%s\n' "/dev/nvme0n1p1 ${M}/zz1 vfat rw 0 0" "/dev/nvme0n1p2 ${M}/zz2 ext4 rw 0 0" "/dev/nvme1n1p1 ${M}/yy1 vfat rw 0 0" > "${T}/mounts"; printf '%s\n' "/dev/nvme0n1p1 vfat" "/dev/nvme0n1p2 ext4" > "${T}/parts"
assert_eq "its own ESP, not the one on the other drive" "0 ${NEW} ${OLD}" "$(_upgrade) $(_state "${M}/zz1" boot/porteux) $(_state "${M}/yy1" boot/porteux)"

echo "=== Started with nohd: the partition of PorteuX is a link in /mnt ==="
_system 3 3; mkdir -p "${M}/live/mnt"; mv "${M}/zz2" "${M}/live/mnt/zz2"; ln -s "${M}/live/mnt/zz2" "${M}/zz2"; sed -i "s|${M}/zz2|${M}/live/mnt/zz2|" "${T}/mounts"
assert_eq "both copies, each once" "0 ${NEW} ${NEW} 2" "$(_upgrade) $(_state "${M}/zz1" boot/porteux) $(_state "${M}/zz2" boot/porteux) $(find "${M}/live/mnt/zz2/porteux/" -maxdepth 2 -path '*/.upgrade-backup-*/boot-*' | wc -l | tr -d ' ')"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
