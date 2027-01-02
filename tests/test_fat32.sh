#!/usr/bin/env bash
# tests/test_fat32.sh — PorteuX on a FAT32 partition: the changes live in a file
#
# FAT32 has no owners, permissions or links. The kernel says nothing to a chmod there, but
# refuses another owner, and the files of the ISO belong to uid 1000 (measured in a machine,
# 30.12.2026). Commands are stubbed, not installer functions.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 SCRIPT_DIR LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data" TMPDIR="${T}"
export LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0 NON_INTERACTIVE=1 MOUNTPOINT="${T}/mnt" CHECKPOINT_DIR="${T}/cp" CONFIG_FILE="${T}/conf"
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk iso bootloader persistence system hooks preset; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# --- A FAT32 partition at MOUNTPOINT, with whatever is mounted on top of it ---
FS=vfat                 # what the target is
MOUNTED="${T}/mounted"  # directories something is mounted at
_on_target() { [[ "$1" == "${MOUNTPOINT}" || "$1" == "${MOUNTPOINT}"/* ]] && [[ "$1/" != "${MOUNTPOINT}/porteux/changes/"* || -z "$(grep -x "${MOUNTPOINT}/porteux/changes" "${MOUNTED}")" ]]; }
stat() { if [[ "$*" == "-f -c %T "* ]]; then if _on_target "${*: -1}" && [[ "${FS}" == vfat ]]; then echo msdos; else echo ext2/ext3; fi; else command stat "$@"; fi; }
findmnt() { case "$*" in "-nro FSTYPE ${MOUNTPOINT}") echo "${FS}" ;; "-nro SOURCE ${MOUNTPOINT}") echo /dev/zz2 ;; *) return 1 ;; esac; }
mountpoint() { grep -qx "${*: -1}" "${MOUNTED}"; }
mount() { echo "mount $*" >> "${T}/did"; [[ -z "${NO_MOUNT:-}" ]] || return 32; if [[ "$1" != --* ]]; then echo "${*: -1}" >> "${MOUNTED}"; fi; }
umount() { echo "umount $*" >> "${T}/did"; sed -i "\|^${*: -1}\$|d" "${MOUNTED}"; }
# A file of the size asked for, without writing it
dd() {
    local a of="" n=0; for a in "$@"; do case "${a}" in of=*) of="${a#of=}" ;; count=*) n="${a#count=}" ;; esac; done
    echo "dd ${of#"${MOUNTPOINT}"/} ${n}" >> "${T}/did"; [[ -z "${NO_ROOM:-}" ]] || return 1; truncate -s "${n}M" "${of}"
}
mkfs.ext4() { echo "mkfs.ext4 ${*: -1}" | sed "s|${MOUNTPOINT}/||" >> "${T}/did"; }
mkfs.xfs() { echo "mkfs.xfs ${*: -1}" | sed "s|${MOUNTPOINT}/||" >> "${T}/did"; }
df() { printf 'Filesystem 1M-blocks Used Available Capacity Mounted\n/dev/zz2 %s 700 %s 5%% /\n' "${PART:-24000}" "${FREE:-23000}"; }
sync() { :; }; fsfreeze() { :; }; dialog_infobox() { :; }
_reset() { rm -rf "${MOUNTPOINT}" "${T}/cp"; mkdir -p "${MOUNTPOINT}/porteux" "${MOUNTPOINT}/boot/porteux" "${T}/cp"; echo "${MOUNTPOINT}" > "${MOUNTED}"; : > "${T}/did"; CHECKPOINT_DIR="${T}/cp"; FS=vfat; }
export FILESYSTEM=fat32 PERSISTENCE_MODE=changes BOOT_MODE=normal USERNAME=jan ROOT_PARTITION=/dev/zz2 ESP_PARTITION=/dev/zz1 TARGET_DISK=/dev/zz
C="${MOUNTPOINT}/porteux/changes"

echo "=== The ISO on FAT32 ==="
# The installation stopped here: the files of the ISO belong to uid 1000
_extract() { ( _reset; FS="$1"; mount() { if [[ "$*" == *loop* ]]; then mkdir -p "${*: -1}/porteux/base"; echo x > "${*: -1}/porteux/base/001.xzm"; fi; }
    umount() { rm -rf "${1:?}"/*; }; require_disk_not_live() { :; }; ISO_FILE="${T}/x.iso" ISO_FILENAME=x.iso; : > "${ISO_FILE}"
    cp() { echo "cp $1" >> "${T}/did"; command cp "$@" || return; if [[ "${FS}" == vfat && "$1" == -a ]]; then return 1; fi; }
    iso_extract >/dev/null 2>&1 && cat "${MOUNTPOINT}/porteux/base/001.xzm" || echo STOPPED ); echo "$(grep '^cp' "${T}/did")"; }
assert_eq "copied without owners, which FAT32 does not have" "x cp -rL" "$(_extract vfat | paste -sd' ')"
assert_eq "…on ext4 as before" "x cp -a" "$(_extract ext4 | paste -sd' ')"

echo "=== The file with the changes ==="
_setup() { ( for v in "$@"; do export "${v?}"; done; ( persistence_setup ) > "${T}/said" 2>&1 || echo STOPPED ); }
_reset; _setup PERSISTENCE_SIZE_MIB=1024
assert_eq "made with the size asked for, formatted and mounted where the folder is elsewhere" \
    "dd porteux/changes.dat 1024|mkfs.ext4 porteux/changes.dat|mount -t ext4 -o loop ${MOUNTPOINT}/porteux/changes.dat ${C}" "$(paste -sd'|' "${T}/did")"
assert_eq "…and marked inside" "1" "$(grep -c 'Mode: changes' "${C}/.persistence" || true)"
# aufs in the kernel of 2.9 refuses the top directory of an ext4, and the file is mounted by that
_reset; rm -r "${MOUNTPOINT}/boot/porteux"; mkdir "${MOUNTPOINT}/boot/syslinux"; _setup PERSISTENCE_SIZE_MIB=1024
assert_eq "PorteuX 2.x: xfs, it does not start from an ext4 in a file" "mkfs.xfs porteux/changes.dat|mount -t xfs -o loop ${MOUNTPOINT}/porteux/changes.dat ${C}" "$(tail -n +2 "${T}/did" | paste -sd'|')"
_small() { ( for v in "$@"; do export "${v?}"; done; PARTITION_SCHEME=auto; unset ROOT_PARTITION; lsblk() { echo $(( DISK_MIB * 1048576 )); }; ISO_URL=https://e.pl/porteux-3.0-x.iso; [[ -z "$(changes_file_problem)" ]] && echo fine || echo stops ); }
assert_eq "a disk too small for it: said before it is erased, --install and a preset show no screen for the size" "stops stops fine stops fine" \
    "$(_small DISK_MIB=3000 SWAP_TYPE=none) $(_small DISK_MIB=3072 SWAP_TYPE=none) $(_small DISK_MIB=4000 SWAP_TYPE=none) $(_small DISK_MIB=4000 SWAP_TYPE=partition SWAP_SIZE_MIB=2048) $(_small DISK_MIB=0 SWAP_TYPE=none)"
assert_eq "…--resume looks at the partition that is there" "stops" "$( ( _KEEP_DISK=1 PARTITION_SCHEME=auto; lsblk() { if [[ "${*: -1}" == /dev/zz2 ]]; then echo $(( 2000 * 1048576 )); else echo $(( 64000 * 1048576 )); fi; }; [[ -z "$(changes_file_problem)" ]] && echo fine || echo stops ) )"
_problem() { ( ISO_URL="https://e.pl/porteux-$1-current-lxqt-1-x86_64.iso"; for v in "${@:2}"; do export "${v?}"; done; command() { [[ "$*" != "-v mkfs.xfs" ]]; }; [[ -z "$(changes_file_problem)" ]] && echo fine || echo stops ); }
assert_eq "…without mkfs.xfs that is said before the disk is touched, and only when it matters" "stops fine fine fine" "$(_problem 2.9) $(_problem 3.0) $(_problem 2.9 FILESYSTEM=ext4) $(_problem 2.9 PERSISTENCE_MODE=none)"
assert_eq "…--resume goes by what is on the disk, the wizard may have found another ISO" "stops" "$( ( _reset; rm -r "${MOUNTPOINT}/boot/porteux"; mkdir -p "${MOUNTPOINT}/porteux/base"; export _KEEP_DISK=1; _problem 3.0 ) )"
_reset; _setup PERSISTENCE_SIZE_MIB=
assert_eq "no size in the config: a quarter of the partition, but never more than FAT32 takes" "dd porteux/changes.dat 4095" "$(grep dd "${T}/did")"
_reset; _setup PERSISTENCE_SIZE_MIB= PART=8000 FREE=7000
assert_eq "…of a smaller one" "dd porteux/changes.dat 2000" "$(grep dd "${T}/did")"
_reset; _setup PERSISTENCE_SIZE_MIB=4095 PART=4000 FREE=3200
assert_eq "more than fits next to the system: as much as fits, and it says so" "dd porteux/changes.dat 1952 1" "$(grep dd "${T}/did") $(grep -c 'gets 1952 MiB, not 4095' "${T}/said" || true)"
_reset; _setup PERSISTENCE_SIZE_MIB=100
assert_eq "less than a system needs: the least that works, not the most" "dd porteux/changes.dat 512 1" "$(grep dd "${T}/did") $(grep -c 'gets 512 MiB, not 100' "${T}/said" || true)"
_reset; _setup PERSISTENCE_SIZE_MIB=4095 PART=6000 FREE=5000 NVIDIA_MODULE=yes
assert_eq "the driver of NVIDIA lies there twice while it is unpacked: room for that too" "dd porteux/changes.dat 3352" "$(grep dd "${T}/did")"
_reset; _setup PERSISTENCE_SIZE_MIB=4095 PART=24000 FREE=1600
assert_eq "files of the user have come to the stick in between: as much as is free" "dd porteux/changes.dat 1536" "$(grep dd "${T}/did")"
_reset
assert_eq "…less than it needs: it stops" "STOPPED 0" "$(_setup PART=24000 FREE=500) $(grep -c '^dd' "${T}/did" || true)"
_reset
assert_eq "a partition too small for both: it stops, nothing is written" "STOPPED 0" "$(_setup PERSISTENCE_SIZE_MIB= PART=2300 FREE=1500) $(grep -c '^dd' "${T}/did" || true)"
_reset
assert_eq "a file that could not be written: it stops, later phases would fill the folder nobody reads" "STOPPED" "$(_setup PERSISTENCE_SIZE_MIB=600 NO_ROOM=1)"
_reset
assert_eq "…nor one that cannot be mounted" "STOPPED" "$(_setup PERSISTENCE_SIZE_MIB=600 NO_MOUNT=1)"
_reset; _setup PERSISTENCE_MODE=none
assert_eq "without persistence there is no file" "" "$(cat "${T}/did")"
_reset; FS=ext4 FILESYSTEM=ext4 _setup PERSISTENCE_SIZE_MIB=1024
assert_eq "on ext4 a folder, as before" " yes" "$(cat "${T}/did") $([[ -f "${C}/.persistence" ]] && echo yes)"
_reset; _setup PERSISTENCE_SIZE_MIB=600 FILESYSTEM=ext4
assert_eq "what is mounted counts, not what the config says (manual scheme)" "dd porteux/changes.dat 600" "$(grep dd "${T}/did" || true)"

echo "=== The boot parameter ==="
_cfg() { printf 'LABEL graphical\nAPPEND changes=EXIT:/porteux x=1\nLABEL fresh\nAPPEND baseonly norootcopy\nLABEL copy2ram\nAPPEND copy2ram\n' > "${T}/porteux.cfg"; ( FS="$1"; for v in "${@:2}"; do export "${v?}"; done; _rewrite_boot_config "${T}/porteux.cfg" >/dev/null 2>&1 ); grep APPEND "${T}/porteux.cfg" | paste -sd'|'; }
assert_eq "names the file, on every entry but the fresh one" "APPEND changes=/porteux/changes.dat login=jan x=1 noresume|APPEND baseonly norootcopy noresume|APPEND changes=/porteux/changes.dat login=jan copy2ram noresume" "$(_cfg vfat)"
assert_eq "…the folder on ext4" "APPEND changes=/porteux login=jan x=1 noresume|APPEND baseonly norootcopy noresume|APPEND changes=/porteux login=jan copy2ram noresume" "$(_cfg ext4 FILESYSTEM=ext4)"
assert_eq "…none without persistence" "APPEND login=jan x=1 noresume|APPEND baseonly norootcopy noresume|APPEND login=jan copy2ram noresume" "$(_cfg vfat PERSISTENCE_MODE=none)"

echo "=== Mounting it ==="
_mount() { ( _reset; : > "${MOUNTED}"; export _KEEP_DISK="${2:-0}"; blkid() { echo "$1" >/dev/null; echo "${BLK}"; }; BLK="$1"
    swapon() { :; }; fsck.fat() { echo "fsck.fat $*" >> "${T}/did"; return 1; }; _keep_mounts_here() { :; }
    findmnt() { return 127; }; same_device() { [[ "$1" == "$2" ]]; }; PROC_MOUNTS="${T}/mounts0"; printf '%s\n' "/dev/zz1 /mnt/zz1 vfat rw 0 0" ${ELSEWHERE:+"/dev/zz2 ${ELSEWHERE} vfat rw 0 0"} > "${PROC_MOUNTS}"
    umount() { echo "umount $*" >> "${T}/did"; if [[ -n "${BUSY:-}" ]]; then return 1; fi; }
    ( mount_filesystems ) >/dev/null 2>&1 || echo STOPPED; grep -v '/boot/efi' "${T}/did" | sed "s|${MOUNTPOINT}|M|" | paste -sd'|' ); }
assert_eq "nobody but root sees what is on it: there is a config with password hashes" "mount -o umask=077 /dev/zz2 M" "$(_mount vfat)"
assert_eq "…ext4 as before" "mount /dev/zz2 M" "$(_mount ext4)"
assert_eq "--resume checks it first: after a power cut it can turn read-only in the middle" "fsck.fat -a /dev/zz2|mount -o umask=077 /dev/zz2 M" "$(_mount vfat 1)"
assert_eq "a PorteuX medium has mounted it open to everybody, and a second mount would be like that too" "umount /mnt/my disk|fsck.fat -a /dev/zz2|mount -o umask=077 /dev/zz2 M" "$(ELSEWHERE='/mnt/my\040disk' _mount vfat 1)"
assert_eq "…somebody uses it there: it stops" "STOPPED|umount /mnt/zz2" "$(ELSEWHERE=/mnt/zz2 BUSY=1 _mount vfat 1 | paste -sd'|')"
assert_eq "it was not mounted, and the user went on: it stops, or all would go to the live system" "STOPPED" "$( ( _reset; : > "${MOUNTED}"; blkid() { echo ext4; }; try() { :; }; _keep_mounts_here() { :; }; mount_filesystems >/dev/null 2>&1 ) || echo STOPPED)"
# _by_hand <owner and mode> — the manual scheme, the root mounted already
_by_hand() { ( _reset; MODE_NOW="$1"; PROC_MOUNTS=/dev/null; stat() { if [[ "$1" == -c ]]; then echo "${MODE_NOW}"; else echo msdos; fi; }; blkid() { echo vfat; }; same_device() { :; }; swapon() { :; }; _keep_mounts_here() { :; }; findmnt() { return 1; }
    mount_filesystems >/dev/null 2>&1; grep -v '/boot/efi' "${T}/did" | sed "s|${MOUNTPOINT}|M|" | paste -sd'|' ) || true; }
assert_eq "mounted by hand and open to everybody: mounted again, only for root" "umount M|mount -o umask=077 /dev/zz2 M" "$(_by_hand "0 755")"
assert_eq "…as it should be: left alone" "" "$(_by_hand "0 700")"
_reset; mkdir -p "${C}"; echo "${C}" >> "${MOUNTED}"; printf '%s\n' "/dev/zz2 ${MOUNTPOINT} vfat rw 0 0" "/dev/loop0 ${C} ext4 rw 0 0" > "${T}/mounts"; : > "${T}/did"
PROC_MOUNTS="${T}/mounts" unmount_filesystems >/dev/null 2>&1
assert_eq "at the end the file is closed before the partition, and not lazily" "umount ${C}|umount ${MOUNTPOINT}" "$(paste -sd'|' "${T}/did")"

echo "=== --resume ==="
# _valid <filesystem> [VAR=value] — is the checkpoint of the phase good?
_valid() { ( _reset; FS="$1"; touch "${T}/cp/persistence"; echo x > "${MOUNTPOINT}/porteux/changes.dat"; for v in "${@:2}"; do export "${v?}"; done
    if checkpoint_validate persistence >/dev/null 2>&1; then echo good; else echo again; fi; cat "${T}/did" ) | paste -sd' '; }
# An ext4 somebody has put there could have etc -> /etc in it, and root would write into the live system
assert_eq "a file that is there already is never mounted: it is made anew" "again" "$(_valid vfat)"
assert_eq "…a folder on ext4 is kept, and without persistence there is nothing to make" "good good" "$(_valid ext4) $(_valid vfat PERSISTENCE_MODE=none)"
# _left <filesystem> <checkpoints> — what is still taken as done. Before the first phase: that one
# asks for a network only when something has to be downloaded.
_left() { ( _reset; FS="$1"; shift; for c in "$@"; do touch "${T}/cp/${c}"; done; same_device() { :; }; SWAP_TYPE=none ISO_URL=; checkpoint_validate() { case "$1" in persistence) ! target_on_fat ;; esac; }
    _validate_and_clean_checkpoints >/dev/null 2>&1; command ls "${T}/cp" | paste -sd' ' ); }
assert_eq "a new file is empty, so what was written into the old one is done again" "bootloader disks iso_extract" "$(_left vfat disks iso_extract bootloader persistence optional_modules system_config users umpc_quirks)"
assert_eq "…also when the checkpoint of the file itself is lost" "bootloader disks iso_extract" "$(_left vfat disks iso_extract bootloader system_config users)"
assert_eq "…on ext4 nothing is forgotten" "disks iso_extract persistence system_config users" "$(_left ext4 disks iso_extract persistence system_config users)"
# _found <fstype> — a root owned by somebody else, as FAT32 shows it when it is mounted so
_found() { ( d="${T}/f"; rm -rf "${d}"; mkdir -p "${d}${CHECKPOINT_DIR_SUFFIX}"; touch "${d}${CHECKPOINT_DIR_SUFFIX}/disks"; echo "TARGET_DISK='/dev/zz'" > "${d}${CONFIG_ON_TARGET}"
    stat() { echo "$([[ "${KIND}" == vfat ]] && echo msdos || echo ext2/ext3)"; }; KIND="$1"
    lsblk() { if [[ "$*" == "-lnpo PATH,FSTYPE" ]]; then echo "/dev/zz2 ${KIND}"; fi; }; get_uuid() { echo U; }
    with_installed_root() { local rc=0; "${@:3}" "${d}" || rc=$?; return "${rc}"; }; journal_knows_more() { return 1; }; findmnt() { return 1; }
    if [[ -n "${2:-}" ]]; then eval "$(declare -f _is_resumable | sed "s/-O \"\${$2}\"/-e \/not-ours/")"; fi
    _scan_filesystems >/dev/null 2>&1 || true; echo "${_RESUME_CANDIDATES[*]:-none}" ); }
assert_eq "an interrupted installation on FAT32 is found" "/dev/zz2 vfat" "$(_found vfat)"
assert_eq "…also mounted by a PorteuX medium, where all files belong to uid 1000" "/dev/zz2 vfat|/dev/zz2 vfat" "$(_found vfat dir)|$(_found vfat conf)"
assert_eq "…on ext4 the owner still counts, of the checkpoints and of the config" "/dev/zz2 ext4|none|none" "$(_found ext4)|$(_found ext4 dir)|$(_found ext4 conf)"
# _take <NON_INTERACTIVE> <answer> [fstype] — what is done with the one that was found
_take() { ( NON_INTERACTIVE="$1"; answer="$2"; _RESUME_CANDIDATES=("/dev/zz2 ${3:-vfat}"); RESUME_FOUND_PARTITION=""; dialog_yesno() { echo asked >> "${T}/did"; [[ "${answer}" == yes ]]; }; : > "${T}/did"
    get_uuid() { echo U; }; with_installed_root() { :; }; _take_candidate >/dev/null 2>&1 || true; echo "${RESUME_FOUND_PARTITION:-none} $(cat "${T}/did")" ); }
assert_eq "FAT32 does not say who has written the config, so that is asked" "/dev/zz2 asked|none asked" "$(_take 0 yes)|$(_take 0 no)"
assert_eq "…and without anybody to ask it is not taken" "none " "$(_take 1 yes)"
assert_eq "…on ext4 the owner has answered" "/dev/zz2 " "$(_take 1 no ext4)"
assert_eq "blkid says vfat, the installer fat32" "fat32 fat32 ext4 btrfs" "$( ( RESUME_FOUND_FSTYPE=vfat SWAP_TYPE=none; resume_keep_layout; echo "${FILESYSTEM}" ) ) $(for f in vfat ext3 btrfs; do filesystem_name "$f"; done | paste -sd' ')"
# _copied — the working set of --resume, taken from a FAT32 where all belongs to uid 1000
_copied() { ( d="${T}/f"; rm -rf "${d}"; mkdir -p "${d}${CHECKPOINT_DIR_SUFFIX}"; touch "${d}${CHECKPOINT_DIR_SUFFIX}/disks"; stat() { echo msdos; }; chown() { echo "chown $*"; }; _copy_resume_data U "${d}" 2>/dev/null | sed "s|${CHECKPOINT_DIR}|CP|" ); }
assert_eq "the checkpoints become ours, or they do not get back to the disk" "chown -R $(id -u):$(id -g) CP" "$(_copied)"
_reset; assert_eq "…when that fails, --resume stops: they would be lost at the end" "STOPPED" "$( ( MODE=resume; cp() { return 1; }; checkpoint_migrate_to_target >/dev/null 2>&1 ) || echo STOPPED)"
# _adopts <owner and mode> — checkpoints on a FAT32 that is mounted at MOUNTPOINT already
_adopts() { ( _reset; mkdir -p "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"; touch "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/iso_extract"; NOW="$1"; stat() { if [[ "$1" == -c ]]; then echo "${NOW}"; else echo msdos; fi; }; same_device() { :; }
    ( if _adopt_mounted_progress; then echo yes; else echo no; fi ) 2>/dev/null || echo STOPPED ); }
assert_eq "progress of an earlier attempt: taken when this installer has mounted it. Somebody else has: it stops, going on would format it" "yes STOPPED" "$(_adopts "0 700") $(_adopts "1000 777")"
# The file is on the disk being installed, but it is ours: not a sign of a live system
mkdir -p "${T}/sys/block/loop0/loop"; echo "${MOUNTPOINT}/porteux/changes.dat" > "${T}/sys/block/loop0/loop/backing_file"
_live() { ( whole_disk_of() { echo /dev/zz; }; same_device() { [[ "$1" == "$2" ]]; }; if SYSFS="${T}/sys" PROC_MOUNTS="${T}/mounts" _live_system_on /dev/zz; then echo live; else echo no; fi ); }
assert_eq "our own open file does not make it the disk of the live system" "no" "$(_live)"
echo "/mnt/zz2/porteux/changes.dat" > "${T}/sys/block/loop0/loop/backing_file"; echo "/dev/zz2 /mnt/zz2 vfat rw 0 0" > "${T}/mounts"
assert_eq "…that of a running system does" "live" "$(_live)"

echo "=== The wizard ==="
source "${TUI_DIR}/persistence_config.sh"; source "${TUI_DIR}/filesystem_select.sh"
# _screen <MiB of the disk> <answers...>
_screen() { ( disk_mib="$1"; shift; : > "${T}/answers"; if [[ $# -gt 0 ]]; then printf '%s\n' "$@" > "${T}/answers"; fi; : > "${T}/asked"; unset ROOT_PARTITION; PARTITION_SCHEME=auto SWAP_TYPE=none
    lsblk() { echo $(( disk_mib * 1048576 )); }; dialog_radiolist() { echo "${MODE_CHOSEN:-changes}"; }; dialog_msgbox() { echo complaint >> "${T}/asked"; }
    # Ten questions and it is a loop: "cancel", so the test ends
    dialog_inputbox() { echo "offered $3" >> "${T}/asked"; if [[ $(wc -l < "${T}/asked") -gt 10 ]]; then return 1; fi; if [[ ! -s "${T}/answers" ]]; then echo "$3"; else head -1 "${T}/answers"; sed -i 1d "${T}/answers"; fi; }
    screen_persistence_config >/dev/null 2>&1; echo "${PERSISTENCE_SIZE_MIB:-none} $(paste -sd, "${T}/asked")" ); }
unset PERSISTENCE_SIZE_MIB
assert_eq "a 32 GB stick: the most a FAT32 file can have" "4095 offered 4095" "$(_screen 30000 | tr -s '\n')"
assert_eq "an 8 GB stick: a quarter of the partition" "1761 offered 1761" "$(_screen 7632 | tr -s '\n')"
assert_eq "asked until it fits" "3000 offered 4095,complaint,offered 5000,complaint,offered 3G,complaint,offered 100" "$(_screen 30000 5000 3G 100 3000)"
assert_eq "ext4: no question" "none " "$(FILESYSTEM=ext4 _screen 30000)"
assert_eq "no persistence: no question" "none " "$(MODE_CHOSEN=none _screen 30000)"
# _resumed — the wizard of --resume, which has found a FAT32 and asks for the rest
_resumed() { ( RESUME_FOUND_PARTITION=/dev/zz2 RESUME_FOUND_FSTYPE=vfat PARTITION_SCHEME=auto; unset FILESYSTEM; same_device() { :; }; whole_disk_of() { echo /dev/zz; }; dialog_radiolist() { shift; echo "$(( $# / 3 ))" > "${T}/items"; echo "$1"; }; screen_filesystem_select >/dev/null 2>&1; echo "${FILESYSTEM} $(cat "${T}/items")" ); }
assert_eq "--resume without a config: only what is on the disk is offered, so the screens after it ask the right things" "fat32 1" "$(_resumed)"
assert_eq "manual partitioning, a FAT32 partition: accepted under the name the installer knows" "fat32" "$( ( unset FILESYSTEM; PARTITION_SCHEME=manual; lsblk() { echo vfat; }; screen_filesystem_select >/dev/null 2>&1; echo "${FILESYSTEM}" ) )"
_accepts() { ( for v in "$@"; do export "${v?}"; done; out=$(validate_config 2>/dev/null || true); grep -c PERSISTENCE_SIZE_MIB <<< "${out}" || true ); }
assert_eq "accepted sizes: none given, 512, 4095" "0 0 0" "$(_accepts PERSISTENCE_SIZE_MIB=) $(_accepts PERSISTENCE_SIZE_MIB=512) $(_accepts PERSISTENCE_SIZE_MIB=4095)"
assert_eq "…refused: 4096 (one byte too many), 100, 0" "1 1 1" "$(_accepts PERSISTENCE_SIZE_MIB=4096) $(_accepts PERSISTENCE_SIZE_MIB=100) $(_accepts PERSISTENCE_SIZE_MIB=0)"
assert_eq "…left over from another filesystem: no matter" "0" "$(_accepts PERSISTENCE_SIZE_MIB=9000 FILESYSTEM=ext4)"

source "${TUI_DIR}/summary.sh"
_summary() { ( unset ROOT_PARTITION; PARTITION_SCHEME=auto SWAP_TYPE=none; for v in "$@"; do export "${v?}"; done; validate_config() { :; }; lsblk() { echo $(( 7632 * 1048576 )); }; dialog_msgbox() { printf '%b' "$2" > "${T}/summary"; }; dialog_inputbox() { return 1; }; screen_summary >/dev/null 2>&1 || true; grep -c 'no permissions' "${T}/summary" || true; sed -n 's/.*Persistence: *//p' "${T}/summary" ) | paste -sd' '; }
assert_eq "the summary: the size, also when a preset has none, and that FAT32 protects nothing" "1 changes (one file of 1761 MiB)|1 changes (one file of 600 MiB)|0 changes" \
    "$(_summary PERSISTENCE_SIZE_MIB=)|$(_summary PERSISTENCE_SIZE_MIB=600)|$(_summary FILESYSTEM=ext4)"

echo "=== The partition ==="
# Windows gives a letter only to partitions of its own kinds
_plan() { ( FILESYSTEM="$1"; SWAP_TYPE=none; is_efi() { [[ "$2" == efi ]]; }; eval "is_efi() { [[ $2 == efi ]]; }"; disk_plan_auto >/dev/null 2>&1; printf '%s\n' "${DISK_STDIN[@]}" | grep -v 'start=1MiB\|label' | grep -o 'type=[^,]*' ); }
assert_eq "Windows can see it" "type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7 type=c" "$(_plan fat32 efi) $(_plan fat32 bios)"
assert_eq "…a Linux filesystem as before" "type=${GPT_TYPE_LINUX} type=83" "$(_plan ext4 efi) $(_plan ext4 bios)"
assert_eq "…also next to another system" "type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7" "$( ( unset ROOT_PARTITION; disk_plan_dualboot >/dev/null 2>&1; printf '%s\n' "${DISK_STDIN[@]}" | grep -o 'type=[^,]*' ) )"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
