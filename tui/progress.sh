#!/usr/bin/env bash
# progress.sh — Installation progress and phase execution
source "${LIB_DIR}/protection.sh"

# Installation phases (displayed in progress UI)
readonly -a INSTALL_PHASES=(
    "preflight:Preflight checks"
    "disks:Disk partitioning"
    "iso_download:Downloading PorteuX ISO"
    "iso_verify:Verifying ISO"
    "iso_extract:Extracting ISO"
    "bootloader:Installing bootloader"
    "persistence:Configuring persistence"
    "optional_modules:Downloading optional modules"
    "system_config:System configuration"
    "users:User setup"
    "umpc_quirks:Applying UMPC quirks"
    "finalize:Finalization"
)

# 1 = the disk holds an installation being continued: mount it, never partition it
_KEEP_DISK=0

# _save_config_to_target — Persist config file to target disk for --resume recovery
_save_config_to_target() {
    if [[ -n "${MOUNTPOINT:-}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        # Device names change between boots, UUIDs do not
        ROOT_UUID=$(get_uuid "${ROOT_PARTITION:-}") || ROOT_UUID=""
        ESP_UUID=$(get_uuid "${ESP_PARTITION:-}") || ESP_UUID=""
        SWAP_UUID=""
        if [[ "${SWAP_TYPE:-}" == "partition" ]]; then
            SWAP_UUID=$(get_uuid "${SWAP_PARTITION:-}") || SWAP_UUID=""
        fi
        export ROOT_UUID ESP_UUID SWAP_UUID
        config_save "${MOUNTPOINT}${CONFIG_ON_TARGET}"
    fi
}

# _past_disks_phase — did the run these checkpoints come from get to the disk?
# Any later checkpoint proves it, also when `disks` itself is missing.
_past_disks_phase() {
    local cp_name
    for cp_name in "${CHECKPOINTS[@]}"; do
        if [[ "${cp_name}" != "preflight" ]] && checkpoint_reached "${cp_name}"; then return 0; fi
    done
    return 1
}

# _require_kept_disk — Stop unless the installation being continued is mounted
#
# Not being able to look at it is a reason to stop, never to format it. Going on
# would also validate the checkpoints against an empty directory and drop them,
# and then every phase would run again over a finished system.
_require_kept_disk() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    if same_device "$(_mounted_root_device)" "${ROOT_PARTITION:-}"; then return 0; fi
    die "The interrupted installation on '${ROOT_PARTITION:-?}' cannot be mounted. Nothing was changed. To install from scratch, run ./install.sh"
}

# _adopt_mounted_progress — Is the root left mounted at MOUNTPOINT of THIS run?
#
# An earlier attempt in the same session leaves it there with its checkpoints.
# They count only for the partition (or, before partitioning, the disk) chosen
# now. What belongs to another disk is not asked about and not touched: the disks
# phase unmounts it, and --resume can still find it (porteux#7).
_adopt_mounted_progress() {
    local mounted dir="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"
    mounted=$(_mounted_root_device)
    [[ -n "${mounted}" ]] && compgen -G "${dir}/*" >/dev/null || return 1
    # Not by us, so nobody knows who has written the checkpoints. Going on without them
    # would format what is perhaps an interrupted installation.
    only_for_root "${MOUNTPOINT}" || die "${mounted} is mounted at ${MOUNTPOINT}, but not by this installer, and an interrupted installation seems to be on it. Nothing was changed. Unmount it, then run ./install.sh --resume to go on with it, or the same command again to install anew."
    if [[ -n "${ROOT_PARTITION:-}" ]]; then
        is_on_partition "${mounted}" "${ROOT_PARTITION}" || return 1
    else
        same_device "$(whole_disk_of "${mounted}")" "${TARGET_DISK:-}" || return 1
    fi
    # A finished system mounted there is not progress, and checkpoints from before the
    # disks phase are none either
    if _is_finished "${MOUNTPOINT}"; then return 1; fi
    local plain="${CHECKPOINT_DIR}"
    CHECKPOINT_DIR="${dir}"
    if ! _past_disks_phase; then CHECKPOINT_DIR="${plain}"; return 1; fi
    export CHECKPOINT_DIR
}

# screen_progress — Main installation progress screen
screen_progress() {
    einfo "=== Starting installation ==="

    # --resume only ever continues; the wizard turns it into a new installation
    # when another disk is chosen (resume_abandon).
    _KEEP_DISK=0
    if [[ "${MODE:-}" == "resume" ]]; then _KEEP_DISK=1; fi

    # A dual-boot config written by hand may leave the ESP out. With --resume it is
    # never guessed: the boot loader would go to another one.
    if [[ "${_KEEP_DISK}" == "0" ]]; then _derive_esp_partition; fi

    # The target is not mounted after a reboot, but its phases are skipped by their
    # checkpoints: the remaining ones would write to the LIVE system. A disk that
    # cannot be mounted stops the run; it is never a reason to format it.
    if [[ "${_KEEP_DISK}" == "1" && "${DRY_RUN:-0}" != "1" ]]; then
        if [[ -b "${ROOT_PARTITION:-}" ]]; then
            mount_filesystems || ewarn "Early mount of ${ROOT_PARTITION} failed"
        fi
        _require_kept_disk
    fi

    # Detect and handle resume
    if _detect_and_handle_resume; then
        einfo "Resuming installation..."
        log_relocate_to_target
        checkpoint_migrate_to_target
        _save_config_to_target
    else
        einfo "Starting fresh installation"
    fi

    # Safety guard: without the target mounted the remaining phases would write to
    # the live system and still report success.
    if checkpoint_reached "iso_extract" && [[ "${DRY_RUN:-0}" != "1" ]] && ! mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        die "Target ${MOUNTPOINT} is not mounted. Refusing to install to the live filesystem."
    fi

    local phase_name phase_desc total=${#INSTALL_PHASES[@]}
    local idx=0

    for phase_entry in "${INSTALL_PHASES[@]}"; do
        phase_name="${phase_entry%%:*}"
        phase_desc="${phase_entry#*:}"
        idx=$((idx + 1))

        if checkpoint_reached "${phase_name}"; then
            if [[ "${phase_name}" == "iso_extract" ]]; then iso_cleanup; fi
            einfo "[${idx}/${total}] Skipping ${phase_desc} (checkpoint)"
            continue
        fi

        einfo "[${idx}/${total}] ${phase_desc}..."
        _show_phase_status "${idx}" "${total}" "${phase_desc}"

        if [[ "${phase_name}" != "disks" ]]; then maybe_exec "before_${phase_name}"; fi   # that one below
        _execute_phase "${phase_name}"
        maybe_exec "after_${phase_name}"

        checkpoint_set "${phase_name}"
        # Only now: `finalize` says that this system is finished. The config carries hashes.
        if [[ "${phase_name}" == "finalize" ]]; then remove_config_copies "${MOUNTPOINT}"; fi
        # Not before the checkpoint: writing 2 GB to a slow disk takes minutes, and a
        # crash in between left neither the ISO nor a word that it was extracted
        if [[ "${phase_name}" == "iso_extract" ]]; then iso_cleanup; fi

        # Save config after disk phase
        if [[ "${phase_name}" == "disks" ]]; then
            _save_config_to_target
            checkpoint_settle
        fi
    done

    einfo "=== Installation complete ==="

    # At the top: whiptail cuts off what does not fit into the window, without a word
    local complete_msg="PorteuX has been installed successfully!$(left_out_note)\n\n\
Desktop: ${DESKTOP_VARIANT:-kde}\n\
Persistence: ${PERSISTENCE_MODE:-changes}\n\
Boot mode: ${BOOT_MODE:-normal}\n\n\
Default credentials until first boot applies your settings:\n\
  root/toor, guest/guest\n\n\
After reboot:\n\
  - Install more software via the PorteuX App Store (porteux-app-store,\n\
    in the desktop menu) or with .xzm modules.\n\
  - Activate optional modules you downloaded:\n\
    activate /porteux/optional/<module>.xzm\n\
    (or move them to /porteux/modules/ to auto-load at boot)."

    if [[ "${ENABLE_DEVEL_MODULE:-no}" == "yes" || "${ENABLE_MULTILANG_MODULE:-no}" == "yes" \
        || "${ENABLE_MULTILIB_MODULE:-no}" == "yes" ]]; then
        complete_msg+="\n  - Your selected optional modules are in /porteux/optional/\n\
    and need 'activate' before use."
    fi

    dialog_msgbox "Installation Complete" "${complete_msg}"
}

# _execute_phase — Execute a single installation phase
_execute_phase() {
    local phase="$1"

    case "${phase}" in
        preflight)
            preflight_checks
            ;;
        disks)
            # A missing 'disks' checkpoint does NOT mean an empty disk
            if [[ "${_KEEP_DISK}" == "1" ]]; then
                ewarn "Resuming: keeping the partitions of ${TARGET_DISK:-?}, only mounting them"
            else
                einfo "Executing disk plan..."
                # After preflight: only now are all the tools for looking there
                _refuse_used_root
                _confirm_over_finished
                # Not before somebody has agreed to losing what is on the disk, and never on one that is
                # kept: what a hook does to get a disk ready would be done to the installation on it
                maybe_exec 'before_disks'
                disk_execute_plan
            fi
            mount_filesystems
            if [[ "${_KEEP_DISK}" != "1" ]]; then _refuse_used_root mounted; fi
            # Target jest zamontowany — od teraz log leży na dysku, nie na
            # tmpfs live ISO, więc przetrwa reboot i resume.
            log_relocate_to_target
            # Move checkpoints onto the mounted target so resume survives a crash
            # or reboot (reassigns CHECKPOINT_DIR to the disk).
            checkpoint_migrate_to_target
            ;;
        iso_download)
            iso_download
            ;;
        iso_verify)
            iso_verify
            ;;
        iso_extract)
            iso_extract
            ;;
        bootloader)
            bootloader_install
            ;;
        persistence)
            persistence_setup
            ;;
        optional_modules)
            modules_download_optional
            ;;
        system_config)
            system_configure
            ;;
        users)
            system_create_users
            ;;
        umpc_quirks)
            umpc_apply_quirks
            ;;
        finalize)
            system_finalize
            modules_list_installed
            ;;
        *)
            ewarn "Unknown phase: ${phase}"
            ;;
    esac
}

# _derive_esp_partition — Find the ESP of TARGET_DISK when the config names none
#
# Only the ESP. The root used to be guessed too, as the first partition with the
# chosen filesystem, and that can be somebody else's Linux (porteux#7).
_derive_esp_partition() {
    [[ -n "${TARGET_DISK:-}" && -z "${ESP_PARTITION:-}" ]] || return 0
    command -v lsblk &>/dev/null || return 0

    # Prefer the EFI System partition type GUID, else the first vfat partition
    local path fstype parttype
    while read -r path fstype parttype; do
        [[ -n "${path}" && "${parttype,,}" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]] || continue
        ESP_PARTITION="${path}"; break
    done < <(lsblk -lno PATH,FSTYPE,PARTTYPE "${TARGET_DISK}" 2>/dev/null)
    if [[ -z "${ESP_PARTITION:-}" ]]; then
        ESP_PARTITION=$(lsblk -lno PATH,FSTYPE "${TARGET_DISK}" 2>/dev/null | awk '$2=="vfat"{print $1; exit}') || true
    fi
    if [[ -n "${ESP_PARTITION:-}" ]]; then
        export ESP_PARTITION
        einfo "ESP_PARTITION=${ESP_PARTITION}, found on ${TARGET_DISK}"
    fi

    # Nothing to find on an empty disk, and that is not an error: ending on the
    # bare test above returned 1 and set -e stopped every fresh install.
    return 0
}

# _is_finished — does the root directory $1 hold a system this installer has finished?
_is_finished() {
    [[ -e "$1${CHECKPOINT_DIR_SUFFIX}/finalize" ]]
}

# _first_file — Is there anything in the root directory $1 to install over? Prints one file
#
# Any file, also in the subvolumes of a btrfs: Fedora keeps its system in `root`, openSUSE
# in .snapshots. Empty directories are mount points somebody has made. Left out: what is
# mounted below (the ESP, a /home to be kept), the subvolumes of our layout other than
# the root (kept on purpose), and what other systems write to every disk they see.
_first_file() {
    local root="$1" name mnt
    local -a skip=("${root}/lost+found" "${root}/System Volume Information" "${root}/\$RECYCLE.BIN" "${root}/.fseventsd" "${root}/.Spotlight-V100" "${root}/.Trashes")
    local -a layout=() args=()
    IFS=':' read -ra layout <<< "${BTRFS_SUBVOLUMES:-}"
    for name in "${layout[@]}"; do
        if [[ "${name}" == @?* ]]; then skip+=("${root}/${name}"); fi
    done
    while read -r _ mnt _; do
        if [[ "${mnt}" == "${root}"/* ]]; then skip+=("${mnt}"); fi
    done < "${PROC_MOUNTS:-/proc/mounts}"
    for name in "${skip[@]}"; do args+=(-path "${name}" -prune -o); done
    find "${root}" "${args[@]}" ! -type d -print 2>/dev/null | head -1 | sed "s|^${root}/||" || true
}

# _refuse_used_root — The manual scheme does not install over a system
#
# It formats nothing: the phases would run over the system that is there, or the rest of
# an interrupted one would be finished with new settings. Asked twice, before anything is
# done and, with "mounted", again afterwards: into a closed encrypted partition nobody can
# look before it is opened.
_refuse_used_root() {
    [[ "${PARTITION_SCHEME:-auto}" == "manual" && -n "${ROOT_PARTITION:-}" && "${DRY_RUN:-0}" != "1" ]] || return 0
    local file rc=0
    if [[ "${1:-}" == "mounted" ]]; then
        file=$(_first_file "${MOUNTPOINT}")
    else
        # Closed, it is looked into when it is open and mounted
        if [[ "$(fstype_on "${ROOT_PARTITION}")" == "crypto_LUKS" ]]; then return 0; fi
        file=$(with_installed_root "${ROOT_PARTITION}" "${FILESYSTEM:-ext4}" _first_file) || rc=$?
        # Not readable is not empty: mounting it for the installation would replay the
        # journal of a system that is perhaps only hibernated
        if [[ ${rc} -eq 32 ]]; then
            # Nothing on it at all (2 of blkid), and a hook is there to format it: looked into
            # once it is mounted
            local blank=0; blkid -p "${ROOT_PARTITION}" >/dev/null 2>&1 || blank=$?
            if [[ ${blank} -eq 2 ]] && hook_exists before_disks && ! _is_bitlocker "${ROOT_PARTITION}"; then return 0; fi
            die "${ROOT_PARTITION} cannot be looked into, so it is not clear whether a system is on it. Nothing was changed. Format the partition, or mount it once by hand."
        fi
        if [[ -z "${file}" ]] && journal_knows_more "${ROOT_PARTITION}" "$(fstype_on "${ROOT_PARTITION}" "${FILESYSTEM:-ext4}")"; then
            die "${ROOT_PARTITION} was not shut down properly, so it is not clear what is on it. Nothing was changed. Format the partition, or mount it once by hand."
        fi
    fi
    [[ -n "${file}" ]] || return 0
    die "${ROOT_PARTITION} holds a system or other files (${file}), and manual partitioning does not format it. Nothing was changed. To go on with an interrupted installation, run ./install.sh --resume. To install over it, format the partition first."
}

# _finished_systems — What is on the target of this installation, one per line
#
# Only what cannot be ruled out: a finished system, a closed container, a root that
# cannot be mounted, or a disk that cannot be looked at. A dual boot into free space
# erases nothing, but over a finished system it would install a second one.
_finished_systems() {
    local target part fstype list rc free_space=0
    case "${PARTITION_SCHEME:-auto}" in
        auto)      target="${TARGET_DISK:-}" ;;
        dual-boot) target="${ROOT_PARTITION:-${TARGET_DISK:-}}"
                   if [[ -z "${ROOT_PARTITION:-}" ]]; then free_space=1; fi ;;
        *)         target="" ;;
    esac
    [[ -n "${target}" ]] || return 0
    if ! list=$(lsblk -nrpo NAME,FSTYPE "${target}" 2>/dev/null) || [[ -z "${list}" ]]; then
        echo "${target}: cannot be looked at"
        return 0
    fi
    while read -r part fstype; do
        rc=0
        case "${fstype}" in ""|ntfs) if _is_bitlocker "${part}"; then fstype="BitLocker"; fi ;; esac
        case "${fstype}" in
            ""|swap) continue ;;
            BitLocker) rc=33 ;;
            # One active volume says nothing about the others in the group
            LVM2_member) rc=33 ;;
            crypto_LUKS|*_member)
                # Open, it has a child in this list
                if [[ "$(lsblk -nrpo NAME "${part}" 2>/dev/null | wc -l)" -gt 1 ]]; then continue; fi
                rc=33 ;;
            *) with_installed_root "${part}" "${fstype}" _is_finished || rc=$? ;;
        esac
        if [[ ${rc} -eq 0 ]]; then echo "${part}: a finished system"; continue; fi
        # The neighbours of a dual boot are no surprise
        if [[ ${free_space} -eq 1 ]]; then continue; fi
        case "${rc} ${fstype}" in
            33*) echo "${part}: ${fstype}, a system in it cannot be seen" ;;
            "32 ext"[234]|"32 xfs"|"32 btrfs"|"32 f2fs"|"32 vfat") echo "${part}: cannot be mounted to look at it" ;;
        esac
    done <<< "${list}"
}

# _confirm_over_finished — --install erases a finished system only after ERASE
#
# In the wizard the disk was chosen and ERASE typed. --install asks nothing, and at the end
# of an installation the target is unmounted before the last window: a connection lost there
# and the command repeated used to format the system that had just been installed.
_confirm_over_finished() {
    [[ "${MODE:-}" == "install" && "${DRY_RUN:-0}" != "1" ]] || return 0
    local found answer=""
    found=$(_finished_systems)
    [[ -n "${found}" ]] || return 0
    if [[ "${NON_INTERACTIVE:-0}" != "1" ]]; then
        answer=$(dialog_inputbox "Finished System Found" \
            "On the target of this installation there is:\n\n${found}\n\nIf the installation has just ended, the system is ready: leave this empty and reboot.\n\nType ERASE to install all the same:") || answer=""
    fi
    if [[ "${answer}" == "ERASE" ]]; then return 0; fi
    die "The target of this configuration holds a finished system, or one cannot be ruled out: ${found//$'\n'/; }. Nothing was changed. If the installation has just ended, the system is ready: reboot. To install all the same, run the installer without --non-interactive and type ERASE."
}

# _detect_and_handle_resume — Check for previous progress and ask user
# Returns 0 if resuming, 1 if starting fresh
_detect_and_handle_resume() {
    if [[ "${MODE:-}" != "resume" ]]; then
        # Checkpoints in /tmp are from a run that did not get to the disk, so there
        # is nothing to resume: later ones move to the disk being installed.
        rm -rf "${CHECKPOINT_DIR}"
        _adopt_mounted_progress || return 1
    fi

    # List completed checkpoints for display
    local completed_list=""
    local cp_name
    for cp_name in "${CHECKPOINTS[@]}"; do
        if checkpoint_reached "${cp_name}"; then
            completed_list+="  - ${cp_name}\n"
        fi
    done

    local no_means="Choose 'No' to start fresh (all progress will be lost)."
    [[ "${MODE:-}" == "resume" ]] && no_means="Choose 'No' to stop. Nothing will be changed."

    # Non-interactive: default to resume
    local reply=0
    [[ "${NON_INTERACTIVE:-0}" == "1" ]] || dialog_yesno "Resume Installation" \
        "Previous installation progress detected:\n\n${completed_list}\nResume from where it left off?\n\n${no_means}" || reply=$?
    # Esc is not "start fresh", that would format the disk
    if [[ ${reply} -gt 1 ]]; then die "Nothing was changed. To go on with it, run ./install.sh --resume"; fi
    if [[ ${reply} -eq 0 ]]; then
        if [[ "${MODE:-}" != "resume" ]]; then
            # The config of this run knows the partitions only when they were given
            # by hand; --resume reads them from the disk.
            if ! same_device "$(_mounted_root_device)" "${ROOT_PARTITION:-}"; then
                die "To continue it, run ./install.sh --resume - it reads what it needs from the disk. Nothing was changed."
            fi
            _KEEP_DISK=1
        fi
        _validate_and_clean_checkpoints
        return 0
    fi

    # A new installation goes through the wizard, where the disk is chosen and
    # its erasure confirmed. --resume never formats anything.
    if [[ "${MODE:-}" == "resume" ]]; then
        die "Nothing was changed. To install from scratch, run ./install.sh"
    fi
    # Without the checkpoints nothing would say whose files these are
    _refuse_used_root
    checkpoint_clear
    return 1
}

# _validate_and_clean_checkpoints — Forget the phases whose result is not there
_validate_and_clean_checkpoints() {
    local cp_name
    for cp_name in "${CHECKPOINTS[@]}"; do
        if checkpoint_reached "${cp_name}" && ! checkpoint_validate "${cp_name}"; then
            ewarn "Checkpoint '${cp_name}' failed validation — will re-run"
            rm -f "${CHECKPOINT_DIR}/${cp_name}"
        fi
    done
    # On FAT32 the changes are a file that is made anew, so what was written into the old one
    # is gone. Forgotten already here: the first phase looks at these checkpoints to know
    # whether a network is needed.
    if [[ "${PERSISTENCE_MODE:-changes}" == "changes" ]] && target_on_fat && ! checkpoint_reached persistence; then
        for cp_name in "${CHANGES_FILE_PHASES[@]}"; do rm -f "${CHECKPOINT_DIR}/${cp_name}"; done
    fi
}

# _show_phase_status — Show progress bar/info
_show_phase_status() {
    local current="$1" total="$2" desc="$3"
    local percent=$(( (current - 1) * 100 / total ))

    dialog_infobox "Installing" \
        "[${current}/${total}] ${desc}... (${percent}%)"
}
