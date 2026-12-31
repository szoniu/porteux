#!/usr/bin/env bash
# swap_config.sh — Swap configuration
source "${LIB_DIR}/protection.sh"

screen_swap_config() {
    local choice current="${SWAP_TYPE:-none}" none="off" partition="off" file="off"
    case "${current}" in partition) partition="on" ;; file) file="on" ;; *) none="on" ;; esac
    local -a items=("none" "No swap (PorteuX is lightweight)" "${none}")
    if swap_partition_is_made; then items+=("partition" "Swap partition (traditional disk swap)" "${partition}")
    elif [[ "${partition}" == "on" ]]; then items[2]="on"; fi
    # Linux does not swap to a file on FAT
    if [[ "${FILESYSTEM:-}" != "fat32" ]]; then items+=("file" "Swap file on root partition" "${file}")
    elif [[ "${file}" == "on" ]]; then items[2]="on"; fi
    choice=$(dialog_radiolist "Swap Configuration" "${items[@]}") || return ${TUI_BACK}

    export SWAP_TYPE="${choice}"
    einfo "Swap type: ${SWAP_TYPE}"

    if [[ "${SWAP_TYPE}" == "partition" || "${SWAP_TYPE}" == "file" ]]; then
        local size="${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}"
        while true; do
            size=$(dialog_inputbox "Swap Size" "Enter swap size in MiB:" "${size}") || return ${TUI_BACK}
            if [[ "${size}" =~ ^[1-9][0-9]{0,6}$ ]]; then break; fi
            dialog_msgbox "Swap Size" "'${size}' is not a number of MiB. 4 GiB is 4096." || true
        done

        export SWAP_SIZE_MIB="${size}"
        einfo "Swap size: ${SWAP_SIZE_MIB} MiB"
    fi

    return ${TUI_NEXT}
}
