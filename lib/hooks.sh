#!/usr/bin/env bash
# hooks.sh — Hook system: maybe_exec 'before_X' / 'after_X'
source "${LIB_DIR}/protection.sh"

# Hooks directory
HOOKS_DIR="${HOOKS_DIR:-${SCRIPT_DIR}/hooks}"

# _run_hook <file> — With the settings in its environment, as the examples promise
#
# A config file has no "export" in it, so with --install and --resume there was no TARGET_DISK.
# The password hashes are nothing for a script that may write what it sees to a log.
_run_hook() {
    local var
    (
        export MOUNTPOINT LOG_FILE
        for var in "${CONFIG_VARS[@]}"; do
            if [[ "${var}" == *PASSWORD_HASH ]]; then export -n "${var?}"
            elif [[ -n "${!var+x}" ]]; then export "${var?}"; fi
        done
        exec "$1"
    )
}

# hook_exists <name> — Would maybe_exec run anything?
hook_exists() {
    local f
    if [[ -f "${HOOKS_DIR}/$1.sh" && -x "${HOOKS_DIR}/$1.sh" ]]; then return 0; fi
    for f in "${HOOKS_DIR}/$1"/*.sh; do
        if [[ -f "${f}" && -x "${f}" ]]; then return 0; fi
    done
    return 1
}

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

    # Single file hook
    if [[ -f "${hook_file}" && -x "${hook_file}" ]]; then
        einfo "Running hook: ${hook_name}"
        if ! _run_hook "${hook_file}"; then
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
            if ! _run_hook "${f}"; then
                ewarn "Hook failed: ${hook_name}/$(basename "${f}") (continuing)"
            fi
        done
        return 0
    fi

    # No hook found — that's fine
    return 0
}
