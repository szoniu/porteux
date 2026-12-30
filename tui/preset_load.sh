#!/usr/bin/env bash
# preset_load.sh — Load a saved preset configuration
source "${LIB_DIR}/protection.sh"

# _import_or_say — Import a preset, or say why nothing was taken from it
_import_or_say() {
    local why
    # A look first, for the reason; preset_import runs in this shell, not in $( )
    if why=$(config_load "$1" 2>&1) && preset_import "$1"; then return 0; fi
    why=$(grep -F '[ERROR] ' <<< "${why}" | sed 's/^\[ERROR\] //') || why="It cannot be read."
    dialog_msgbox "Preset Not Loaded" "$1\n\n${why}\n\nNothing was changed." || true
    return 1
}

screen_preset_load() {
    # Consent from an earlier visit must not skip a configuration started fresh
    unset _PRESET_SKIP_TO_USER

    local choice
    choice=$(dialog_menu "Load Preset" \
        "skip"   "Start fresh (no preset)" \
        "file"   "Load from file" \
        "browse" "Browse example presets") || return ${TUI_BACK}

    case "${choice}" in
        skip)
            einfo "Starting fresh configuration"
            ;;
        file)
            local preset_dir="/root"
            # Auto-select latest preset
            local latest=""
            latest=$(ls -t "${preset_dir}"/porteux-preset-*.conf 2>/dev/null | head -1)

            local file
            file=$(dialog_inputbox "Preset File" "Enter preset file path:" \
                "${latest:-/root/porteux-preset.conf}") || return ${TUI_BACK}

            if [[ -f "${file}" ]]; then
                _import_or_say "${file}" || return "${TUI_BACK}"
                einfo "Preset loaded from ${file}"

                if dialog_yesno "Skip to Summary" \
                    "Preset loaded. Skip configuration screens and go to summary?\n\nYou will still select the disk, and set the user and passwords\nif the preset has none."; then
                    export _PRESET_SKIP_TO_USER=1
                fi
            else
                dialog_msgbox "Error" "File not found: ${file}"
                return ${TUI_BACK}
            fi
            ;;
        browse)
            local -a presets=()
            local f
            for f in "${SCRIPT_DIR}/presets"/*.conf "${SCRIPT_DIR}/presets"/*.conf.example; do
                [[ -f "${f}" ]] || continue
                # Trailing `|| true`: a preset without a leading `# ` comment makes
                # grep exit 1, which under pipefail+inherit_errexit would abort the
                # wizard via the ERR trap.
                presets+=("$(basename "${f}")" "$(head -5 "${f}" | grep '^# ' | tail -1 | sed 's/^# //' || true)")
            done

            if [[ ${#presets[@]} -eq 0 ]]; then
                dialog_msgbox "No Presets" "No example presets found in presets/ directory."
                return ${TUI_BACK}
            fi

            local selected
            selected=$(dialog_menu "Example Presets" "${presets[@]}") || return ${TUI_BACK}
            _import_or_say "${SCRIPT_DIR}/presets/${selected}" || return "${TUI_BACK}"
            einfo "Preset loaded: ${selected}"
            ;;
    esac

    return ${TUI_NEXT}
}
