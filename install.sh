#!/usr/bin/env bash
# install.sh — Main entry point for the PorteuX TUI Installer
#
# Usage:
#   ./install.sh              — Run full installation (TUI wizard + install)
#   ./install.sh --configure  — Run only the TUI wizard (generate config)
#   ./install.sh --install    — Run only the installation (using existing config)
#   ./install.sh --resume     — Resume interrupted installation
#   ./install.sh --dry-run    — Run wizard + simulate installation
#
set -Eeuo pipefail
shopt -s inherit_errexit

_err_handler() {
    local rc=$1 line=$2 src=$3 func=$4
    # Restore stderr if redirected to log (fd 4 trick from screen_progress)
    if { true >&4; } 2>/dev/null; then exec 2>&4; fi
    echo "[ERR] ${src}:${line} (${func}) exit=${rc}" >&2
    echo "[ERR] ${src}:${line} (${func}) exit=${rc}" >> "${LOG_FILE:-/tmp/porteux-installer.log}"
}
trap '_err_handler $? ${LINENO} "${BASH_SOURCE[0]:-?}" "${FUNCNAME[0]:-main}"' ERR

# Mark as the PorteuX installer (used by protection.sh)
export _PORTEUX_INSTALLER=1

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"

# --- Source library modules ---
source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/hardware.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/network.sh"
source "${LIB_DIR}/iso.sh"
source "${LIB_DIR}/modules.sh"
source "${LIB_DIR}/bootloader.sh"
source "${LIB_DIR}/persistence.sh"
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/umpc.sh"
source "${LIB_DIR}/hooks.sh"
source "${LIB_DIR}/preset.sh"

# --- Source TUI screens ---
source "${TUI_DIR}/welcome.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/hw_detect.sh"
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/filesystem_select.sh"
source "${TUI_DIR}/swap_config.sh"
source "${TUI_DIR}/desktop_select.sh"
source "${TUI_DIR}/gpu_config.sh"
source "${TUI_DIR}/display_server.sh"
source "${TUI_DIR}/persistence_config.sh"
source "${TUI_DIR}/boot_mode_config.sh"
source "${TUI_DIR}/module_select.sh"
source "${TUI_DIR}/network_config.sh"
source "${TUI_DIR}/locale_config.sh"
source "${TUI_DIR}/user_config.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/summary.sh"
source "${TUI_DIR}/progress.sh"

# --- Source data files ---
source "${DATA_DIR}/gpu_database.sh"
source "${DATA_DIR}/mirrors.sh"

# --- Cleanup trap ---
cleanup() {
    local rc=$?

    restore_terminal
    remove_bundled_gum || true

    # Restore stderr if it was redirected to log file
    if { true >&4; } 2>/dev/null; then
        exec 2>&4
        exec 4>&-
    fi

    release_all_untouched || true
    if [[ -n "${_DRY_DIR:-}" ]]; then rm -rf "${_DRY_DIR}"; fi
    if [[ -n "${_RESUME_DIR:-}" ]]; then rm -rf "${_RESUME_DIR}"; fi

    # Unmount if still mounted, but only what this process has mounted: a second
    # `./install.sh --help` took the target away from a running installation.
    if [[ "${_TARGET_MOUNTED:-0}" == "1" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        ewarn "Cleaning up mount points..."
        unmount_filesystems 2>/dev/null || true
    fi

    if [[ ${rc} -ne 0 ]]; then
        eerror "Installer exited with code ${rc}"
        eerror "Log file: ${LOG_FILE}"
    fi
    return ${rc}
}
trap cleanup EXIT
trap 'trap - EXIT; cleanup; exit 130' INT
trap 'trap - EXIT; cleanup; exit 143' TERM

# A dry run keeps everything it would write here
_DRY_DIR=""
# …and --resume what it has copied off the disk. Under the usual names in /tmp such
# a copy outlived a refused resume, and the next run took it for its own progress.
_RESUME_DIR=""
# Partitions that are read-only while they are looked at: cleanup gives them back
UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/porteux-untouched.XXXXXX") || UNTOUCHED_LIST=""

# --- Parse arguments ---
MODE="full"
CONFIG_GIVEN=0
DRY_RUN=0
FORCE=0
NON_INTERACTIVE=0
export DRY_RUN FORCE NON_INTERACTIVE

usage() {
    cat <<'EOF'
PorteuX TUI Installer

Usage:
  install.sh [OPTIONS] [COMMAND]

Commands:
  (default)       Run full installation (wizard + install)
  --configure     Run only the TUI configuration wizard
  --install       Run only the installation phase (requires config)
  --resume        Resume interrupted installation (scan disks for checkpoints)

Options:
  --config FILE   Use specified config file
  --dry-run       Simulate installation without destructive operations
  --force         Continue past failed prerequisite checks
  --non-interactive  Abort on any error (no recovery menu)
  --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --configure)
            MODE="configure"
            shift
            ;;
        --install)
            MODE="install"
            shift
            ;;
        --resume)
            MODE="resume"
            shift
            ;;
        --config)
            if [[ $# -lt 2 ]]; then
                die "--config requires a file argument"
            fi
            CONFIG_FILE="$2"
            CONFIG_GIVEN=1
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            eerror "Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
done

if [[ "${MODE}" == "resume" && ${CONFIG_GIVEN} -eq 1 ]]; then
    # It would overwrite that file with the config it finds on the disk
    die "--resume reads the configuration from the disk; it cannot be combined with --config"
fi

# --- Main functions ---

# run_configuration_wizard — Launch all TUI screens
run_configuration_wizard() {
    init_dialog
    if [[ "${MODE}" == "resume" ]]; then resume_remember; fi

    register_wizard_screens \
        screen_welcome \
        screen_preset_load \
        screen_hw_detect \
        screen_disk_select \
        screen_filesystem_select \
        screen_swap_config \
        screen_desktop_select \
        screen_gpu_config \
        screen_display_server \
        screen_persistence_config \
        screen_boot_mode_config \
        screen_module_select \
        screen_network_config \
        screen_locale_config \
        screen_user_config \
        screen_preset_save \
        screen_summary

    run_wizard

    # --resume may have opened this wizard to fill in what it could not read. It
    # goes on with the installation it found only when that partition was kept;
    # any other choice is a new installation.
    if [[ "${MODE}" == "resume" ]] && ! resuming_in_wizard; then
        resume_abandon
    fi

    config_save "${CONFIG_FILE}"
    einfo "Configuration complete. Saved to ${CONFIG_FILE}"
}

# run_post_install — Final steps after installation
run_post_install() {
    einfo "=== Post-installation ==="

    # Głośno o tym, co user pominął w try(). Musi iść PRZED unmount, bo
    # rejestr leży na dysku docelowym.
    skipped_steps_report || true

    # Unmount everything
    unmount_filesystems

    if dialog_yesno "Reboot" "Would you like to reboot now?"; then
        einfo "Rebooting..."
        if [[ "${DRY_RUN}" != "1" ]]; then
            sync
            # Best-effort: on a live system reboot can return non-zero (media
            # already removed, init not responding). Fall back to a forced reboot
            # and never fail the already-complete install over it.
            reboot || reboot -f || \
                ewarn "Automatic reboot failed — reboot manually ('reboot -f' or power-cycle). Installation is complete."
        else
            einfo "[DRY-RUN] Would reboot now"
        fi
    else
        einfo "You can reboot manually when ready."
        einfo "Log file: ${LOG_FILE}"
    fi
}

# preflight_checks — Verify system readiness
preflight_checks() {
    einfo "Running preflight checks..."

    if [[ "${DRY_RUN}" != "1" ]]; then
        is_root || die "Must run as root"
        ensure_dns
        # With --resume the ISO and the modules may be on the disk already
        if ! checkpoint_reached "iso_extract" || ! checkpoint_reached "optional_modules"; then
            has_network || die "Network connectivity required (to download ISO)"
        fi
    fi

    # Ensure required tools are available
    if [[ "${DRY_RUN}" != "1" ]]; then
        check_dependencies
    fi

    # Sync clock
    if [[ "${DRY_RUN}" != "1" ]]; then
        if pgrep -x chronyd &>/dev/null || pgrep -x ntpd &>/dev/null; then
            einfo "NTP daemon already running, clock should be synced"
        elif command -v ntpdate &>/dev/null; then
            try "Syncing system clock" ntpdate pool.ntp.org || true
        elif command -v sntp &>/dev/null; then
            try "Syncing system clock" sntp -sS pool.ntp.org || true
        elif command -v chronyd &>/dev/null; then
            try "Syncing system clock" chronyd -q 'pool pool.ntp.org iburst' || true
        elif command -v ntpd &>/dev/null; then
            try "Syncing system clock" ntpd -gq || true
        else
            ewarn "No time-sync tool found — a wrong clock can break HTTPS/cert checks"
            ewarn "when resolving/downloading the ISO. Set it manually if needed: date -s ..."
        fi
    fi

    # Only the wizard asks for the ISO. A config without it used to be found out
    # after the disk had been partitioned.
    if [[ -z "${ISO_URL:-}" ]] && ! checkpoint_reached "iso_extract"; then iso_get_url; fi
    # It would install to the end and not start
    if ! is_efi && [[ "$(basename "${ISO_URL:-}")" =~ ^porteux-([0-9]+)\. && ${BASH_REMATCH[1]} -ge 3 ]]; then
        die "This computer was started in BIOS mode, and PorteuX ${BASH_REMATCH[1]} cannot be installed that way yet (porteux#5). Nothing was changed. Start it in UEFI mode, or set ISO_URL to an ISO of PorteuX 2.9."
    fi

    einfo "Preflight checks passed"
}

# _adopt_found_installation — Tie the recovered config to what was found, or stop
_adopt_found_installation() {
    if ! rebase_on_found_partition; then
        die "The recovered configuration does not match the disks, so it is not safe to continue. Nothing was changed. Connect the disks the installation was started with and run --resume again, or run ./install.sh to install from scratch."
    fi
    refresh_detected_oses || ewarn "Could not look for other operating systems again"
    config_save "${CONFIG_FILE}"
}

# --- Entry point ---
main() {
    # A dry run must not touch the checkpoints, the config or the mount point of a
    # real installation, not even of one that was interrupted.
    if [[ "${DRY_RUN}" == "1" ]]; then
        _DRY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/porteux-dry-run.XXXXXX")
        MOUNTPOINT="${_DRY_DIR}/target"
        CHECKPOINT_DIR="${_DRY_DIR}/checkpoints"
        # --install reads its config, --configure is run to get one
        if [[ "${MODE}" == "full" || "${MODE}" == "resume" ]]; then CONFIG_FILE="${_DRY_DIR}/config"; fi
    elif [[ "${MODE}" == "resume" ]]; then
        _RESUME_DIR=$(mktemp -d "${TMPDIR:-/tmp}/porteux-resume-data.XXXXXX")
        _PLAIN_CHECKPOINT_DIR="${CHECKPOINT_DIR}" _PLAIN_CONFIG_FILE="${CONFIG_FILE}"
        CHECKPOINT_DIR="${_RESUME_DIR}/checkpoints"
        CONFIG_FILE="${_RESUME_DIR}/porteux-installer.conf"
        export CHECKPOINT_DIR
    fi

    init_logging

    einfo "========================================="
    einfo "${INSTALLER_NAME} v${INSTALLER_VERSION}"
    einfo "========================================="
    einfo "Mode: ${MODE}"
    [[ "${DRY_RUN}" == "1" ]] && ewarn "DRY-RUN mode enabled"

    case "${MODE}" in
        full)
            run_configuration_wizard
            screen_progress
            run_post_install
            ;;
        configure)
            run_configuration_wizard
            ;;
        install)
            # A fixed name in /tmp: anybody on the live system could have put a file there,
            # with another disk to erase or a password of root they know
            if [[ ${CONFIG_GIVEN} -eq 0 && -e "${CONFIG_FILE}" ]] && [[ ! -O "${CONFIG_FILE}" || -L "${CONFIG_FILE}" ]]; then
                die "${CONFIG_FILE} belongs to another user or is a link. If you trust it, run ./install.sh --install --config ${CONFIG_FILE}"
            fi
            config_load "${CONFIG_FILE}"
            deserialize_detected_oses
            init_dialog
            screen_progress
            run_post_install
            ;;
        resume)
            # As a user every mount fails, and the answer would be "nothing found"
            if [[ "${DRY_RUN}" != "1" ]]; then is_root || die "Must run as root"; fi
            local resume_rc=0
            # First, because there may be more than one installation to choose from
            init_dialog
            try_resume_from_disk || resume_rc=$?
            local not_looked_into=""
            if [[ -n "${RESUME_UNREADABLE}" ]]; then not_looked_into="\n\nNot looked into, cannot be mounted: ${RESUME_UNREADABLE}"; fi

            case ${resume_rc} in
                0)
                    # Config + checkpoints recovered
                    config_load "${CONFIG_FILE}"
                    _adopt_found_installation
                    # --non-interactive never prompts
                    [[ "${NON_INTERACTIVE:-0}" == "1" ]] || dialog_msgbox "Resume: Data Recovered" \
                        "Found previous installation on ${RESUME_FOUND_PARTITION}.\n\nDisk: ${TARGET_DISK}\nEFI:  ${ESP_PARTITION:-?}\nHost: ${HOSTNAME:-?}${not_looked_into}" || true
                    ;;
                1)
                    # Only checkpoints. PorteuX leaves nothing on the disk to work the
                    # answers out from, so the wizard asks for them; the partitions
                    # are those that were found.
                    infer_config_from_partition "${RESUME_FOUND_PARTITION}" "${RESUME_FOUND_FSTYPE}" || true
                    dialog_msgbox "Resume: Partial Recovery" \
                        "Found checkpoints on ${RESUME_FOUND_PARTITION}, but no configuration.\n\nPlease complete the wizard and choose the same disk.\nCompleted phases will be skipped automatically.${not_looked_into}" || true
                    run_configuration_wizard
                    ;;
                2)
                    # Not a reason to offer a new installation: --resume never gets
                    # to partitioning, whatever it finds
                    die "No interrupted installation was found on any connected disk. ${RESUME_CHANGED:-Nothing was changed.} To install, run ./install.sh"
                    ;;
                3)
                    die "${RESUME_PROBLEM} ${RESUME_CHANGED:-Nothing was changed.} To install from scratch, run ./install.sh"
                    ;;
            esac
            screen_progress
            run_post_install
            ;;
        *)
            die "Unknown mode: ${MODE}"
            ;;
    esac

    einfo "Done."
}

main "$@"
