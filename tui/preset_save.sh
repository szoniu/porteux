#!/usr/bin/env bash
# preset_save.sh — Export configuration as a reusable preset
source "${LIB_DIR}/protection.sh"

# _is_installation_file <path> — Does the wizard write its own settings there at the end?
# Under --resume that is not CONFIG_FILE but the name it goes back to. By the directory and
# the name: the file is not there yet, and readlink -f of busybox says nothing then.
_is_installation_file() {
    local own dir="" name="${1##*/}"
    dir=$(cd -P "$(dirname "$1")" 2>/dev/null && pwd) || dir=""
    for own in "${CONFIG_FILE}" "${_PLAIN_CONFIG_FILE:-}"; do
        if [[ -z "${own}" ]]; then continue; fi
        if [[ "$1" == "${own}" || "$1" -ef "${own}" ]]; then return 0; fi
        if [[ -n "${dir}" && "${name}" == "${own##*/}" && "${dir}" == "$(cd -P "$(dirname "${own}")" 2>/dev/null && pwd)" ]]; then return 0; fi
    done
    return 1
}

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

    local file="/root/porteux-preset-$(date +%Y%m%d).conf"
    local -a passwords=()
    local without="\n\nPasswords are not in it: the wizard asks for them after loading." asked=0 tries
    # Not for ever: with the terminal gone every question answers itself
    for tries in 1 2 3 4 5; do
        file=$(dialog_inputbox "Preset File" \
            "Enter the path to save the preset:" \
            "${file}") || return "${TUI_BACK}"

        if [[ -z "${file}" ]]; then
            dialog_msgbox "Save Preset" "No path given — preset not saved."
            return "${TUI_NEXT}"
        fi

        # At the end the wizard writes its own settings there, passwords included
        if _is_installation_file "${file}"; then
            dialog_msgbox "Another Path, Please" \
                "${file} is the file of this installation. It gets all of the settings, with the passwords, once the wizard is done." || return "${TUI_BACK}"
            continue
        fi

        # The same three answers. The cursor stands on "No": Enter must not put them in.
        if [[ ${asked} -eq 0 && -n "${ROOT_PASSWORD_HASH:-}${USER_PASSWORD_HASH:-}" ]]; then
            yn_rc=0
            dialog_yesno "Passwords in the Preset" \
                "Should the preset contain the passwords (as hashes)?\n\n\
No = the wizard asks for them on the other machine.\n\n\
Yes = the other machine gets the same passwords. Whoever gets the file can try to guess them.\n\n\
ESC = go back, nothing is saved." \
                defaultno || yn_rc=$?
            case "${yn_rc}" in
                0) passwords=(with-passwords); without="" ;;
                1) ;;
                *) return "${TUI_BACK}" ;;
            esac
            asked=1
        fi

        if preset_export "${file}" "${passwords[@]}"; then
            dialog_msgbox "Preset Saved" \
                "Configuration preset saved to:\n  ${file}\n\n\
You can load this preset on another machine using:\n\
  ./install.sh --configure  (then select 'Load preset')${without}"
            return "${TUI_NEXT}"
        fi
        dialog_msgbox "Preset Not Saved" \
            "The preset could not be saved to:\n${file}\n\n\
Give the path of a file, in a directory that can be written to." || return "${TUI_BACK}"
    done

    ewarn "No preset was saved, going on without it"
    return "${TUI_NEXT}"
}
