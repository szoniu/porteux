#!/usr/bin/env bash
# disk.sh — Two-phase disk operations (plan -> execute), UUID persistence
# Uses sfdisk (util-linux) for atomic GPT partitioning
source "${LIB_DIR}/protection.sh"

# Action queue for two-phase disk operations
declare -ga DISK_ACTIONS=()
declare -ga DISK_STDIN=()
# Set for an action that must not be skipped when it fails: the next one would cut off data
declare -ga DISK_CRITICAL=()

# --- Phase 1: Planning ---

# Dual-boot root created in free space: 1 = its device is still to be found
# after sfdisk, and the partitions that were on the disk right before.
_DUALBOOT_RESOLVE_ROOT=0
_DUALBOOT_PARTS_BEFORE=""

# disk_plan_reset — Clear the action queue
disk_plan_reset() {
    DISK_ACTIONS=()
    DISK_STDIN=()
    DISK_CRITICAL=()
    _DUALBOOT_RESOLVE_ROOT=0
    _DUALBOOT_PARTS_BEFORE=""
}

# disk_plan_add — Add an action to the queue (no stdin)
# Usage: disk_plan_add "description" command [args...]
disk_plan_add() {
    local desc="$1"
    shift
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("")
}

# disk_plan_add_stdin — Add an action with stdin data
# Usage: disk_plan_add_stdin "description" "stdin_data" command [args...]
disk_plan_add_stdin() {
    local desc="$1" stdin="$2"
    shift 2
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("${stdin}")
}

# disk_plan_show — Display planned actions
disk_plan_show() {
    local i
    einfo "Planned disk operations:"
    for (( i = 0; i < ${#DISK_ACTIONS[@]}; i++ )); do
        local desc="${DISK_ACTIONS[$i]%%|||*}"
        einfo "  $((i + 1)). ${desc}"
        if [[ -n "${DISK_STDIN[$i]:-}" ]]; then
            elog "    stdin script: ${DISK_STDIN[$i]}"
        fi
    done
}

# _partition_table_of <disk> — dos or gpt
_partition_table_of() {
    sfdisk --dump "$1" 2>/dev/null | awk '$1 == "label:" { print $2; exit }' || true
}

# _root_partition_type <gpt|dos> — Windows shows only partitions of its own kinds, and to be
# read there as well is what FAT32 is taken for
_root_partition_type() {
    if [[ "${FILESYSTEM:-ext4}" == "fat32" ]]; then
        if [[ "$1" == "dos" ]]; then echo "c"; else echo "${GPT_TYPE_WINDOWS_DATA}"; fi
    else
        if [[ "$1" == "dos" ]]; then echo "83"; else echo "${GPT_TYPE_LINUX}"; fi
    fi
}

# disk_plan_auto — Generate auto-partitioning plan using sfdisk
disk_plan_auto() {
    local disk="${TARGET_DISK}"
    local fs="${FILESYSTEM:-ext4}"
    local swap_type="${SWAP_TYPE:-none}"
    local swap_size="${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}"

    disk_plan_reset

    # Build sfdisk script — single atomic operation for all partitions.
    # In BIOS mode the boot loader lies in the sectors after the first one, and GPT has its
    # table there. The same partitions then, in an MS-DOS table; it has no names.
    local sfdisk_script table="GPT" type_esp="${GPT_TYPE_EFI}, name=ESP" type_swap="${GPT_TYPE_SWAP}, name=swap" type_root
    type_root="$(_root_partition_type gpt), name=linux"
    if ! is_efi; then
        table="MS-DOS" type_esp="ef, bootable" type_swap="82" type_root="$(_root_partition_type dos)"
    fi
    if [[ "${table}" == "GPT" ]]; then sfdisk_script="label: gpt"$'\n'; else sfdisk_script="label: dos"$'\n'; fi
    sfdisk_script+="start=1MiB, size=${ESP_SIZE_MIB}MiB, type=${type_esp}"$'\n'

    if [[ "${swap_type}" == "partition" ]]; then
        sfdisk_script+="size=${swap_size}MiB, type=${type_swap}"$'\n'
    fi

    # Root partition — no size= means remaining space (up to 2 TiB in an MS-DOS table)
    sfdisk_script+="type=${type_root}"$'\n'

    disk_plan_add_stdin "Create ${table} partition table and partitions on ${disk}" \
        "${sfdisk_script}" \
        sfdisk --force --no-reread "${disk}"

    # Determine partition device names
    local part_prefix="${disk}"
    # Handle NVMe and other numbered device names
    if [[ "${disk}" =~ [0-9]$ ]]; then
        part_prefix="${disk}p"
    fi

    local part_num=1
    ESP_PARTITION="${part_prefix}${part_num}"
    disk_plan_add "Format ESP as FAT32" \
        mkfs.vfat -F 32 -n EFI "${ESP_PARTITION}"
    (( part_num++ ))

    if [[ "${swap_type}" == "partition" ]]; then
        SWAP_PARTITION="${part_prefix}${part_num}"
        disk_plan_add "Format swap partition" \
            mkswap -L swap "${SWAP_PARTITION}"
        (( part_num++ ))
    else
        # Don't leak a stale swap device from a previous plan/resume into config.
        SWAP_PARTITION=""
    fi

    ROOT_PARTITION="${part_prefix}${part_num}"
    case "${fs}" in
        ext4)
            disk_plan_add "Format root as ext4" \
                mkfs.ext4 -L porteux "${ROOT_PARTITION}"
            ;;
        btrfs)
            disk_plan_add "Format root as btrfs" \
                mkfs.btrfs -f -L porteux "${ROOT_PARTITION}"
            ;;
        xfs)
            disk_plan_add "Format root as XFS" \
                mkfs.xfs -f -L porteux "${ROOT_PARTITION}"
            ;;
        fat32)
            disk_plan_add "Format root as FAT32" \
                mkfs.vfat -F 32 -n PORTEUX "${ROOT_PARTITION}"
            ;;
    esac

    export ESP_PARTITION ROOT_PARTITION SWAP_PARTITION

    einfo "Auto-partition plan generated for ${disk}"
}

# --- Shrink helpers ---

# disk_get_free_space_mib — Size of the largest single free area, in MiB
# Returns 0 if there is none or on error.
#
# Not the total: sfdisk --append uses one area, so two 8 GiB holes are no place
# for a 10 GiB system.
disk_get_free_space_mib() {
    local disk="$1"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_FREE_SPACE_MIB:-0}"
        return 0
    fi

    local sectors sector_size largest=0
    sector_size=$(blockdev --getss "${disk}" 2>/dev/null) || sector_size=512

    while IFS= read -r line; do
        local s
        s=$(echo "${line}" | awk 'NF>=3 && $3 ~ /^[0-9]+$/ {print $3}') || true
        if [[ -n "${s}" ]] && (( s > largest )); then largest=${s}; fi
    done < <(sfdisk --list-free "${disk}" 2>/dev/null)

    echo $(( largest * sector_size / 1024 / 1024 ))
}

# disk_get_partition_size_mib — Get partition size in MiB
disk_get_partition_size_mib() {
    local part="$1"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_PART_SIZE_MIB:-0}"
        return 0
    fi

    local bytes
    bytes=$(lsblk -bno SIZE "${part}" 2>/dev/null | head -1) || bytes=0
    echo $(( bytes / 1024 / 1024 ))
}

# disk_get_partition_used_mib — Get used space on partition in MiB
# Supports ntfs, ext4, btrfs. Returns 0 on error or unsupported.
disk_get_partition_used_mib() {
    local part="$1" fstype="$2"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_PART_USED_MIB:-0}"
        return 0
    fi

    case "${fstype}" in
        ntfs)
            local info
            info=$(ntfsresize --info --force --no-action "${part}" 2>/dev/null) || { echo 0; return 0; }
            local bytes
            bytes=$(echo "${info}" | sed -n 's/.*resize at \([0-9]*\) bytes.*/\1/p' | head -1) || true
            if [[ -n "${bytes}" ]]; then
                echo $(( bytes / 1024 / 1024 ))
            else
                echo 0
            fi
            ;;
        ext4)
            local dump
            dump=$(dumpe2fs -h "${part}" 2>/dev/null) || { echo 0; return 0; }
            local block_count free_blocks block_size
            block_count=$(echo "${dump}" | sed -n 's/^Block count:[[:space:]]*//p' | head -1) || true
            free_blocks=$(echo "${dump}" | sed -n 's/^Free blocks:[[:space:]]*//p' | head -1) || true
            block_size=$(echo "${dump}" | sed -n 's/^Block size:[[:space:]]*//p' | head -1) || true
            if [[ -n "${block_count}" && -n "${free_blocks}" && -n "${block_size}" ]]; then
                echo $(( (block_count - free_blocks) * block_size / 1024 / 1024 ))
            else
                echo 0
            fi
            ;;
        btrfs)
            local tmpdir
            tmpdir=$(mktemp -d) || { echo 0; return 0; }
            if mount_untouched "${part}" btrfs "${tmpdir}"; then
                local used_bytes
                used_bytes=$(btrfs filesystem usage -b "${tmpdir}" 2>/dev/null \
                    | sed -n 's/^[[:space:]]*Used:[[:space:]]*//p' | head -1) || true
                release_untouched "${tmpdir}" || true
                rmdir "${tmpdir}" 2>/dev/null || true
                if [[ -n "${used_bytes}" ]]; then
                    echo $(( used_bytes / 1024 / 1024 ))
                else
                    echo 0
                fi
            else
                rmdir "${tmpdir}" 2>/dev/null || true
                echo 0
            fi
            ;;
        *)
            echo 0
            ;;
    esac
}

# disk_can_shrink_fstype — Check if filesystem type can be shrunk
# Returns 0 (true) for ntfs/ext4/btrfs, 1 (false) otherwise
disk_can_shrink_fstype() {
    local fstype="$1"
    case "${fstype}" in
        ntfs|ext4|btrfs) return 0 ;;
        *) return 1 ;;
    esac
}

# _is_bitlocker <partition> — Read from its header: an old blkid has no name for it, and one
# on a removable disk can look like NTFS
_is_bitlocker() {
    local sig
    [[ -r "$1" ]] || return 1
    # A drive that does not answer would hold up the whole look at the hardware
    sig=$(timeout 3 dd if="$1" bs=1 skip=3 count=8 2>/dev/null | tr -d '\0') || return 1
    [[ "${sig}" == "-FVE-FS-" ]]
}

# _partition_number <device> <disk> — Its number in the partition table of this disk; 1 when it
# is none of its partitions. An open container (vg-root2) and a RAID (/dev/md2) end in a digit
# too, and lie on the disk as well.
_partition_number() {
    local part disk
    part=$(readlink -f "$1" 2>/dev/null) || return 1
    disk=$(readlink -f "$2" 2>/dev/null) || return 1
    if [[ "${disk}" =~ [0-9]$ ]]; then disk+="p"; fi
    [[ "${part}" == "${disk}"* && "${part#"${disk}"}" =~ ^[1-9][0-9]*$ ]] || return 1
    echo "${part#"${disk}"}"
}

# disk_plan_shrink — Add shrink actions to DISK_ACTIONS[]
# Requires: SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
# 1 when it must not be done, the reason in _SHRINK_REFUSED
disk_plan_shrink() {
    local part="${SHRINK_PARTITION}"
    local fstype="${SHRINK_PARTITION_FSTYPE:-}"
    local new_size="${SHRINK_NEW_SIZE_MIB}"
    local disk="${TARGET_DISK}"
    local i first=${#DISK_ACTIONS[@]}

    # Anything else would resize the wrong entry of the table: that of the number its name ends in
    local part_num
    if ! part_num=$(_partition_number "${part}" "${disk}"); then
        _SHRINK_REFUSED="it is not a partition of ${disk}"
        return 1
    fi

    if _is_bitlocker "${part}"; then
        _SHRINK_REFUSED="it is a BitLocker-encrypted volume, which no Linux tool can resize. Shrink it from Windows instead"
        return 1
    fi

    # The wizard does not offer less, but the size can come from a file somebody has edited
    local used_mib margin=1024
    used_mib=$(disk_get_partition_used_mib "${part}" "${fstype}")
    if [[ "${used_mib}" =~ ^[0-9]+$ && "${used_mib}" -gt 0 ]] && (( new_size < used_mib + margin )); then
        _SHRINK_REFUSED="the requested ${new_size} MiB is below the used space ${used_mib} MiB + ${margin} MiB safety margin"
        return 1
    fi

    einfo "Planning shrink: ${part} (${fstype}) -> ${new_size} MiB"

    # The size is read back after every resize. The next action cuts the entry in the table, so
    # a filesystem that is still bigger, whatever the program has said, would lose its end.
    # shellcheck disable=SC2016  # expanded by the bash that runs the action
    local read_back='[ -n "${size}" ] && [ "${size}" -gt 0 ] || { echo "cannot read back the size of ${part}" >&2; exit 1; }
size=$(( (size + 1048575) / 1048576 ))
[ "${size}" -le "${new}" ] || { echo "${part} still has ${size} MiB, not ${new} MiB" >&2; exit 1; }'

    case "${fstype}" in
        ntfs)
            # In bytes: M is a million here. 1 MiB less than the partition, which has a copy of the
            # boot sector behind the filesystem.
            local ntfs_size=$(( (new_size - 1) * 1048576 ))
            # A trial first: against the real layout, and it changes nothing when it says no
            disk_plan_add "Validate NTFS shrink on ${part} (dry-run)" \
                ntfsresize --no-action --force --size "${ntfs_size}" "${part}"
            # shellcheck disable=SC2016
            disk_plan_add "Shrink NTFS filesystem on ${part}" \
                bash -c 'set -eu; part="$1" new=$(( $2 - 1 ))
ntfsresize --force --size "$3" "${part}"
size=$(LC_ALL=C ntfsresize --info --force --no-action "${part}" 2>/dev/null | sed -n "s/.*urrent volume size: *\([0-9]*\) bytes.*/\1/p" | head -1)
'"${read_back}" _ "${part}" "${new_size}" "${ntfs_size}"
            ;;
        ext4)
            # 1 means "errors corrected", as after a power cut in the middle of this, and 2
            # that besides a reboot is advised, which is for a mounted one
            # shellcheck disable=SC2016
            disk_plan_add "Check ext4 filesystem on ${part}" \
                bash -c 'rc=0; e2fsck -f -y "$1" || rc=$?; [ "${rc}" -le 2 ]' _ "${part}"
            # shellcheck disable=SC2016
            disk_plan_add "Shrink ext4 filesystem on ${part}" \
                bash -c 'set -eu; part="$1" new="$2"
resize2fs "${part}" "${new}M"
count=$(LC_ALL=C dumpe2fs -h "${part}" 2>/dev/null | sed -n "s/^Block count: *\([0-9]*\).*/\1/p" | head -1)
block=$(LC_ALL=C dumpe2fs -h "${part}" 2>/dev/null | sed -n "s/^Block size: *\([0-9]*\).*/\1/p" | head -1)
size=$(( ${count:-0} * ${block:-0} ))
'"${read_back}" _ "${part}" "${new_size}"
            ;;
        btrfs)
            # A size alone is for the first device of a btrfs, and on two disks that can be the
            # other one: its end would be freed and the end of this partition cut off.
            # shellcheck disable=SC2016
            disk_plan_add "Shrink btrfs filesystem on ${part}" \
                bash -c 'set -eu; part=$(readlink -f "$1") new="$2"
tmp=$(mktemp -d /tmp/porteux-shrink-XXXXXX)
mount "${part}" "${tmp}" || { rmdir "${tmp}"; exit 1; }
device() { LC_ALL=C btrfs filesystem show --raw "${tmp}" 2>/dev/null | sed -n "s|^[[:space:]]*devid[[:space:]]*\([0-9]*\)[[:space:]]*size[[:space:]]*\([0-9]*\).*path ${part}\$|\\$1|p" | head -1; }
id=$(device 1); rc=1; size=""
if [ -n "${id}" ]; then
    rc=0; btrfs filesystem resize "${id}:${new}M" "${tmp}" || rc=$?
    size=$(device 2)
else
    echo "btrfs does not say which of its devices ${part} is" >&2
fi
umount "${tmp}"; rmdir "${tmp}"
[ "${rc}" -eq 0 ] || exit "${rc}"
'"${read_back}" _ "${part}" "${new_size}"
            ;;
        *)
            # Its entry in the table would be cut, and what is in it would not be smaller
            _SHRINK_REFUSED="the filesystem to shrink has to be ntfs, ext4 or btrfs, not '${fstype}'"
            return 1
            ;;
    esac

    # Resize partition table entry
    disk_plan_add_stdin "Resize partition table entry ${part_num} on ${disk}" \
        ",${new_size}MiB"$'\n' \
        sfdisk --force --no-reread -N "${part_num}" "${disk}"
    for (( i = first; i < ${#DISK_ACTIONS[@]}; i++ )); do DISK_CRITICAL[i]=1; done

    # Reading the table again is not planned here: disk_execute_plan does it after every
    # sfdisk. partprobe ends with an error when something on the disk is in use, as a mounted
    # ESP is, and that is no reason to stop.
}

# _disk_plan_dualboot_root — queue mkfs for ROOT_PARTITION
_disk_plan_dualboot_root() {
    case "${FILESYSTEM:-ext4}" in
        ext4)  disk_plan_add "Format root as ext4"  mkfs.ext4 -L porteux "${ROOT_PARTITION}" ;;
        btrfs) disk_plan_add "Format root as btrfs" mkfs.btrfs -f -L porteux "${ROOT_PARTITION}" ;;
        xfs)   disk_plan_add "Format root as XFS"   mkfs.xfs -f -L porteux "${ROOT_PARTITION}" ;;
        fat32) disk_plan_add "Format root as FAT32" mkfs.vfat -F 32 -n PORTEUX "${ROOT_PARTITION}" ;;
    esac
}

# swap_partition_is_made — Does this scheme end with a swap partition?
#
# Dual-boot adds the root and nothing else. An installation continued by --resume can
# have one already.
swap_partition_is_made() {
    [[ "${PARTITION_SCHEME:-auto}" != "dual-boot" ]] || resuming_in_wizard
}

# disk_plan_dualboot — Generate dual-boot partitioning plan
disk_plan_dualboot() {
    local disk="${TARGET_DISK}"

    disk_plan_reset

    # Checked before anything is planned: mkfs comes after the table has changed
    case "${FILESYSTEM:-ext4}" in
        ext4|btrfs|xfs|fat32) ;;
        *) die "Unsupported FILESYSTEM '${FILESYSTEM}' — nothing has been changed on ${disk}" ;;
    esac

    # Shrink existing partition first if requested
    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        disk_plan_shrink || die "Refusing to shrink ${SHRINK_PARTITION}: ${_SHRINK_REFUSED}. Nothing has been changed"
    fi

    # ESP is reused, never formatted
    einfo "Reusing existing ESP: ${ESP_PARTITION}"

    if [[ -z "${ROOT_PARTITION:-}" ]]; then
        # The NUMBER of the new partition cannot be known yet and must not be
        # guessed: sfdisk --append takes the first free one. With partitions 1,
        # 2, 4 it creates 3, while "how many there are + 1" and "the last one on
        # the list" both say 4 — somebody else's data. So nothing that formats is
        # planned here; disk_execute_plan finds the partition once it exists.
        # An MS-DOS table has no names, and sfdisk turns a type of GPT into 0 there: "Empty",
        # free space to Windows and to other installers.
        local entry
        if [[ "$(_partition_table_of "${disk}")" == "dos" ]]; then entry="type=$(_root_partition_type dos)"
        else entry="type=$(_root_partition_type gpt), name=linux"; fi
        disk_plan_add_stdin "Create root partition in free space" \
            "${entry}"$'\n' \
            sfdisk --append --force --no-reread "${disk}"
        _DUALBOOT_RESOLVE_ROOT=1
        einfo "The new partition will be formatted as ${FILESYSTEM:-ext4} once sfdisk has created it"
    else
        _disk_plan_dualboot_root
    fi

    einfo "Dual-boot plan generated"
}

# --- Phase 2: Execution ---

# _live_system_on — Does the running system read its files from disk $1?
#
# Its modules lie in loop devices, and the files behind those on the disk itself or in an
# ISO there (from=). With changes= the writable layer is a folder on the disk, also when
# the modules were copied to RAM.
_live_system_on() {
    local f file="" dev mnt
    local -a files=()
    for f in "${SYSFS:-/sys}"/block/loop*/loop/backing_file; do
        [[ -f "${f}" ]] || continue
        read -r file < "${f}" || true
        # The ISO that the installer itself has downloaded and mounted, and its file for the changes
        if [[ "${file}" == "${MOUNTPOINT}"/tmp/* || "${file}" == "${MOUNTPOINT}/${PORTEUX_CHANGES_FILE}" ]]; then continue; fi
        files+=("${file}")
    done
    for f in "${SYSFS:-/sys}"/fs/aufs/si_*/br[0-9]*; do
        [[ -f "${f}" ]] || continue
        read -r file < "${f}" || true
        files+=("${file%=*}")
    done
    if [[ ${#files[@]} -eq 0 ]]; then return 1; fi
    while read -r dev mnt _; do
        [[ "${dev}" == /dev/* && "${mnt}" != "/" ]] || continue
        for file in "${files[@]}"; do
            [[ "${file}" == "${mnt}"/* ]] || continue
            # By the disk, not by the name: /dev/mapper, /dev/disk/by-id
            if same_device "$(whole_disk_of "${dev}")" "$1"; then return 0; fi
        done
    done < "${PROC_MOUNTS:-/proc/mounts}"
    return 1
}

# require_disk_not_live — Stop before writing to the disk this system runs from
#
# A PorteuX medium that finds PorteuX on a disk starts that one, not itself.
require_disk_not_live() {
    if ! _live_system_on "$1"; then return 0; fi
    die "This system runs from $1: the medium has found the PorteuX that is there and started it instead of its own. Nothing was changed. Restart the medium and choose 'Copy To RAM' (or add copy2ram to the boot line), then run the installer again."
}

# cleanup_target_disk — Unmount all partitions on target disk and deactivate swap
# Required before repartitioning (existing partitions may block sfdisk)
cleanup_target_disk() {
    local disk="${TARGET_DISK}"

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would cleanup ${disk}"
        return 0
    fi
    require_disk_not_live "${disk}"

    einfo "Cleaning up ${disk} (unmounting partitions, deactivating swap)..."

    # Deactivate any swap partitions on this disk
    local swap_part
    while IFS= read -r swap_part; do
        [[ -z "${swap_part}" ]] && continue
        swapoff "${swap_part}" 2>/dev/null && einfo "Deactivated swap: ${swap_part}" || true
    done < <(awk -v disk="${disk}" 'NR>1 && $1 ~ "^"disk"[p]?[0-9]" {print $1}' /proc/swaps 2>/dev/null)

    # Unmount all partitions on this disk (reverse order for nested mounts)
    local -a mounts
    readarray -t mounts < <(awk -v disk="${disk}" '$1 ~ "^"disk"[p]?[0-9]" {print $2}' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null | sort -r)

    local mnt dir
    for mnt in "${mounts[@]}"; do
        [[ -z "${mnt}" ]] && continue
        printf -v dir '%b' "${mnt//\\/\\0}"    # a space is written as \040
        # Not lazily: a disk that is still in use gets a new partition table all the same,
        # and mkfs fails after that
        if umount "${dir}" 2>/dev/null; then
            einfo "Unmounted: ${dir}"
        elif m="${mnt}" awk '$2 == ENVIRON["m"] { found = 1 } END { exit !found }' "${PROC_MOUNTS:-/proc/mounts}"; then
            die "${mnt} on ${disk} is in use and cannot be unmounted. Nothing was erased. Close what uses it, or restart the medium with 'Copy To RAM', then run the installer again."
        fi
    done

    # Close LUKS containers backed by this disk
    if command -v cryptsetup &>/dev/null && [[ -b /dev/mapper/cryptroot ]]; then
        local backing
        backing=$(cryptsetup status cryptroot 2>/dev/null | awk '/device:/ {print $2}') || true
        if [[ "${backing}" == "${disk}"* ]]; then
            ewarn "Closing LUKS on cryptroot"
            cryptsetup close cryptroot 2>/dev/null || true
        fi
    fi

    einfo "Cleanup of ${disk} complete"
}

# release_mountpoint — Unmount whatever an earlier attempt left at MOUNTPOINT
#
# It can come from another disk than the one chosen now. mount_filesystems takes
# a mounted root as done, so the new system would be written to the old one
# (porteux#7).
release_mountpoint() {
    if [[ "${DRY_RUN:-0}" == "1" ]] || ! mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then return 0; fi
    ewarn "Unmounting $(_mounted_root_device), left at ${MOUNTPOINT} by an earlier attempt"
    unmount_filesystems
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        die "${MOUNTPOINT} cannot be unmounted — nothing was changed"
    fi
}

# _mounted_root_device — what is mounted at MOUNTPOINT (without the [/@] of btrfs)
_mounted_root_device() {
    local source
    if command -v findmnt &>/dev/null; then
        source=$(findmnt -nro SOURCE "${MOUNTPOINT}" 2>/dev/null | tail -1) || source=""
    else
        # A small live system may not have it, and "" would mean "not our root"
        source=$(awk -v mp="${MOUNTPOINT}" '$2 == mp { d = $1 } END { print d }' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null) || source=""
    fi
    printf '%s' "${source%%\[*}"
}

# wait_for_block_device — wait until a device node actually exists
#
# udev creates nodes asynchronously after partprobe, so "the partition table is
# written" and "the device node is usable" are two different moments. Returns 0
# as soon as the node is there, non-zero if it never shows up within `timeout`
# seconds (default 10) — so the caller can abort instead of formatting a path
# that does not exist.
#
# udevadm is not on every live medium; the [[ -b ]] loop works without it, which
# is why the settle call is tolerant and doubles as the delay when present.
wait_for_block_device() {
    local dev="$1"
    local timeout="${2:-10}"
    local waited=0

    [[ -z "${dev}" ]] && return 0

    while (( waited < timeout )); do
        [[ -b "${dev}" ]] && return 0
        # settle first (it returns as soon as the queue drains), re-check, and
        # only then spend a second. Using settle AS the delay looked tidier but
        # made the timeout meaningless: with an empty udev queue it returns
        # instantly, so the whole loop burned through in microseconds and the
        # helper degenerated into the very race it exists to remove.
        udevadm settle --timeout=1 >/dev/null 2>&1 || true
        [[ -b "${dev}" ]] && return 0
        sleep 1
        (( waited++ )) || true
    done

    [[ -b "${dev}" ]]
}

# _kernel_sees_table — Do the kernel's partitions match the table on the disk?
# SYSFS_BLOCK is overridable for tests.
_kernel_sees_table() {
    local sys="${SYSFS_BLOCK:-/sys/class/block}" dump part start size k_start k_size line
    local factor=1 seen=0 re='^(/[^ ]+) *: *start= *([0-9]+), *size= *([0-9]+)'
    dump=$(sfdisk --dump "$(readlink -f "${TARGET_DISK}")" 2>/dev/null) || return 1    # the kernel knows no links

    while IFS= read -r line; do
        # sysfs counts in 512-byte units, sfdisk in sectors of the disk
        if [[ "${line}" =~ ^sector-size:\ *([0-9]+) ]]; then factor=$(( BASH_REMATCH[1] / 512 )); fi
        [[ "${line}" =~ ${re} ]] || continue
        part="${BASH_REMATCH[1]##*/}" start="${BASH_REMATCH[2]}" size="${BASH_REMATCH[3]}"
        seen=1
        read -r k_start 2>/dev/null < "${sys}/${part}/start" || return 1
        read -r k_size 2>/dev/null < "${sys}/${part}/size" || return 1
        # MBR extended partition: the kernel shows only its first sectors. Nothing in it can be shrunk.
        if [[ "${line}" =~ type=\ *0?(5|f|F|85)(,|$) ]]; then
            [[ "/dev/${part}" != "$(readlink -f "${SHRINK_PARTITION:-/}")" ]] || return 1
            k_size=$(( size * factor ))
        fi
        [[ "${k_start}" -eq $(( start * factor )) && "${k_size}" -eq $(( size * factor )) ]] || return 1
    done <<< "${dump}"
    [[ ${seen} -eq 1 ]]
}

# _reread_partition_table — make the kernel pick up a freshly written table
_reread_partition_table() {
    # As a whole it is refused while any partition is in use, partx updates them one by one
    partprobe "${TARGET_DISK}" 2>/dev/null || \
        blockdev --rereadpt "${TARGET_DISK}" 2>/dev/null || \
        partx --update "${TARGET_DISK}" 2>/dev/null || \
        ewarn "The kernel has not read the new partition table of ${TARGET_DISK}: something on it is in use"
}

# _disk_list_partitions — partitions in the table on disk $1, one node per line
#
# Read from the disk itself, not from the kernel (lsblk): udev re-reads the table
# whenever sfdisk closes the disk, and for a moment the kernel has no partitions
# at all. A list taken then would make somebody else's partition look new.
_disk_list_partitions() {
    sfdisk --dump "$1" 2>/dev/null | awk -v disk="$1" 'index($1, disk) == 1 { print $1 }'
}

# _disk_resolve_appended_root — find the partition `sfdisk --append` created
#
# Compares the disk with the list taken right before the append and demands
# exactly one new partition. A wrong answer here means mkfs on somebody else's
# data, so anything else aborts before the first formatting command.
_disk_resolve_appended_root() {
    local after part
    local -a created=()

    after="$(_disk_list_partitions "${TARGET_DISK}")" \
        || die "Cannot read the partition table of ${TARGET_DISK} — refusing to format anything"
    while IFS= read -r part; do
        [[ -z "${part}" ]] && continue
        [[ $'\n'"${_DUALBOOT_PARTS_BEFORE}"$'\n' == *$'\n'"${part}"$'\n'* ]] || created+=("${part}")
    done <<< "${after}"

    if [[ ${#created[@]} -ne 1 ]]; then
        eerror "Expected exactly one new partition on ${TARGET_DISK}, found ${#created[@]}"
        eerror "  before: ${_DUALBOOT_PARTS_BEFORE//$'\n'/ }"
        eerror "  after:  ${after//$'\n'/ }"
        die "Cannot tell which partition was just created on ${TARGET_DISK} — refusing to format anything"
    fi

    ROOT_PARTITION="${created[0]}"
    export ROOT_PARTITION
    # Let udev finish with the new table, or the node can vanish again under mkfs
    udevadm settle --timeout=10 >/dev/null 2>&1 || true
    wait_for_block_device "${ROOT_PARTITION}" \
        || die "New partition ${ROOT_PARTITION} did not appear — refusing to format anything"

    einfo "New root partition: ${ROOT_PARTITION}"
}

# _wait_for_planned_partitions — block until every partition in the plan exists
#
# A function of its own so tests can run it: inside disk_execute_plan it only
# runs under DRY_RUN=0, next to a real sfdisk and mkfs.
_wait_for_planned_partitions() {
    local _part
    for _part in "${ESP_PARTITION:-}" "${BOOT_PARTITION:-}" "${ROOT_PARTITION:-}" \
                 "${SWAP_PARTITION:-}"; do
        [[ -z "${_part}" ]] && continue
        wait_for_block_device "${_part}" && continue
        die "Partition ${_part} did not appear after partprobe — the kernel has not picked up the new partition table. The next step would operate on a device that does not exist."
    done
}

# _sfdisk_ahead — does the plan write the partition table again from action $1 on?
_sfdisk_ahead() {
    local j
    for (( j = $1; j < ${#DISK_ACTIONS[@]}; j++ )); do
        if [[ "${DISK_ACTIONS[j]#*|||}" == *sfdisk* ]]; then return 0; fi
    done
    return 1
}

# disk_execute_plan — Execute all planned disk operations
disk_execute_plan() {
    # In the manual scheme the user may have mounted the root already; if it is
    # the wrong one, mount_filesystems says so.
    if [[ "${PARTITION_SCHEME:-auto}" != "manual" ]]; then release_mountpoint; fi

    if [[ ${#DISK_ACTIONS[@]} -eq 0 ]]; then
        # Generate plan based on scheme
        case "${PARTITION_SCHEME:-auto}" in
            auto)      disk_plan_auto ;;
            dual-boot) disk_plan_dualboot ;;
            manual)
                einfo "Manual partitioning — no automated plan"
                return 0
                ;;
        esac
    fi

    # The filesystem is found under the name the kernel has for it, the entry to cut by its number
    # in the table on the disk. After a change made while the disk was in use these can be two places.
    # Before anything is unmounted.
    if [[ "${DRY_RUN:-0}" != "1" && "${PARTITION_SCHEME:-auto}" == "dual-boot" && -n "${SHRINK_PARTITION:-}" ]] && ! _kernel_sees_table; then
        die "The kernel still uses an older partition table of ${TARGET_DISK} than the one on the disk, so ${SHRINK_PARTITION} may be another place. Nothing has been changed. Reboot the live medium and start again."
    fi

    # Clean up any leftover mounts from previous installation attempts
    cleanup_target_disk

    disk_plan_show

    local i
    for (( i = 0; i < ${#DISK_ACTIONS[@]}; i++ )); do
        local entry="${DISK_ACTIONS[$i]}"
        local desc="${entry%%|||*}"
        local cmd="${entry#*|||}"
        local stdin_data="${DISK_STDIN[$i]:-}"

        einfo "[$((i + 1))/${#DISK_ACTIONS[@]}] ${desc}"

        # What is on the disk right before the append
        if [[ "${DRY_RUN}" != "1" && "${_DUALBOOT_RESOLVE_ROOT}" == "1" && "${cmd}" == *"sfdisk --append"* ]]; then
            _DUALBOOT_PARTS_BEFORE="$(_disk_list_partitions "${TARGET_DISK}")" \
                || die "Cannot read the partition table of ${TARGET_DISK} — refusing to change it"
            # 1 MiB of slack: aligning the start can cost that much of the space
            # the shrink wizard has just freed.
            local free_mib
            free_mib=$(disk_get_free_space_mib "${TARGET_DISK}")
            if (( free_mib + 1 < PORTEUX_MIN_SIZE_MIB )); then
                die "The largest free area on ${TARGET_DISK} has ${free_mib} MiB, PorteuX needs ${PORTEUX_MIN_SIZE_MIB} MiB — no partition has been created"
            fi
        fi

        local critical="${DISK_CRITICAL[$i]:-0}"
        if [[ -n "${stdin_data}" ]]; then
            TRY_NO_CONTINUE="${critical}" try "${desc}" bash -c "printf '%s' $(printf '%q' "${stdin_data}") | ${cmd}"
        else
            TRY_NO_CONTINUE="${critical}" try "${desc}" bash -c "${cmd}"
        fi

        # The race is HERE, not after the loop: sfdisk writes the table and the
        # very next action (mkfs, luksFormat) opens a node udev may not have
        # created yet — both are entries in this same DISK_ACTIONS list.
        if [[ "${DRY_RUN}" != "1" && "${cmd}" == *sfdisk* ]]; then
            _reread_partition_table
            # Only after the LAST table write: when a partition is shrunk
            # first, the one appended next does not exist yet.
            if ! _sfdisk_ahead "$(( i + 1 ))"; then
                # The new root partition exists now: find it and queue what
                # formats it — this same loop runs those actions next.
                if [[ "${_DUALBOOT_RESOLVE_ROOT}" == "1" ]]; then
                    _disk_resolve_appended_root
                    _DUALBOOT_RESOLVE_ROOT=0
                    _disk_plan_dualboot_root
                fi
                _wait_for_planned_partitions
            fi
        fi
    done

    # Ensure kernel recognizes new partitions
    if [[ "${DRY_RUN}" != "1" ]]; then
        _reread_partition_table
        _wait_for_planned_partitions
    fi

    # mount asks udev what is on a partition (util-linux 2.42), and right after mkfs udev does not know
    if [[ "${DRY_RUN:-0}" != "1" ]]; then udevadm settle --timeout=10 >/dev/null 2>&1 || true; fi

    einfo "All disk operations completed"
}

# --- Mount/unmount ---

# 1 = the target was mounted by this process, so its exit trap may unmount it
_TARGET_MOUNTED=0

# _keep_mounts_here [r] — What is mounted below the target stays out of other namespaces
#
# systemd shares all mounts, and every service with a namespace of its own (udev,
# NetworkManager and some twenty more) gets a copy. The copies of /dev and /sys were
# never taken down there, and the LUKS container stayed open after the installation
# (void#56, seen with the installer of Slackware on a live medium of Fedora 45). Before
# anything is mounted below.
_keep_mounts_here() {
    # Others have a copy of an ESP that is there already. Cut off now, they would keep it for ever.
    # Taken down first it goes from there too, and mount_filesystems mounts it again.
    if [[ "${1:-}" == "r" && "$(findmnt -n -o PROPAGATION "${MOUNTPOINT}" 2>/dev/null || true)" == *shared* ]]; then
        umount "${MOUNTPOINT}/boot/efi" 2>/dev/null || true
    fi
    mount "--make-${1:-}private" "${MOUNTPOINT}" 2>/dev/null || ewarn "Other programs of the live medium can keep the disk busy"
}

# _prepare_fat_root — Before a FAT32 root is mounted
#
# FAT32 has no owners or permissions of its own, only those of the mount, and a second mount
# gets the options of the first. A PorteuX medium mounts every partition it finds, for uid
# 1000 and open to all: so would be the config with the password hashes, and cp -a of the
# checkpoints fails there.
_prepare_fat_root() {
    local dev mnt
    local -a mounts=()
    # Not by findmnt, which a small live system may not have: "not found" would be "not mounted"
    while read -r dev mnt _; do
        [[ "${dev}" == /dev/* ]] && same_device "${dev}" "${ROOT_PARTITION}" || continue
        printf -v mnt '%b' "${mnt//\\/\\0}"    # a space is written as \040
        mounts=("${mnt}" "${mounts[@]+"${mounts[@]}"}")
    done < "${PROC_MOUNTS:-/proc/mounts}"
    for mnt in "${mounts[@]+"${mounts[@]}"}"; do
        if umount "${mnt}" 2>/dev/null; then continue; fi
        require_disk_not_live "$(whole_disk_of "${ROOT_PARTITION}")"
        die "${ROOT_PARTITION} is in use at ${mnt} and cannot be unmounted. Close what uses it, then run the installer again."
    done
    # There is no journal: after a power cut in the middle of writing the kernel finds an
    # error sooner or later and turns the partition read-only. It is our own unfinished
    # installation, so what was half written may be thrown away.
    if [[ "${_KEEP_DISK:-0}" == "1" ]] && command -v fsck.fat >/dev/null; then
        fsck.fat -a "${ROOT_PARTITION}" >> "${LOG_FILE}" 2>&1 || einfo "${ROOT_PARTITION} was checked, see ${LOG_FILE}"
    fi
}

# mount_filesystems — Mount root and ESP
mount_filesystems() {
    einfo "Mounting filesystems..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would mount filesystems"
        return 0
    fi

    mkdir -p "${MOUNTPOINT}"

    # Everything below takes a mounted root as done, so it has to be OUR root
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null && \
       ! same_device "$(_mounted_root_device)" "${ROOT_PARTITION:-}"; then
        die "${MOUNTPOINT} holds '$(_mounted_root_device)', not ${ROOT_PARTITION:-the root partition}. Unmount it and start again."
    fi
    # From here on the exit trap may unmount it
    _TARGET_MOUNTED=1

    # Mounted by hand for the manual scheme, and open to everybody
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null && ! only_for_root "${MOUNTPOINT}"; then
        umount "${MOUNTPOINT}/boot/efi" 2>/dev/null || true
        umount "${MOUNTPOINT}" 2>/dev/null || die "${MOUNTPOINT} is in use, and it is mounted so that everybody can read the passwords which are written there. Unmount it and start again."
    fi

    # btrfs included: no subvolumes on purpose. PorteuX's initrd mounts every
    # partition without subvol= and looks for /porteux/porteux.cfg at the top
    # level, so data inside a @ subvolume would install fine and never boot.
    # Mounted by somebody else, with what is below it
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then _keep_mounts_here r; fi
    # Each mount is skipped when it is there already: --resume gets here twice.
    if ! mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        local -a opts=()
        case "$(fstype_on "${ROOT_PARTITION}" "${FILESYSTEM:-}")" in
            vfat|fat32) _prepare_fat_root; opts=(-o umask=077) ;;
        esac
        try "Mounting root filesystem" mount "${opts[@]}" "${ROOT_PARTITION}" "${MOUNTPOINT}"
        # What fsck.fat has saved of files cut off by a power cut. Ours: the partition was
        # empty when this installation began, see _refuse_used_root for the manual scheme.
        if [[ ${#opts[@]} -gt 0 && "${_KEEP_DISK:-0}" == "1" ]]; then rm -f "${MOUNTPOINT}"/FSCK[0-9][0-9][0-9][0-9].REC; fi
        # "Continue" after an error, and everything would be written into the live system
        mountpoint -q "${MOUNTPOINT}" 2>/dev/null || die "${ROOT_PARTITION} is not mounted, so there is nowhere to install to."
        _keep_mounts_here
    fi

    # Mount ESP
    local esp_mount="${MOUNTPOINT}/boot/efi"
    mkdir -p "${esp_mount}"
    if ! mountpoint -q "${esp_mount}" 2>/dev/null; then
        try "Mounting ESP" mount "${ESP_PARTITION}" "${esp_mount}"
    fi

    # Activate swap if partition
    if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]]; then
        if ! swapon --show=NAME --noheadings 2>/dev/null | grep -xF -- "${SWAP_PARTITION}" >/dev/null; then
            try "Activating swap" swapon "${SWAP_PARTITION}"
        fi
    fi

    einfo "Filesystems mounted at ${MOUNTPOINT}"
}

# unmount_filesystems — Unmount everything in reverse order
unmount_filesystems() {
    einfo "Unmounting filesystems..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would unmount filesystems"
        return 0
    fi

    # Deactivate swap
    if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]]; then
        swapoff "${SWAP_PARTITION}" 2>/dev/null || true
    fi

    # Unmount in reverse order — find all mounts under MOUNTPOINT
    local -a mounts
    readarray -t mounts < <(awk -v mp="${MOUNTPOINT}" '$2 == mp || $2 ~ "^"mp"/" {print $2}' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null | sort -r)

    # Lazily only what is in use: the file with the changes has to be closed before the FAT32
    # partition it lies on, and "unmounted" has to mean that everything is written
    local mnt
    for mnt in "${mounts[@]}"; do
        if umount "${mnt}" 2>/dev/null; then continue; fi
        ewarn "${mnt} is still in use, so it is only detached: wait for the disk before it is taken out"
        umount -l "${mnt}" 2>/dev/null || true
    done

    _TARGET_MOUNTED=0
    einfo "Filesystems unmounted"
}

# get_uuid — Get UUID of a partition
# Only a bare UUID counts: the blkid of busybox ignores the options and prints a line
# with the device name in it, which is different after every reboot.
get_uuid() {
    local uuid
    uuid=$(blkid -s UUID -o value "$1" 2>/dev/null) || return 1
    [[ "${uuid}" =~ ^[A-Za-z0-9-]+$ ]] || return 1
    printf '%s\n' "${uuid}"
}

# get_partuuid — Get PARTUUID of a partition
get_partuuid() {
    local partition="$1"
    blkid -s PARTUUID -o value "${partition}" 2>/dev/null
}
