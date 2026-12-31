#!/usr/bin/env bash
# resume.sh — Find an interrupted installation on the disks and tie its saved
# configuration to the device names of THIS boot (porteux#7)
source "${LIB_DIR}/protection.sh"

# RESUME_FOUND_PARTITION — device holding the root of the interrupted installation
RESUME_FOUND_PARTITION=""
# RESUME_FOUND_FSTYPE — its filesystem
RESUME_FOUND_FSTYPE=""
# RESUME_HAS_CONFIG — was the config file there next to the checkpoints?
RESUME_HAS_CONFIG=0
# RESUME_FSTAB — /etc/fstab of that installation (empty before the fstab phase)
RESUME_FSTAB=""
# RESUME_PROBLEM — why the search ended without an answer (code 3)
RESUME_PROBLEM=""
# RESUME_UNREADABLE — partitions that could not be mounted, so not looked into
RESUME_UNREADABLE=""

# --- Looking at the disks (read-only) ---

# _mount_installed_root — Mount the root of an installed system read-only
#
# Untouched first: this looks at every disk of the computer, and most of what is there
# belongs to others (void#56). Only an interrupted installation of ours is mounted again
# with its journal replayed, because after a power cut part of it is still in there. It
# is recognised without that, see checkpoint_settle. A finished one keeps its
# checkpoints as well, and it may be hibernated: that one is not.
#
# btrfs: subvol=@ first. This installer makes no subvolumes, but another system
# may have them, and its /tmp is not at the top level.
_mount_installed_root() {
    local part="$1" fstype="$2" mp="$3" subvol=""
    if [[ "${fstype}" == "btrfs" ]] && mount_untouched "${part}" "${fstype}" "${mp}" subvol=@; then
        subvol=",subvol=@"
    else
        mount_untouched "${part}" "${fstype}" "${mp}" || return 1
    fi
    if ! _is_resumable "$(get_uuid "${part}" || true)" "${mp}"; then
        _is_half_written "${mp}" || return 0
        _NEEDS_JOURNAL="${part}"
        release_untouched "${mp}" || true
        return 1
    fi
    # A dry run writes nothing, not even the journal of our own installation
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    release_untouched "${mp}" || return 1
    mount -o "ro${subvol}" "${part}" "${mp}" 2>/dev/null
}

# _NEEDS_JOURNAL — the partition _mount_installed_root could not read without its journal
_NEEDS_JOURNAL=""

# _is_half_written — Can the way to our checkpoints not be read in the root directory $1?
#
# Without its journal xfs is as it was in the middle of a change: a directory can be there
# and end with an error when it is opened. That is not "there is nothing" (void#57).
_is_half_written() {
    local path error
    for path in "$1" "$1/tmp" "$1${CHECKPOINT_DIR_SUFFIX}"; do
        error=$(LC_ALL=C ls -A "${path}" 2>&1 >/dev/null) && continue
        [[ "${error}" != *"No such file"* && "${error}" != *"ot a directory"* ]]
        return
    done
    return 1
}

# _replay_journal <partition> <fstype> [its name for the user] — Ask whose it is, and if it is ours, let the kernel
# put it in order. That writes to it, so never without a "yes".
_replay_journal() {
    [[ "${NON_INTERACTIVE:-0}" != "1" && "${DRY_RUN:-0}" != "1" ]] || return 1
    dialog_yesno "Not Shut Down Properly" \
        "${3:-$1} ($2) was not shut down properly, so not everything on it can be seen.\n\nIs the interrupted installation on it? Then its journal has to be\nreplayed, and that writes to the partition.\n\nNo = another system is on it, perhaps a hibernated one. It is left alone." "defaultno" || return 1
    local mp rc=0
    mp=$(mktemp -d "${TMPDIR:-/tmp}/porteux-resume.XXXXXX") || return 1
    RESUME_CHANGED="Only the journal of ${3:-$1} was replayed, as you have allowed."
    mount -o ro "$1" "${mp}" 2>/dev/null || rc=1
    if [[ ${rc} -eq 0 ]]; then umount "${mp}" 2>/dev/null || umount -l "${mp}" 2>/dev/null || true; fi
    rmdir "${mp}" 2>/dev/null || true
    return "${rc}"
}

# _existing_root_mount — Where the root of partition $1 is mounted already
# A btrfs can be mounted several times: only its top level or @ counts, not @home
# that a live desktop has opened.
_existing_root_mount() {
    local target fsroot
    while read -r target fsroot; do
        printf -v target '%b' "${target}"    # a space is written as \x20
        case "${fsroot}" in
            /@) echo "${target}"; return 0 ;;
            /)  if [[ -d "${target}/@" && ! -d "${target}/tmp" ]]; then target+="/@"; fi
                echo "${target}"; return 0 ;;
        esac
    done < <(findmnt -rn -o TARGET,FSROOT -S "$1" 2>/dev/null || true)
    return 1
}

# with_installed_root — Run a function with the root directory of a partition
# Usage: with_installed_root /dev/sdX2 btrfs function [args...]
# The function gets the directory as its last argument. An existing mount is
# used if there is one. Returns 32, as mount does, when it cannot be mounted.
with_installed_root() {
    local part="$1" fstype="$2"
    shift 2

    local mp rc=0
    if mp=$(_existing_root_mount "${part}"); then
        "$@" "${mp}" || rc=$?
        return "${rc}"
    fi

    # The options go by the filesystem, so by the one it has, not by what a config calls it
    fstype=$(fstype_on "${part}" "${fstype}")
    mp=$(mktemp -d "${TMPDIR:-/tmp}/porteux-resume.XXXXXX") || return 32
    if ! _mount_installed_root "${part}" "${fstype}" "${mp}"; then
        rmdir "${mp}" 2>/dev/null || true
        return 32
    fi
    "$@" "${mp}" || rc=$?
    release_untouched "${mp}" || true
    rmdir "${mp}" 2>/dev/null || true
    return "${rc}"
}

# _is_resumable — does this root directory hold an UNFINISHED installation?
#
# Checkpoints alone are not enough. Every system this installer has finished
# still carries them: they sit in /tmp on the disk, hidden under the tmpfs that
# is mounted there at boot. Taking such a disk for an interrupted installation
# would re-run the phases over somebody's daily system.
# $1 — UUID of the filesystem, $2 — its root directory
_is_resumable() {
    local uuid="$1" root="$2" dir="$2${CHECKPOINT_DIR_SUFFIX}" f
    # Only what root has written: /tmp of another system on this machine is open to
    # all of its users, and what is read here steers the install.
    # FAT32 has no owners, only one that whoever mounts it gives to all the files: a PorteuX
    # medium says uid 1000. So it takes a "yes", see _take_candidate.
    local fat=0
    if is_on_fat "${root}"; then fat=1; fi
    [[ -d "${dir}" && ! -L "${dir}" ]] && [[ ${fat} -eq 1 || -O "${dir}" ]] || return 1
    local conf="${root}${CONFIG_ON_TARGET}"
    if [[ -e "${conf}" || -L "${conf}" ]]; then
        [[ -f "${conf}" && ! -L "${conf}" ]] && [[ ${fat} -eq 1 || -O "${conf}" ]] || return 1
        # A config that belongs to another filesystem: copies made by --resume used
        # to stay in /tmp of the system it was run from
        local owner
        owner=$(sed -n "s/^ROOT_UUID='\\([^']*\\)'\$/\\1/p" "${conf}" | head -1)
        [[ -z "${owner}" || "${owner}" == "${uuid}" ]] || return 1
    fi
    if [[ -e "${dir}/finalize" ]]; then return 1; fi
    # `preflight` alone means the run stopped before it touched any disk — such
    # checkpoints lie in /tmp of the system the installer was started from.
    for f in "${dir}"/*; do
        if [[ -f "${f}" && "${f##*/}" != "preflight" ]]; then return 0; fi
    done
    return 1
}

# _is_plain_config — nothing but NAME='value' lines, the way config_save writes them
#
# config_load runs this file as shell code, as root, before anybody has confirmed
# that this is the right disk. A line cut off by a crash does not pass either.
_is_plain_config() {
    local line
    local re="^[A-Z][A-Z0-9_]*=(('[^']*'|\\\\')+|\\\$'([^'\\\\]|\\\\.)*')\$"
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -z "${line}" || "${line}" == \#* || "${line}" =~ ${re} ]] || return 1
    done < "$1"
}

# _copy_resume_data — Bring checkpoints, the config and fstab off the disk
# $1 — UUID of the filesystem, $2 — its root directory
_copy_resume_data() {
    local root="$2"
    # Asked again here: the scan has looked at an earlier mount of it
    _is_resumable "$1" "${root}" || return 1

    # A stale working set must not mix with the one from the disk
    rm -rf "${CHECKPOINT_DIR}"
    mkdir -p "${CHECKPOINT_DIR}"
    cp -a "${root}${CHECKPOINT_DIR_SUFFIX}/." "${CHECKPOINT_DIR}/" || return 1
    # On a FAT32 that a PorteuX medium has mounted they belong to uid 1000. Kept, the owner
    # stopped them on the way back to the disk, and the finished system had no mark of it.
    chown -R "$(id -u):$(id -g)" "${CHECKPOINT_DIR}" || return 1

    RESUME_FSTAB=$(cat "${root}/etc/fstab" 2>/dev/null) || RESUME_FSTAB=""
    RESUME_HAS_CONFIG=0
    # Half a file (a crash while it was written) is no config
    if grep '^TARGET_DISK=' "${root}${CONFIG_ON_TARGET}" >/dev/null 2>&1; then
        # It carries password hashes. A new file, never one that is already there:
        # that could belong to somebody else, or be a link to another place.
        rm -f "${CONFIG_FILE}"
        ( umask 077; cp "${root}${CONFIG_ON_TARGET}" "${CONFIG_FILE}" ) || return 1
        # TARGET_DISK is near the top, so a file cut off further on still has it
        # In a subshell: a value that config_load refuses (older versions let one type
        # "Jan Kowalski" as the login) must lead to the wizard, not end every --resume
        if _is_plain_config "${CONFIG_FILE}" && ( config_load "${CONFIG_FILE}" >/dev/null ); then
            RESUME_HAS_CONFIG=1
        else
            ewarn "The config on the disk cannot be used — working it out from the installed system"
            rm -f "${CONFIG_FILE}"
        fi
    fi
    return 0
}

# _scan_filesystems — Look at every filesystem the kernel can see right now
# Fills _RESUME_CANDIDATES with "partition fstype", adds to RESUME_UNREADABLE and
# changes nothing else.
# shellcheck disable=SC2120  # as in the other installers, where one container is looked at
_scan_filesystems() {
    local part fstype rc unread entry
    local -a list=() dirty=()
    _RESUME_CANDIDATES=()
    # First the whole list: a question asked in the loop must not read from it
    readarray -t list < <(lsblk -lnpo PATH,FSTYPE "$@" 2>/dev/null || true)
    for entry in "${list[@]}"; do
        read -r part fstype <<< "${entry}"
        case "${fstype}" in
            ext4|ext3|xfs|btrfs|vfat) ;;
            *) continue ;;
        esac
        # Never the system this installer is running from
        if findmnt -rn -o TARGET -S "${part}" 2>/dev/null | grep -x '/' >/dev/null; then continue; fi
        rc=0
        _NEEDS_JOURNAL=""
        with_installed_root "${part}" "${fstype}" _is_resumable "$(get_uuid "${part}" || true)" || rc=$?
        if [[ ${rc} -eq 32 && "${_NEEDS_JOURNAL}" == "${part}" ]] && _replay_journal "${part}" "${fstype}" "${1:-${part}}"; then
            rc=0
            with_installed_root "${part}" "${fstype}" _is_resumable "$(get_uuid "${part}" || true)" || rc=$?
        fi
        # A container is closed again after the look, so its partition is named
        unread="${1:-${part}}"
        if [[ ${rc} -eq 0 ]]; then
            _RESUME_CANDIDATES+=("${part} ${fstype}")
        elif [[ ${rc} -eq 1 ]] && ! with_installed_root "${part}" "${fstype}" _has_our_checkpoints && journal_knows_more "${part}" "${fstype}"; then
            dirty+=("${part} ${fstype} ${unread}")
        elif [[ ${rc} -eq 32 && " ${RESUME_UNREADABLE} " != *" ${unread} "* ]]; then
            ewarn "${part} (${fstype}) cannot be mounted, so it is not known what is on it"
            RESUME_UNREADABLE+="${RESUME_UNREADABLE:+ }${unread}"
        fi
    done
    if [[ ${#_RESUME_CANDIDATES[@]} -gt 0 ]]; then return 0; fi

    # Nothing was seen. Before that is the answer: a partition that was not shut down
    # properly can have the checkpoints in its journal only.
    for entry in "${dirty[@]}"; do
        read -r part fstype unread <<< "${entry}"
        if _replay_journal "${part}" "${fstype}" "${unread}"; then
            if with_installed_root "${part}" "${fstype}" _is_resumable "$(get_uuid "${part}" || true)"; then _RESUME_CANDIDATES+=("${part} ${fstype}"); fi
        elif [[ " ${RESUME_DIRTY:-} " != *" ${unread} "* ]]; then
            RESUME_DIRTY+="${RESUME_DIRTY:+ }${unread}"
        fi
    done
    [[ ${#_RESUME_CANDIDATES[@]} -gt 0 ]]
}

# _has_our_checkpoints <root directory> — Finished ones too: then nothing has to be looked for
_has_our_checkpoints() { [[ -d "$1${CHECKPOINT_DIR_SUFFIX}" ]]; }

# _describe_installation — One line about an installation, for the menu
_describe_installation() {
    local host
    host=$(sed -n "s/^HOSTNAME='\([^']*\)'\$/\1/p" "$1${CONFIG_ON_TARGET}" 2>/dev/null | head -1) || host=""
    printf '%s, last step: %s' "${host:-no name}" "$(command ls -t "$1${CHECKPOINT_DIR_SUFFIX}" | head -1)"
}

# _take_candidate — Copy the data of the one installation there is, or ask which
#
# Two are not unusual: choosing another disk in the wizard of --resume leaves the
# first one in place on purpose.
_take_candidate() {
    local entry="${_RESUME_CANDIDATES[0]}" part
    if [[ ${#_RESUME_CANDIDATES[@]} -gt 1 ]]; then
        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            RESUME_PROBLEM="Several interrupted installations were found: ${_RESUME_CANDIDATES[*]%% *}. Run --resume without --non-interactive to choose one."
            return 1
        fi
        local -a items=()
        for entry in "${_RESUME_CANDIDATES[@]}"; do
            part="${entry%% *}"
            items+=("${part}" "$(whole_disk_of "${part}"): $(with_installed_root "${part}" "${entry##* }" _describe_installation || true)")
        done
        if ! part=$(dialog_menu "Several Interrupted Installations" "${items[@]}"); then
            RESUME_PROBLEM="No installation was chosen."
            return 1
        fi
        for entry in "${_RESUME_CANDIDATES[@]}"; do
            if [[ "${entry%% *}" == "${part}" ]]; then break; fi
        done
    fi
    if [[ "${entry##* }" == "vfat" ]]; then
        # Nothing there tells who has written it, and what is read steers the installation
        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            RESUME_PROBLEM="An interrupted installation was found on ${entry%% *}, which is FAT32, and there everybody could have written it. Run --resume without --non-interactive to confirm it."
            return 1
        fi
        if ! dialog_yesno "Is This Your Installation?" \
            "${entry%% *} holds an interrupted installation. It is FAT32, and there\nnothing says who has written a file. What it says steers this\ninstallation, also where the boot loader goes.\n\nHave you started it yourself?" "defaultno"; then
            RESUME_PROBLEM="The installation on ${entry%% *} was not confirmed."
            return 1
        fi
    fi
    if ! with_installed_root "${entry%% *}" "${entry##* }" _copy_resume_data "$(get_uuid "${entry%% *}" || true)"; then
        RESUME_PROBLEM="The installation on ${entry%% *} was found, but its data cannot be read."
        return 1
    fi
    RESUME_FOUND_PARTITION="${entry%% *}"
    RESUME_FOUND_FSTYPE="${entry##* }"
}

# try_resume_from_disk — Scan all partitions for resume data (checkpoints + config)
# Returns: 0 = config + checkpoints found, 1 = only checkpoints, 2 = nothing found,
#          3 = no answer, the reason is in RESUME_PROBLEM
try_resume_from_disk() {
    RESUME_FOUND_PARTITION=""
    RESUME_FOUND_FSTYPE=""
    RESUME_HAS_CONFIG=0
    RESUME_FSTAB=""
    RESUME_PROBLEM=""
    RESUME_UNREADABLE=""
    RESUME_CHANGED="Nothing was changed."
    RESUME_DIRTY=""

    # Without them the scan sees no disks at all, and "nothing found" would be a lie
    local tool
    for tool in lsblk blkid; do
        if ! command -v "${tool}" &>/dev/null; then
            RESUME_PROBLEM="${tool} is not installed on this live system, so the disks cannot be examined. Install it and run --resume again."
            return 3
        fi
    done

    # It can be there and fail: no list is not "nothing on the disks"
    if ! lsblk -lnpo PATH,TYPE >/dev/null 2>&1; then
        RESUME_PROBLEM="The disks could not be listed (lsblk), so it is not known what is on them."
        return 3
    fi

    einfo "Scanning partitions for previous installation data..."

    if _scan_filesystems; then _take_candidate || true; fi
    export RESUME_FOUND_PARTITION RESUME_FOUND_FSTYPE RESUME_HAS_CONFIG

    if [[ -z "${RESUME_FOUND_PARTITION}" ]]; then
        # "Nothing found" is an answer only about what could be looked into
        if [[ -n "${RESUME_UNREADABLE}" ]]; then
            RESUME_PROBLEM="${RESUME_PROBLEM:-No interrupted installation was found.} These partitions could not be mounted: ${RESUME_UNREADABLE}. If it is on one of them, check the filesystem first."
        fi
        if [[ -n "${RESUME_DIRTY}" ]]; then
            RESUME_PROBLEM="${RESUME_PROBLEM:-No interrupted installation was found.} These partitions were not shut down properly, and what was written to them last cannot be seen without changing them: ${RESUME_DIRTY}. If it is on one of them, run --resume again and say so."
        fi
        if [[ -n "${RESUME_PROBLEM}" ]]; then return 3; fi
        ewarn "No previous installation data found on any partition"
        return 2
    fi
    if [[ ${RESUME_HAS_CONFIG} -eq 0 ]]; then
        ewarn "Resume: checkpoints recovered from ${RESUME_FOUND_PARTITION}, but no config there"
        return 1
    fi
    einfo "Resume: config and checkpoints recovered from ${RESUME_FOUND_PARTITION}"
    return 0
}

# --- Device names of this boot ---

# _fstab_uuid — UUID of the first fstab line whose field $1 equals $2
_fstab_uuid() {
    awk -v n="$1" -v v="$2" '$1 ~ /^UUID=/ && $n == v { sub(/^UUID=/, "", $1); print $1; exit }' \
        <<< "${RESUME_FSTAB}"
}

# _devices_with_uuid — every device carrying this filesystem UUID
_devices_with_uuid() {
    local dev type
    while read -r dev type; do
        case "${type}" in rom|loop) continue ;; esac
        if [[ "$(get_uuid "${dev}" || true)" == "$1" ]]; then echo "${dev}"; fi
    done < <(lsblk -lnpo PATH,TYPE 2>/dev/null || true)
}

# _rebase_partition — Give config variable $1 the name its partition has now
# Usage: _rebase_partition VAR "old disk" "new disk" "UUID or empty"
#
# On the disk the installation is on, the partition number is the identity. A
# partition on ANOTHER disk (dual-boot with the ESP on the first drive) has none:
# its old name may belong to a different disk by now, so only its UUID can tell.
_rebase_partition() {
    local var="$1" old_disk="$2" new_disk="$3" uuid="$4"
    local cur="${!var:-}" new
    [[ -n "${cur}" ]] || return 0

    if [[ "$(_partition_to_disk "${cur}")" == "${old_disk}" ]]; then
        new=$(_partition_path "${new_disk}" "${cur##*[!0-9]}")
        if [[ -n "${uuid}" && "$(get_uuid "${new}" || true)" != "${uuid}" ]]; then
            eerror "${var}: ${new} is not the partition the installation used (its UUID is not ${uuid})"
            return 1
        fi
    elif [[ -z "${uuid}" ]]; then
        eerror "${var}: '${cur}' was on another disk than the installation, and nothing says which one it is now"
        return 1
    else
        new=$(_devices_with_uuid "${uuid}")
        if [[ -z "${new}" || "${new}" == *$'\n'* ]]; then
            eerror "${var}: expected one partition with UUID ${uuid}, found: ${new:-none}"
            return 1
        fi
    fi

    if [[ "${new}" != "${cur}" ]]; then ewarn "${var}: ${cur} is ${new} now"; fi
    printf -v "${var}" '%s' "${new}"
    # shellcheck disable=SC2163  # exports the variable NAMED by ${var}
    export "${var}"
}

# _same_slot — can $1 (name in the config) and $2 (found now) be one partition?
# Yes when it is one device under two names (/dev/vg0/root, /dev/disk/by-id/...),
# or when only the disk part of the name differs. Names under /dev/mapper do not
# depend on the order of disks, so there a different name is a different device.
# A config with ROOT_UUID does not get here: it has said whose it is.
_same_slot() {
    [[ -n "$2" ]] || return 1
    same_device "$1" "$2" && return 0
    [[ "$2" != /dev/mapper/* && -n "${2##*[!0-9]}" && "${1##*[!0-9]}" == "${2##*[!0-9]}" ]]
}

# rebase_on_found_partition — Make the recovered config describe THIS boot
#
# The config names devices as they were when the installation started. After a
# reboot with another disk or a USB stick plugged in, /dev/sda can be a different
# disk — and every later step would work on it (porteux#7). The partition the data
# was found on is the only reliable anchor: all names are recomputed from it.
# Returns 1 when the config and the disks do not add up.
rebase_on_found_partition() {
    local found="${RESUME_FOUND_PARTITION:-}" old="${ROOT_PARTITION:-}"
    [[ -n "${found}" ]] || return 1

    # With the UUID of the root recorded, the name does not matter at all: an array
    # or a container opened by hand may be called differently today.
    # Without it (a config of an older installer) the partition number has to match.
    local ours=1
    if [[ -n "${ROOT_UUID:-}" ]]; then
        [[ "$(get_uuid "${found}" || true)" == "${ROOT_UUID}" ]] || ours=0
    else
        _same_slot "${old}" "${found}" || ours=0
    fi
    if [[ ${ours} -eq 0 ]]; then
        eerror "The config says the root is '${old:-unset}', but the installation is on '${found}'"
        return 1
    fi

    local old_disk new_disk esp_uuid swap_uuid
    old_disk=$(_partition_to_disk "${old}")
    new_disk=$(_partition_to_disk "${found}")
    # fstab first; before the fstab phase only the config has them
    esp_uuid=$(_fstab_uuid 2 /boot/efi)
    swap_uuid=$(_fstab_uuid 3 swap)
    if [[ -n "${esp_uuid}" && -n "${ESP_UUID:-}" && "${esp_uuid}" != "${ESP_UUID}" ]]; then
        eerror "The config and fstab name two different ESPs (${ESP_UUID}, ${esp_uuid})"
        return 1
    fi

    if [[ -z "${ESP_PARTITION:-}" ]]; then
        eerror "The config does not say which EFI System Partition the installation uses"
        return 1
    fi
    _rebase_partition ESP_PARTITION "${old_disk}" "${new_disk}" "${esp_uuid:-${ESP_UUID:-}}" || return 1
    if [[ "${SWAP_TYPE:-}" == "partition" ]]; then
        _rebase_partition SWAP_PARTITION "${old_disk}" "${new_disk}" "${swap_uuid:-${SWAP_UUID:-}}" || return 1
    else
        SWAP_PARTITION=""
    fi

    if [[ "${old_disk}" != "${new_disk}" ]]; then
        ewarn "The disk is ${new_disk} now (it was ${old_disk} when the installation started)"
    fi
    ROOT_PARTITION="${found}"
    TARGET_DISK=$(whole_disk_of "${found}")
    # Shrinking was part of the disks phase, which is behind us
    unset SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB
    export ROOT_PARTITION SWAP_PARTITION TARGET_DISK
}

# refresh_detected_oses — Look for the other systems again
#
# The recovered list names partitions of the first boot. Only when there was
# one: after the auto scheme it is empty on purpose. Without a config nobody knows.
refresh_detected_oses() {
    if [[ -n "${DETECTED_OSES_SERIALIZED:-}" || "${RESUME_HAS_CONFIG:-1}" == "0" ]]; then
        WINDOWS_DETECTED=0
        detect_esp
        detect_installed_oses
        # The half-installed system is not "another system"
        unset "DETECTED_OSES[${RESUME_FOUND_PARTITION}]"
        serialize_detected_oses
        LINUX_DETECTED=0
    fi
    deserialize_detected_oses
    scheme_from_neighbours
}

# scheme_from_neighbours — Another system on the disk of the root means dual-boot
#
# The auto scheme erases the whole disk, so it cannot have been that one. One on
# another disk says nothing about how this disk was divided.
scheme_from_neighbours() {
    [[ "${PARTITION_SCHEME:-auto}" == "auto" ]] && declare -p DETECTED_OSES >/dev/null 2>&1 || return 0
    local part disk
    disk=$(whole_disk_of "${ROOT_PARTITION:-}")
    for part in "${!DETECTED_OSES[@]}"; do
        # The half-installed system is not "another system"
        if is_on_partition "${ROOT_PARTITION:-}" "${part}"; then continue; fi
        if same_device "$(whole_disk_of "${part}")" "${disk}"; then
            PARTITION_SCHEME="dual-boot"
            ESP_REUSE="yes"
            export PARTITION_SCHEME ESP_REUSE
            return 0
        fi
    done
    return 0
}

# --- The wizard opened by --resume (porteux#7) ---

# resume_disk — the disk the interrupted installation is on (empty: not resuming)
resume_disk() {
    [[ -n "${RESUME_FOUND_PARTITION:-}" ]] || return 0
    whole_disk_of "${RESUME_FOUND_PARTITION}"
}

# resuming_in_wizard — is the installation being continued, not replaced?
resuming_in_wizard() {
    [[ -n "${RESUME_FOUND_PARTITION:-}" && "${ROOT_PARTITION:-}" == "${RESUME_FOUND_PARTITION}" ]] && \
        same_device "$(resume_disk)" "${TARGET_DISK:-}"
}

# What was read from the installation, before any screen could change it
declare -gA _RESUME_REMEMBERED=()

# resume_remember — Called when --resume opens the wizard, before the first screen
resume_remember() {
    local var
    _RESUME_REMEMBERED=()
    for var in ESP_PARTITION ESP_REUSE SWAP_TYPE SWAP_SIZE_MIB SWAP_PARTITION PARTITION_SCHEME; do
        if [[ -n "${!var+x}" ]]; then _RESUME_REMEMBERED["${var}"]="${!var}"; fi
    done
}

# resume_recall — Put back the remembered values of the variables named
resume_recall() {
    local var
    for var in "$@"; do
        if [[ -n "${_RESUME_REMEMBERED[${var}]+x}" ]]; then
            printf -v "${var}" '%s' "${_RESUME_REMEMBERED[${var}]}"
            # shellcheck disable=SC2163  # exports the variable NAMED by ${var}
            export "${var}"
        else
            unset "${var}"
        fi
    done
}

# _disk_is_ours — Nothing on the disk being resumed but the root, its ESP and swap?
#
# That is what the auto scheme makes. Asked by the partitions, not by the systems found:
# an encrypted one next to it has no name, and its swap is still its own.
_disk_is_ours() {
    [[ "${PARTITION_SCHEME:-auto}" == "auto" ]] || return 1
    local part type fstype list
    list=$(lsblk -lnpo PATH,TYPE,FSTYPE "$(resume_disk)" 2>/dev/null) && [[ -n "${list}" ]] || return 1
    while read -r part type fstype; do
        if [[ "${type}" != "part" || "${fstype}" == "swap" ]]; then continue; fi
        if is_on_partition "${RESUME_FOUND_PARTITION:-}" "${part}" || same_device "${ESP_PARTITION:-}" "${part}"; then continue; fi
        return 1
    done <<< "${list}"
    return 0
}

# _swap_next_to_root — The swap partition on the disk being resumed
# Returns 1 when there is none, or more than one and nobody can tell which.
_swap_next_to_root() {
    local found
    found=$(lsblk -lnpo PATH,FSTYPE "$(resume_disk)" 2>/dev/null | awk '$2 == "swap" { print $1 }') || found=""
    [[ -n "${found}" && "${found}" != *$'\n'* ]] || return 1
    echo "${found}"
}

# resume_keep_layout — What is on the disk decides, not what the wizard asked
# The filesystem screens know nothing about an existing installation.
resume_keep_layout() {
    # "Swap partition" chosen in the wizard means the one that is there: nothing is
    # partitioned any more, and without a name the system was left without swap. Next
    # to another system it can be theirs, so there it takes a "yes".
    if [[ "${SWAP_TYPE:-}" == "partition" && -z "${SWAP_PARTITION:-}" ]]; then
        local swap="" reply=0
        if ! swap=$(_swap_next_to_root); then
            dialog_msgbox "No Swap Partition" \
                "No partition will be created now, and $(resume_disk) has none for swap,\nor more than one. The installation goes on without it;\nto have swap, go back and choose a file." || true
            reply=1
        elif ! _disk_is_ours; then
            dialog_yesno "Swap Partition" \
                "${swap} is the only swap partition on $(resume_disk).\nAnother system on this disk may be using it.\n\nUse it for this one as well?" "defaultno" || reply=$?
            # Esc is not an reply
            if [[ ${reply} -gt 1 ]]; then return 1; fi
        fi
        if [[ ${reply} -eq 0 ]]; then
            SWAP_PARTITION="${swap}"
        else
            SWAP_PARTITION="" SWAP_TYPE="none" SWAP_SIZE_MIB=""
        fi
        export SWAP_PARTITION SWAP_TYPE SWAP_SIZE_MIB
    fi

    FILESYSTEM=$(filesystem_name "${RESUME_FOUND_FSTYPE}")
    export FILESYSTEM
}

# resume_abandon — Another disk was chosen: from here on a new installation
#
# The interrupted one stays exactly as it is, checkpoints included, so --resume
# can still pick it up. Only this machine's copy goes, and the old root is let go
# of — left mounted, it would be taken for the new one.
resume_abandon() {
    einfo "New installation on ${TARGET_DISK:-?}; the one on ${RESUME_FOUND_PARTITION:-?} is left as it is"
    release_mountpoint

    # Back to the usual places, without what an earlier run may have left there
    CHECKPOINT_DIR="${_PLAIN_CHECKPOINT_DIR:-${CHECKPOINT_DIR}}"
    CONFIG_FILE="${_PLAIN_CONFIG_FILE:-${CONFIG_FILE}}"
    rm -rf "${CHECKPOINT_DIR}"
    export CHECKPOINT_DIR
    MODE="full"
    RESUME_FOUND_PARTITION=""
    RESUME_FOUND_FSTYPE=""
    export RESUME_FOUND_PARTITION RESUME_FOUND_FSTYPE
}
