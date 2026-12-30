#!/usr/bin/env bash
# persistence_config.sh — PorteuX persistence mode selection
source "${LIB_DIR}/protection.sh"

# _root_size_mib — How large the data partition is, or is going to be; 0 when that is not known
_root_size_mib() {
    local size
    if [[ -n "${ROOT_PARTITION:-}" ]]; then
        disk_get_partition_size_mib "${ROOT_PARTITION}"
    elif [[ "${PARTITION_SCHEME:-auto}" == "auto" ]]; then
        size=$(disk_get_partition_size_mib "${TARGET_DISK:-}")
        size=$(( size - ESP_SIZE_MIB ))
        if [[ "${SWAP_TYPE:-}" == "partition" ]]; then size=$(( size - ${SWAP_SIZE_MIB:-0} )); fi
        echo "$(( size > 0 ? size : 0 ))"
    elif [[ -n "${SHRINK_PARTITION:-}" ]]; then
        size=$(disk_get_partition_size_mib "${SHRINK_PARTITION}")
        size=$(( size - ${SHRINK_NEW_SIZE_MIB:-0} ))
        echo "$(( size > 0 ? size : 0 ))"
    else
        disk_get_free_space_mib "${TARGET_DISK:-}"
    fi
}

# _ask_changes_file_size — How large the file is that holds the changes on FAT32
_ask_changes_file_size() {
    local part max size
    part=$(_root_size_mib)
    # Not known: the phase that makes the file looks at the real partition once more
    if [[ ! "${part}" =~ ^[1-9][0-9]*$ ]]; then part=8192; fi
    max=$(changes_file_limit "${part}")
    if (( max < CHANGES_FILE_MIN_MIB )); then
        dialog_msgbox "Partition Too Small" \
            "With FAT32 PorteuX needs a partition of at least $(( CHANGES_FILE_MIN_MIB + CHANGES_FILE_RESERVE_MIB )) MiB,\nand this one has ${part} MiB. Go back and choose another disk,\nor another filesystem." || true
        return 1
    fi
    size="${PERSISTENCE_SIZE_MIB:-}"
    if ! changes_file_size_ok "${size}" "${max}"; then size=$(changes_file_default "${part}"); fi
    while true; do
        size=$(dialog_inputbox "Size of the Changes" \
            "FAT32 cannot hold the changes as a folder, so they go into one file.\nSettings, installed programs and everything in the home directory\nhave to fit in it, and it does not grow by itself.\n\nFAT32 has no permissions either: every user of this system, and\neverybody who gets the stick, can read and change all of it, the\npasswords included. If that matters, take ext4.\n\nSize in MiB, from ${CHANGES_FILE_MIN_MIB} to ${max}:" "${size}") || return 1
        if changes_file_size_ok "${size}" "${max}"; then break; fi
        dialog_msgbox "Size of the Changes" "'${size}' is not a number from ${CHANGES_FILE_MIN_MIB} to ${max}. A file on FAT32\ncannot reach 4 GiB (4096 MiB)." || true
    done
    export PERSISTENCE_SIZE_MIB="${size}"
    einfo "File for the changes: ${PERSISTENCE_SIZE_MIB} MiB"
}

screen_persistence_config() {
    local msg="PorteuX supports two modes of operation:\n\n"
    msg+="PERSISTENT (changes saved):\n"
    msg+="  All changes to the system (installed apps, settings,\n"
    msg+="  user files) are saved to disk and persist across reboots.\n"
    msg+="  Uses AUFS overlay in /${PORTEUX_CHANGES_DIR}/\n\n"
    msg+="IMMUTABLE (always fresh):\n"
    msg+="  System resets to pristine state on every reboot.\n"
    msg+="  Perfect for kiosks, public terminals, or testing.\n"
    msg+="  User files on separate partitions are not affected.\n"

    local choice
    choice=$(dialog_radiolist "Persistence Mode" \
        "changes" "Persistent — save all changes to disk" "on" \
        "none"    "Immutable — fresh system on every boot" "off") || return ${TUI_BACK}

    export PERSISTENCE_MODE="${choice}"
    einfo "Persistence mode: ${PERSISTENCE_MODE}"

    if [[ "${FILESYSTEM:-}" == "fat32" && "${PERSISTENCE_MODE}" == "changes" ]]; then
        _ask_changes_file_size || return ${TUI_BACK}
    fi

    return ${TUI_NEXT}
}
