#!/usr/bin/env bash
# preset.sh — Export/import presets with hardware overlay
source "${LIB_DIR}/protection.sh"

# Hardware-specific variables that should be re-detected, not imported
readonly -a PRESET_HW_VARS=(
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    TARGET_DISK
    ESP_PARTITION
    ROOT_PARTITION
    SWAP_PARTITION
    ROOT_UUID
    ESP_UUID
    SWAP_UUID
    ESP_REUSE
)

# Left out of a preset unless asked for: it goes to other machines and other people, and
# a hash can be tried at leisure by whoever has the file. Without them the wizard asks.
readonly -a PRESET_SECRET_VARS=(ROOT_PASSWORD_HASH USER_PASSWORD_HASH)

# preset_export <file> [with-passwords] — Save configuration as a portable preset
preset_export() {
    local file="$1" dir var hw_var new
    local -A left_out=()
    for var in "${PRESET_HW_VARS[@]}" "${PRESET_SECRET_VARS[@]}"; do left_out["${var}"]=1; done
    if [[ "${2:-}" == "with-passwords" ]]; then
        for var in "${PRESET_SECRET_VARS[@]}"; do unset "left_out[${var}]"; done
    fi
    dir="$(dirname "${file}")"
    mkdir -p "${dir}" || return 1

    # It can carry password hashes: a new file (mktemp makes it 0600) in place of the old
    # one, which may belong to somebody else and stay readable for them.
    # A directory is no place for it: mv would put it inside, under a random name.
    if [[ -d "${file}" ]]; then eerror "${file} is a directory"; return 1; fi
    new=$(mktemp "${file}.XXXXXX") || return 1

    {
        echo "#!/usr/bin/env bash"
        echo "# PorteuX TUI Installer Preset"
        echo "# Exported: $(date -Iseconds)"
        echo "# Version: ${INSTALLER_VERSION}"
        echo "# Host: $(hostname 2>/dev/null || echo unknown)"
        echo "#"
        echo "# Hardware-specific values (will be re-detected on import):"
        for hw_var in "${PRESET_HW_VARS[@]}"; do
            if [[ -n "${!hw_var+x}" ]]; then
                echo "# ${hw_var}=${!hw_var@Q}"
            fi
        done
        echo ""
        echo "# --- Portable configuration ---"
        if [[ "${2:-}" != "with-passwords" ]]; then echo "# Passwords are not stored here, the wizard asks for them."; fi

        for var in "${CONFIG_VARS[@]}"; do
            if [[ -n "${left_out[${var}]:-}" ]]; then continue; fi

            if [[ -n "${!var+x}" ]]; then
                echo "${var}=${!var@Q}"
            fi
        done
        # Written last: on a full disk this line fails, and with it the whole block. The
        # loop alone ends well when the last variable of the list is not set.
        echo "# --- End ---"
    } > "${new}" && mv -f "${new}" "${file}" || { rm -f "${new}"; return 1; }

    einfo "Preset exported to ${file}"
}

# preset_import — Load a preset and re-detect hardware
preset_import() {
    local file="$1"

    if [[ ! -f "${file}" ]]; then
        eerror "Preset file not found: ${file}"
        return 1
    fi

    # Save current hardware values
    local -A saved_hw=()
    local hw_var
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${!hw_var+x}" ]]; then
            saved_hw["${hw_var}"]="${!hw_var}"
        fi
    done

    # Passwords go with the user they were given to: loaded over another preset, one
    # without them gave its user the password of the previous one, and nobody was asked.
    local -A before=()
    for hw_var in "${PRESET_SECRET_VARS[@]}"; do before["${hw_var}"]="${!hw_var:-}"; unset "${hw_var}"; done

    # Load preset (only non-hardware values)
    if ! config_load "${file}"; then
        for hw_var in "${PRESET_SECRET_VARS[@]}"; do
            if [[ -n "${before[${hw_var}]}" ]]; then printf -v "${hw_var}" '%s' "${before[${hw_var}]}"; fi
        done
        return 1
    fi

    # Restore hardware values (re-detected values take priority)
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${saved_hw[${hw_var}]+x}" ]]; then
            printf -v "${hw_var}" '%s' "${saved_hw[${hw_var}]}"
            export "${hw_var}"
        fi
    done

    einfo "Preset imported from ${file}"
    einfo "Hardware-specific values preserved from current detection"
}
