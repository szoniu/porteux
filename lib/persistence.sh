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
#                       PorteuX checks the ext4 in the file at every start and mounts it.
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

# changes_file_limit <MiB of the partition> — The largest file that leaves room for the system
changes_file_limit() {
    local max=$(( $1 - CHANGES_FILE_RESERVE_MIB ))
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

# changes_file_open — Mount the file with the changes where the folder is on other
# filesystems, so that the phases which write there need not know about it
changes_file_open() {
    local dir="${MOUNTPOINT}/${PORTEUX_CHANGES_DIR}" file="${MOUNTPOINT}/${PORTEUX_CHANGES_FILE}"
    if mountpoint -q "${dir}" 2>/dev/null; then return 0; fi
    [[ -s "${file}" ]] || return 1
    mkdir -p "${dir}"
    mount -t ext4 -o loop "${file}" "${dir}"
}

# _make_changes_file — The file with the changes, for a system on FAT32 (porteux#5)
#
# FAT32 knows no holes in a file, so all of it is written, zeros included.
_make_changes_file() {
    local target="$1" part size max cp_name
    local file="${target}/${PORTEUX_CHANGES_FILE}" dir="${target}/${PORTEUX_CHANGES_DIR}"

    part=$(df -Pm "${target}" 2>/dev/null | awk 'NR == 2 { print $2 }') || part=""
    [[ "${part}" =~ ^[0-9]+$ ]] || die "The size of ${ROOT_PARTITION:-the partition} cannot be read, so the file for the changes was not made"
    max=$(changes_file_limit "${part}")
    if (( max < CHANGES_FILE_MIN_MIB )); then
        die "${ROOT_PARTITION:-The partition} has ${part} MiB. With FAT32 PorteuX needs at least $(( CHANGES_FILE_MIN_MIB + CHANGES_FILE_RESERVE_MIB )) MiB. Take a larger partition or another filesystem."
    fi
    size="${PERSISTENCE_SIZE_MIB:-$(changes_file_default "${part}")}"
    if ! changes_file_size_ok "${size}" "${max}"; then
        ewarn "The file for the changes gets ${max} MiB, not ${size}: ${ROOT_PARTITION:-the partition} has ${part} MiB, and the system needs room as well"
        size="${max}"
    fi

    # One from an interrupted run may be only half there. What later phases have written
    # into it goes with it, so they run again.
    if mountpoint -q "${dir}" 2>/dev/null; then umount "${dir}" || die "${dir} is in use and cannot be unmounted"; fi
    rm -f "${file}"
    for cp_name in optional_modules system_config users umpc_quirks; do rm -f "${CHECKPOINT_DIR}/${cp_name}"; done

    dialog_infobox "Installing" "Writing the file for the changes, ${size} MiB.\n\nOn a slow USB stick this takes several minutes." || true
    try "Creating the file for the changes (${size} MiB)" dd if=/dev/zero of="${file}" bs=1M count="${size}" conv=fsync
    try "Formatting the file for the changes" mkfs.ext4 -q -F -L changes "${file}"
    # "Continue" after an error too: without the file the accounts and all settings would go
    # into a folder that PorteuX does not read
    if [[ "$(stat -c %s "${file}" 2>/dev/null)" != "$(( size * 1048576 ))" ]] || ! changes_file_open; then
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
