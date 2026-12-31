#!/usr/bin/env bash
# persistence.sh — PorteuX persistence configuration (changes= parameter)
source "${LIB_DIR}/protection.sh"

# persistence_setup — Configure persistence on the target
# PorteuX uses AUFS overlays with the changes= boot parameter:
#   changes=/porteux  — persist changes (folder mode): PorteuX creates a "changes"
#                       subdir inside /porteux and stores the overlay there,
#                       writing continuously so changes survive reboots/crashes.
#                       (NOT changes=EXIT:/porteux — that's the live-USB mode that
#                       buffers in RAM and only saves at clean shutdown.)
#   changes=/porteux/changes.dat — the same on FAT32, where a folder cannot hold them:
#                       PorteuX mounts the filesystem in the file at every start.
#   (no changes= parameter) — immutable mode (changes lost on reboot)
persistence_setup() {
    local target="${MOUNTPOINT:?MOUNTPOINT not set}"

    einfo "Configuring persistence..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would configure persistence: ${PERSISTENCE_MODE:-changes}"
        return 0
    fi

    case "${PERSISTENCE_MODE:-changes}" in
        changes)
            _setup_persistent_changes "${target}"
            ;;
        none)
            einfo "Immutable mode — no persistence configured"
            einfo "Changes will be lost on reboot"
            ;;
        *)
            ewarn "Unknown persistence mode: ${PERSISTENCE_MODE}"
            ewarn "Defaulting to changes (persistent)"
            _setup_persistent_changes "${target}"
            ;;
    esac

    einfo "Persistence configuration complete"
}

# changes_file_size_ok <MiB> <largest> — Can the file with the changes have this size?
changes_file_size_ok() {
    [[ "$1" =~ ^[1-9][0-9]{0,3}$ ]] && (( $1 >= CHANGES_FILE_MIN_MIB && $1 <= $2 ))
}

# changes_file_reserve — MiB that have to stay free next to the file
changes_file_reserve() {
    if [[ "${NVIDIA_MODULE:-no}" == "yes" ]]; then echo $(( CHANGES_FILE_RESERVE_MIB + CHANGES_FILE_NVIDIA_MIB )); else echo "${CHANGES_FILE_RESERVE_MIB}"; fi
}

# root_size_mib — How much a FAT32 on the data partition holds, or is going to hold. Nothing:
# not known.
#
# Always a little less than df says once it is there. A disk of 3 GiB passed the first phase
# by its size, was erased, and turned out 7 MiB too small: the tables of FAT32 and the
# alignment of the partitions take some.
root_size_mib() {
    local size
    if [[ "${PARTITION_SCHEME:-auto}" == "auto" && "${_KEEP_DISK:-0}" != "1" ]] && ! resuming_in_wizard; then
        # The whole disk is divided anew, whatever ROOT_PARTITION says from the last time
        size=$(disk_get_partition_size_mib "${TARGET_DISK:-}")
        if (( size == 0 )); then return 0; fi
        size=$(( size - ESP_SIZE_MIB ))
        if [[ "${SWAP_TYPE:-}" == "partition" ]]; then size=$(( size - ${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}} )); fi
        size=$(( size - size / 100 - 4 ))
        echo "$(( size > 0 ? size : 0 ))"
        return 0
    fi
    if [[ -n "${ROOT_PARTITION:-}" ]]; then
        size=$(disk_get_partition_size_mib "${ROOT_PARTITION}")
    elif [[ -n "${SHRINK_PARTITION:-}" ]]; then
        size=$(disk_get_partition_size_mib "${SHRINK_PARTITION}")
        size=$(( size - ${SHRINK_NEW_SIZE_MIB:-0} ))
    else
        size=$(disk_get_free_space_mib "${TARGET_DISK:-}")
    fi
    if (( size > 0 )); then echo "$(( size - size / 100 ))"; fi
}

# changes_file_limit <MiB of the partition> — The largest file that leaves room for the system
changes_file_limit() {
    local max=$(( $1 - $(changes_file_reserve) ))
    if (( max > CHANGES_FILE_MAX_MIB )); then max=${CHANGES_FILE_MAX_MIB}; fi
    echo "${max}"
}

# changes_file_default <MiB of the partition> — A quarter of it, within the limits. The rest
# is for the files of the user, or they would not have chosen FAT32.
changes_file_default() {
    local size=$(( $1 / 4 )) max
    max=$(changes_file_limit "$1")
    if (( size < CHANGES_FILE_MIN_MIB )); then size=${CHANGES_FILE_MIN_MIB}; fi
    if (( size > max )); then size=${max}; fi
    echo "${size}"
}

# _changes_file_too_small <MiB of the partition> — What to say when the file does not fit
_changes_file_too_small() {
    echo "With FAT32 PorteuX needs a data partition of at least $(( CHANGES_FILE_MIN_MIB + $(changes_file_reserve) )) MiB, and this one has $1 MiB. Take a larger one, or another filesystem than FAT32."
}

# changes_file_problem — Why there could be no file for the changes, or PorteuX would not
# start from it. Nothing: all is well. Asked before the disk is touched, so by the name of the
# ISO and the size that the partition is going to have.
changes_file_problem() {
    [[ "${FILESYSTEM:-}" == "fat32" && "${PERSISTENCE_MODE:-changes}" == "changes" ]] || return 0
    local part
    part=$(root_size_mib)
    if [[ -n "${part}" ]] && (( $(changes_file_limit "${part}") < CHANGES_FILE_MIN_MIB )); then
        _changes_file_too_small "${part}"
    elif ! command -v mkfs.xfs >/dev/null && { [[ "$(basename "${ISO_URL:-}")" =~ ^porteux-[0-2]\. ]] ||
         { [[ "${_KEEP_DISK:-0}" == "1" && -d "${MOUNTPOINT}/porteux/base" ]] && [[ "$(_changes_file_fstype)" == "xfs" ]]; }; }; then
        echo "On FAT32 PorteuX 2.x needs its changes in an xfs, and this live system has no mkfs.xfs. Install xfsprogs, take an ISO of PorteuX 3.0, or another filesystem than FAT32."
    fi
}

# _changes_file_fstype — The filesystem in the file: ext4, and xfs for PorteuX 2.x
#
# The file is mounted by its top directory, and aufs in the kernel of 2.9 refuses the one of
# an ext4 ("on a remote filesystem", 7.3.1). A directory below it would do, but that is not
# up to us. xfs passes there and is built into the kernels of 2.7 to 3.0.
_changes_file_fstype() {
    if [[ -d "${MOUNTPOINT}/boot/porteux" ]]; then echo ext4; else echo xfs; fi
}

# _make_changes_file — The file with the changes, for a system on FAT32 (porteux#5)
#
# Mounted where the folder is on other filesystems, so that the phases which write there
# need not know about it. FAT32 knows no holes in a file, so all of it is written, zeros
# included.
_make_changes_file() {
    local target="$1" part free size wanted max fstype
    local file="${target}/${PORTEUX_CHANGES_FILE}" dir="${target}/${PORTEUX_CHANGES_DIR}"

    part=$(df -Pm "${target}" 2>/dev/null | awk 'NR == 2 { print $2 }') || part=""
    [[ "${part}" =~ ^[0-9]+$ ]] || die "The size of ${ROOT_PARTITION:-the partition} cannot be read, so the file for the changes was not made"
    max=$(changes_file_limit "${part}")
    if (( max < CHANGES_FILE_MIN_MIB )); then
        die "$(_changes_file_too_small "${part}")"
    fi
    # One from an interrupted run may be only half there. The phases that have written into
    # it run again, see _validate_and_clean_checkpoints.
    if mountpoint -q "${dir}" 2>/dev/null; then umount "${dir}" || die "${dir} is in use and cannot be unmounted"; fi
    rm -f "${file}"
    # Files of the user can be there already: it is a stick, and --resume may come days later
    free=$(df -Pm "${target}" 2>/dev/null | awk 'NR == 2 { print $4 }') || free=""
    if [[ "${free}" =~ ^[0-9]+$ ]] && (( free - 64 < max )); then max=$(( free - 64 )); fi
    if (( max < CHANGES_FILE_MIN_MIB )); then
        die "Only ${free} MiB are free on ${ROOT_PARTITION:-the partition}, and the file for the changes needs at least ${CHANGES_FILE_MIN_MIB}. Move your files away from there and run ./install.sh --resume"
    fi

    wanted="${PERSISTENCE_SIZE_MIB:-}"
    if [[ ! "${wanted}" =~ ^[1-9][0-9]{0,6}$ ]]; then wanted=$(changes_file_default "${part}"); fi
    size="${wanted}"
    if (( size < CHANGES_FILE_MIN_MIB )); then size=${CHANGES_FILE_MIN_MIB}; fi
    if (( size > max )); then size=${max}; fi
    if [[ "${size}" != "${wanted}" ]]; then
        ewarn "The file for the changes gets ${size} MiB, not ${wanted}: on ${ROOT_PARTITION:-this partition} it can have from ${CHANGES_FILE_MIN_MIB} to ${max}"
    fi

    dialog_infobox "Installing" "Writing the file for the changes, ${size} MiB.\n\nOn a slow USB stick this takes several minutes." || true
    try "Creating the file for the changes (${size} MiB)" dd if=/dev/zero of="${file}" bs=1M count="${size}" conv=fsync
    fstype=$(_changes_file_fstype)
    if [[ "${fstype}" == "xfs" ]]; then
        try "Formatting the file for the changes" mkfs.xfs -q -f -L changes "${file}"
    else
        try "Formatting the file for the changes" mkfs.ext4 -q -F -L changes "${file}"
    fi
    # "Continue" after an error too: without the file the accounts and all settings would go
    # into a folder that PorteuX does not read
    mkdir -p "${dir}"
    if [[ "$(stat -c %s "${file}" 2>/dev/null)" != "$(( size * 1048576 ))" ]] || ! mount -t "${fstype}" -o loop "${file}" "${dir}"; then
        die "The file for the changes could not be made, and without it the system would have neither your account nor your settings. Run ./install.sh --resume to try again."
    fi
    einfo "The changes go into /${PORTEUX_CHANGES_FILE} (${size} MiB)"
}

# _setup_persistent_changes — Create changes directory for AUFS persistence
_setup_persistent_changes() {
    local target="$1"
    local changes_dir="${target}/${PORTEUX_CHANGES_DIR}"
    if target_on_fat; then _make_changes_file "${target}"; fi

    # Pre-create the overlay subdir PorteuX uses (/porteux/changes). The installer
    # seeds system/user config here; at boot PorteuX overlays this exact directory
    # because the boot parameter points at the base dir /porteux.
    mkdir -p "${changes_dir}"

    einfo "Persistence directory created: /${PORTEUX_CHANGES_DIR}"
    einfo "Boot parameter: $(persistence_get_boot_param)"

    # Create a marker file to indicate persistence is configured
    echo "# PorteuX persistence configuration" > "${changes_dir}/.persistence"
    echo "# Created: $(date -Iseconds)" >> "${changes_dir}/.persistence"
    echo "# Mode: changes" >> "${changes_dir}/.persistence"
}

# persistence_get_boot_param — Return the boot parameter for the current persistence mode
persistence_get_boot_param() {
    case "${PERSISTENCE_MODE:-changes}" in
        changes)
            # Plain folder mode = continuous persistence that survives reboot/crash
            # and loads the pre-seeded /porteux/changes at boot. (EXIT: is the live
            # USB optimization — RAM buffer saved only at clean shutdown — wrong for
            # a permanent install.)
            if target_on_fat; then echo "changes=/${PORTEUX_CHANGES_FILE}"; else echo "changes=/${PORTEUX_PERSISTENCE_DIR}"; fi
            ;;
        none)
            echo ""
            ;;
    esac
}

# persistence_clean — Clean persistence data (factory reset)
persistence_clean() {
    local target="${MOUNTPOINT:?MOUNTPOINT not set}"
    local changes_dir="${target}/${PORTEUX_CHANGES_DIR}"

    if [[ -d "${changes_dir}" ]]; then
        ewarn "Cleaning persistence data: ${changes_dir}"
        rm -rf "${changes_dir:?}"/*
        einfo "Persistence data cleaned"
    else
        einfo "No persistence data to clean"
    fi
}
