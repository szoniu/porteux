#!/usr/bin/env bash
# hooks.sh — Hook system: maybe_exec 'before_X' / 'after_X'
source "${LIB_DIR}/protection.sh"

# Hooks directory
HOOKS_DIR="${HOOKS_DIR:-${SCRIPT_DIR}/hooks}"

# maybe_exec — Execute a hook if it exists
# Usage: maybe_exec 'before_disks'
# Looks for: hooks/before_disks.sh or hooks/before_disks/
maybe_exec() {
    local hook_name="$1"
    local hook_file="${HOOKS_DIR}/${hook_name}.sh"
    local hook_dir="${HOOKS_DIR}/${hook_name}"

    # A hook is the user's own script; what it does is not simulated
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        if [[ -x "${hook_file}" || -d "${hook_dir}" ]]; then einfo "[DRY-RUN] Would run hook: ${hook_name}"; fi
        return 0
    fi

    # A program of its own: what it is to know has to be in the environment
    export MOUNTPOINT LOG_FILE

    # Single file hook
    if [[ -f "${hook_file}" && -x "${hook_file}" ]]; then
        einfo "Running hook: ${hook_name}"
        if ! "${hook_file}"; then
            ewarn "Hook failed: ${hook_name} (continuing)"
        fi
        return 0
    fi

    # Directory of hooks (executed in sorted order)
    if [[ -d "${hook_dir}" ]]; then
        local f
        for f in "${hook_dir}"/*.sh; do
            [[ -f "${f}" && -x "${f}" ]] || continue
            einfo "Running hook: ${hook_name}/$(basename "${f}")"
            if ! "${f}"; then
                ewarn "Hook failed: ${hook_name}/$(basename "${f}") (continuing)"
            fi
        done
        return 0
    fi

    # No hook found — that's fine
    return 0
}
