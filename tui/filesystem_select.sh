#!/usr/bin/env bash
# filesystem_select.sh — Root filesystem selection
source "${LIB_DIR}/protection.sh"

screen_filesystem_select() {
    # Manual partitioning: auto-detect filesystem
    if [[ "${PARTITION_SCHEME:-auto}" == "manual" ]]; then
        local detected_fs
        detected_fs=$(lsblk -no FSTYPE "${ROOT_PARTITION}" 2>/dev/null | head -1)
        if [[ -n "${detected_fs}" ]]; then
            FILESYSTEM=$(filesystem_name "${detected_fs}")
            export FILESYSTEM
            einfo "Auto-detected filesystem: ${FILESYSTEM}"
            return ${TUI_NEXT}
        fi
    fi

    # Going on with an installation found by --resume: nothing is formatted any more, and the
    # screens after this one depend on what is on the disk
    if resuming_in_wizard; then
        FILESYSTEM=$(filesystem_name "${RESUME_FOUND_FSTYPE:-}")
        FILESYSTEM=$(dialog_radiolist "Filesystem" "${FILESYSTEM}" "the one that is on the disk already" "on") || return ${TUI_BACK}
        export FILESYSTEM
        return ${TUI_NEXT}
    fi

    local choice
    choice=$(dialog_radiolist "Filesystem" \
        "ext4"  "ext4 — stable, widely supported (recommended)"  "on" \
        "fat32" "FAT32 — a USB stick Windows reads too; changes in one file, up to 4 GiB" "off" \
        "btrfs" "btrfs — copy-on-write, checksums"                "off" \
        "xfs"   "XFS — high performance, large files"            "off") || return ${TUI_BACK}

    export FILESYSTEM="${choice}"
    einfo "Filesystem: ${FILESYSTEM}"

    return ${TUI_NEXT}
}
