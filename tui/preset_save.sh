#!/usr/bin/env bash
# preset_save.sh — Export configuration as a reusable preset
source "${LIB_DIR}/protection.sh"

screen_preset_save() {
    # "No" skips the export, ESC goes back. Treating both as "next" left no way
    # out of a summary that reported configuration errors.
    local yn_rc=0
    dialog_yesno "Save Preset" \
        "Save current configuration as a reusable preset?\n\nNo = continue without saving, ESC = go back." || yn_rc=$?
    case "${yn_rc}" in
        0) ;;
        1) return "${TUI_NEXT}" ;;
        *) return "${TUI_BACK}" ;;  # 128 from gum, 255 from dialog
    esac

    local default_path="/root/porteux-preset-$(date +%Y%m%d).conf"
    local file
    file=$(dialog_inputbox "Preset File" "Save preset to:" "${default_path}") || return "${TUI_BACK}"

    if [[ -z "${file}" ]]; then
        dialog_msgbox "Save Preset" "No path given — preset not saved."
        return "${TUI_NEXT}"
    fi

    preset_export "${file}"
    dialog_msgbox "Preset Saved" "Configuration saved to:\n${file}\n\nReuse with:\n  ./install.sh --config ${file}"

    return ${TUI_NEXT}
}
