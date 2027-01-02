#!/usr/bin/env bash
# tui/disk_select.sh — Disk selection + partition scheme
source "${LIB_DIR}/protection.sh"

# _opaque_contents — What to say about a partition nobody can look into
# Empty for everything else.
_opaque_contents() {
    case "$1" in
        crypto_LUKS) echo "encrypted data, possibly a whole system" ;;
        LVM2_member) echo "LVM, possibly a whole system" ;;
        BitLocker)   echo "BitLocker, probably Windows" ;;
    esac
}

# _get_partition_info_for_dialog — Build rich partition list with OS info
# Args: disk esp_partition
# Populates: part_items[] (tag, description pairs) and DANGEROUS_PARTITIONS[]
_get_partition_info_for_dialog() {
    local disk="$1" esp_partition="${2:-}"
    part_items=()
    declare -gA DANGEROUS_PARTITIONS=()

    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        local pname psize pfstype plabel
        read -r pname psize pfstype plabel <<< "${line}"
        local pdev="/dev/${pname}"

        # Skip the disk device itself and ESP
        [[ "${pdev}" == "${disk}" ]] && continue
        [[ "${pdev}" == "${esp_partition}" ]] && continue

        # Build description with filesystem and label info
        local desc="${psize}"
        [[ -n "${pfstype}" ]] && desc+=" ${pfstype}"
        [[ -n "${plabel}" ]] && desc+=" \"${plabel}\""

        # Add detected OS info
        if [[ -n "${DETECTED_OSES[${pdev}]:-}" ]]; then
            desc+=" [${DETECTED_OSES[${pdev}]}]"
            DANGEROUS_PARTITIONS["${pdev}"]="${DETECTED_OSES[${pdev}]}"
        elif [[ -n "$(_opaque_contents "${pfstype}")" ]]; then
            # Nobody can see what is inside, and it is always formatted (void#45)
            DANGEROUS_PARTITIONS["${pdev}"]="$(_opaque_contents "${pfstype}")"
            desc+=" [${DANGEROUS_PARTITIONS[${pdev}]}]"
        fi

        part_items+=("${pdev}" "${desc}")
    done < <(lsblk -lno NAME,SIZE,FSTYPE,LABEL "${disk}" 2>/dev/null | tail -n +2)
}

# _shrink_wizard — Interactive wizard for shrinking a partition to make room for PorteuX
# Sets: SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
# Returns: TUI_NEXT on success, TUI_BACK on cancel
_shrink_wizard() {
    local disk="$1" esp_partition="${2:-}"

    # Step 1: Warning about backup
    dialog_msgbox "No Free Space" \
        "There is not enough free space on ${disk} to create a PorteuX partition.\n\n\
To proceed, an existing partition must be shrunk.\n\n\
!!! IMPORTANT: BACK UP YOUR DATA FIRST !!!\n\n\
Shrinking a partition carries a risk of data loss.\n\
Make sure you have a full backup before continuing." || true

    # Step 2: Build list of shrinkable partitions
    local -a shrink_items=()
    local -a shrink_parts=()
    local -a shrink_fstypes=()

    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        local pname psize pfstype plabel
        read -r pname psize pfstype plabel <<< "${line}"
        local pdev="/dev/${pname}"

        # Skip what is not a partition (the disk, an open container, a RAID), ESP, and unshrinkable filesystems
        _partition_number "${pdev}" "${disk}" >/dev/null || continue
        [[ "${pdev}" == "${esp_partition}" ]] && continue
        [[ -z "${pfstype}" ]] && continue
        disk_can_shrink_fstype "${pfstype}" || continue
        if _is_bitlocker "${pdev}"; then continue; fi     # an old blkid calls it NTFS

        # Check resize tools available (skip if missing)
        case "${pfstype}" in
            ntfs) command -v ntfsresize >/dev/null 2>&1 || continue ;;
            ext4) command -v resize2fs >/dev/null 2>&1 || continue ;;
            btrfs) command -v btrfs >/dev/null 2>&1 || continue ;;
        esac

        local desc="${psize} ${pfstype}"
        [[ -n "${plabel}" ]] && desc+=" \"${plabel}\""
        if [[ -n "${DETECTED_OSES[${pdev}]:-}" ]]; then
            desc+=" [${DETECTED_OSES[${pdev}]}]"
        fi

        # First item pre-selected, rest off
        local on_off="off"
        [[ ${#shrink_items[@]} -eq 0 ]] && on_off="on"
        shrink_items+=("${pdev}" "${desc}" "${on_off}")
        shrink_parts+=("${pdev}")
        shrink_fstypes+=("${pfstype}")
    done < <(lsblk -lno NAME,SIZE,FSTYPE,LABEL "${disk}" 2>/dev/null | tail -n +2)

    if [[ ${#shrink_items[@]} -eq 0 ]]; then
        dialog_msgbox "Cannot Shrink" \
            "No shrinkable partitions found on ${disk}.\n\n\
Supported filesystems: NTFS, ext4, btrfs.\n\
XFS cannot be shrunk.\n\n\
Please use manual partitioning instead."
        return "${TUI_BACK}"
    fi

    # Step 3: Select partition to shrink
    local selected_part
    selected_part=$(dialog_radiolist "Select Partition to Shrink" "${shrink_items[@]}") \
        || return "${TUI_BACK}"

    # Find fstype for selected partition
    local selected_fstype=""
    local i
    for (( i = 0; i < ${#shrink_parts[@]}; i++ )); do
        if [[ "${shrink_parts[$i]}" == "${selected_part}" ]]; then
            selected_fstype="${shrink_fstypes[$i]}"
            break
        fi
    done

    # Step 4: OS warning
    if [[ -n "${DETECTED_OSES[${selected_part}]:-}" ]]; then
        local os_name="${DETECTED_OSES[${selected_part}]}"
        dialog_yesno "WARNING: OS Detected" \
            "The partition ${selected_part} contains:\n\n\
  ${os_name}\n\n\
Shrinking this partition will resize the filesystem.\n\
Data should be preserved, but there is always a risk.\n\n\
Are you sure you want to shrink this partition?" "defaultno" \
            || return "${TUI_BACK}"
    fi

    # NTFS-specific: warn about hibernation/fast startup
    if [[ "${selected_fstype}" == "ntfs" ]]; then
        dialog_msgbox "NTFS Warning" \
            "Before shrinking an NTFS partition:\n\n\
1. Disable Windows Fast Startup\n\
   (Settings > Power > Fast Startup > OFF)\n\
2. Disable hibernation (powercfg /h off)\n\
3. Perform a clean shutdown (not hibernate)\n\
4. Run chkdsk on Windows first\n\n\
Failure to do so may cause data loss." || true
    fi

    # Step 5: Get sizes
    local total_mib used_mib
    total_mib=$(disk_get_partition_size_mib "${selected_part}")
    used_mib=$(disk_get_partition_used_mib "${selected_part}" "${selected_fstype}")

    # Safety margin: 1 GiB above used
    local safety_margin=1024
    local min_part_size=$(( used_mib + safety_margin ))

    if [[ ${total_mib} -le ${min_part_size} ]]; then
        dialog_msgbox "Cannot Shrink" \
            "Partition ${selected_part} cannot be shrunk further.\n\n\
Total: ${total_mib} MiB\n\
Used:  ${used_mib} MiB\n\
Minimum (used + 1 GiB safety): ${min_part_size} MiB\n\n\
There is not enough room to free space for PorteuX."
        return "${TUI_BACK}"
    fi

    local max_void_mib=$(( total_mib - min_part_size ))

    # Default: half available or 20 GiB, whichever is smaller
    local default_void=20480
    if [[ $(( max_void_mib / 2 )) -lt ${default_void} ]]; then
        default_void=$(( max_void_mib / 2 ))
    fi
    # Clamp to minimum
    if [[ ${default_void} -lt ${PORTEUX_MIN_SIZE_MIB} ]]; then
        default_void=${PORTEUX_MIN_SIZE_MIB}
    fi

    # Step 6: Ask for PorteuX size
    local void_size_mib
    while true; do
        void_size_mib=$(dialog_inputbox "Space for PorteuX (MiB)" \
            "How much space to free for PorteuX?\n\n\
Partition: ${selected_part} (${selected_fstype})\n\
Total:     ${total_mib} MiB\n\
Used:      ${used_mib} MiB\n\
Maximum:   ${max_void_mib} MiB\n\
Minimum:   ${PORTEUX_MIN_SIZE_MIB} MiB (10 GiB)\n\n\
Enter size in MiB:" \
            "${default_void}") || return "${TUI_BACK}"

        # Validate input is a number
        if [[ ! "${void_size_mib}" =~ ^[0-9]+$ ]]; then
            dialog_msgbox "Invalid Input" "Please enter a number (MiB)." || true
            continue
        fi

        if [[ ${void_size_mib} -lt ${PORTEUX_MIN_SIZE_MIB} ]]; then
            dialog_msgbox "Too Small" \
                "Minimum size for PorteuX is ${PORTEUX_MIN_SIZE_MIB} MiB (10 GiB)." || true
            continue
        fi

        if [[ ${void_size_mib} -gt ${max_void_mib} ]]; then
            dialog_msgbox "Too Large" \
                "Maximum available space is ${max_void_mib} MiB.\n\
(Total ${total_mib} - Used ${used_mib} - 1 GiB safety margin)" || true
            continue
        fi

        break
    done

    local new_part_size=$(( total_mib - void_size_mib ))

    # Step 7: Confirmation
    dialog_yesno "Confirm Shrink" \
        "Shrink plan:\n\n\
  Partition:    ${selected_part} (${selected_fstype})\n\
  Current size: ${total_mib} MiB\n\
  New size:     ${new_part_size} MiB\n\
  Freed space:  ${void_size_mib} MiB (for PorteuX)\n\n\
Proceed with shrink?" "defaultno" \
        || return "${TUI_BACK}"

    # Export results
    SHRINK_PARTITION="${selected_part}"
    SHRINK_PARTITION_FSTYPE="${selected_fstype}"
    SHRINK_NEW_SIZE_MIB="${new_part_size}"
    export SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB

    return "${TUI_NEXT}"
}

# _keep_resumed_disk — Go on with the installation --resume has found on disk $1
#
# Its partitions exist and nothing is going to be formatted, so there is no scheme
# to choose and nothing to confirm with ERASE. Only the ESP may be unknown: it is
# read from fstab, which an early crash leaves unwritten.
_keep_resumed_disk() {
    local disk="$1" esp
    # As they were read from the installation, whatever was picked in between or
    # came with a preset
    resume_recall ESP_PARTITION ESP_REUSE SWAP_PARTITION PARTITION_SCHEME
    ROOT_PARTITION="${RESUME_FOUND_PARTITION}"
    unset SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB

    if [[ -z "${ESP_PARTITION:-}" ]]; then
        # fstab names an ESP that is not here: another one is no replacement, the
        # installed system would go on looking for the first
        local wanted
        wanted=$(_fstab_uuid 2 /boot/efi)
        if [[ -n "${wanted}" ]]; then
            dialog_msgbox "ESP Not Connected" \
                "The installation on ${disk} uses an EFI System Partition with\nUUID ${wanted}, which is not on any connected disk.\n\nConnect that disk and run ./install.sh --resume again." || true
            return 1
        fi
        local -a here=() items=()
        for esp in "${ESP_PARTITIONS[@]}"; do
            items+=("${esp}" "EFI System Partition")
            if same_device "$(whole_disk_of "${esp}")" "${disk}"; then here+=("${esp}"); fi
        done
        if [[ ${#here[@]} -eq 1 ]]; then
            ESP_PARTITION="${here[0]}"
        elif [[ ${#items[@]} -gt 0 ]]; then
            ESP_PARTITION=$(dialog_menu "Which ESP Does This Installation Use?" "${items[@]}") || return 1
        else
            dialog_msgbox "No ESP Found" \
                "The installation on ${disk} cannot be continued: there is no\nEFI System Partition. To start again, run ./install.sh" || true
            return 1
        fi
    fi
    if ! same_device "$(whole_disk_of "${ESP_PARTITION}")" "${disk}"; then
        PARTITION_SCHEME="dual-boot"
        ESP_REUSE="yes"
    fi
    PARTITION_SCHEME="${PARTITION_SCHEME:-auto}"
    export ROOT_PARTITION PARTITION_SCHEME ESP_PARTITION ESP_REUSE
    scheme_from_neighbours

    # Known from fstab: a preset must not turn it into something else. Not known, but
    # this disk was divided by the auto scheme: a swap partition on it was asked for.
    if [[ -n "${_RESUME_REMEMBERED[SWAP_TYPE]:-}" ]]; then
        resume_recall SWAP_TYPE SWAP_SIZE_MIB
    elif [[ -z "${SWAP_TYPE:-}${SWAP_PARTITION:-}" ]] && _disk_is_ours; then
        local swap
        if swap=$(_swap_next_to_root); then
            SWAP_TYPE="partition" SWAP_PARTITION="${swap}"
            export SWAP_TYPE SWAP_PARTITION
        fi
    fi

    dialog_msgbox "Resuming" \
        "The interrupted installation on ${disk} will be continued.\n\n\
Root: ${ROOT_PARTITION}\nEFI:  ${ESP_PARTITION}\n\n\
No partition will be created or formatted. The answer\n\
about the filesystem is taken from the disk." || true
    einfo "Resuming on ${disk}: root ${ROOT_PARTITION}, ESP ${ESP_PARTITION}"
    return 0
}

screen_disk_select() {
    # Build disk list for dialog
    local -a disk_items=()
    local entry
    for entry in "${AVAILABLE_DISKS[@]}"; do
        local name size model tran
        IFS='|' read -r name size model tran <<< "${entry}"
        disk_items+=("/dev/${name}" "${size} ${model} (${tran})")
    done

    if [[ ${#disk_items[@]} -eq 0 ]]; then
        dialog_msgbox "No Disks" "No suitable disks found. Cannot continue."
        return "${TUI_ABORT}"
    fi

    # Select target disk
    local selected_disk
    selected_disk=$(dialog_menu "Select Target Disk" "${disk_items[@]}") \
        || return "${TUI_BACK}"

    TARGET_DISK="${selected_disk}"
    export TARGET_DISK

    # Opened by --resume: the disk decides between going on and starting anew
    local found_disk
    found_disk=$(resume_disk)
    if [[ -n "${found_disk}" ]]; then
        if same_device "${TARGET_DISK}" "${found_disk}"; then
            _keep_resumed_disk "${found_disk}" || return "${TUI_BACK}"
            return "${TUI_NEXT}"
        fi
        dialog_yesno "Different Disk" \
            "The interrupted installation is on ${found_disk}.\n\n\
Choosing ${TARGET_DISK} starts a NEW installation there.\n\
The one on ${found_disk} will be left as it is.\n\n\
Install on ${TARGET_DISK}?" \
            || return "${TUI_BACK}"
        # Read from the other disk; nothing of it applies here
        unset ROOT_UUID ESP_UUID SWAP_UUID
    fi

    # Partition scheme — offer dual-boot if Windows OR Linux detected
    local scheme
    local size_note=""
    if ! is_efi; then
        scheme="auto"
        local problem
        problem=$(PARTITION_SCHEME=auto bios_problem)
        dialog_msgbox "BIOS Mode" "${problem:-${BIOS_WHOLE_DISK}}" || true
        if [[ -n "${problem}" ]]; then return "${TUI_BACK}"; fi
        size_note=$(bios_size_note)
    elif [[ "${WINDOWS_DETECTED:-0}" == "1" || "${LINUX_DETECTED:-0}" == "1" ]]; then
        local dualboot_desc="Dual-boot (reuse existing ESP)"
        [[ "${WINDOWS_DETECTED:-0}" == "1" ]] && dualboot_desc="Dual-boot with Windows (reuse existing ESP)"
        [[ "${LINUX_DETECTED:-0}" == "1" && "${WINDOWS_DETECTED:-0}" == "1" ]] && \
            dualboot_desc="Dual-boot with Windows + Linux (reuse existing ESP)"
        [[ "${LINUX_DETECTED:-0}" == "1" && "${WINDOWS_DETECTED:-0}" != "1" ]] && \
            dualboot_desc="Dual-boot with Linux (reuse existing ESP)"

        scheme=$(dialog_menu "Partition Scheme" \
            "dual-boot"  "${dualboot_desc}" \
            "auto"       "Auto-partition entire disk (DESTROYS ALL DATA)" \
            "manual"     "Manual partitioning (advanced)") \
            || return "${TUI_BACK}"
    else
        scheme=$(dialog_menu "Partition Scheme" \
            "auto"   "Auto-partition entire disk (DESTROYS ALL DATA)" \
            "manual" "Manual partitioning (advanced)") \
            || return "${TUI_BACK}"
    fi

    # Decided before anything else: the auto scheme has its own question about
    # erasing the disk, and falling back to it later went past that question.
    if [[ "${scheme}" == "dual-boot" && -z "${WINDOWS_ESP:-}" && -z "${ESP_PARTITIONS[*]:-}" ]]; then
        dialog_msgbox "No ESP Found" \
            "No existing ESP found. Falling back to auto-partition." || true
        scheme="auto"
    fi

    PARTITION_SCHEME="${scheme}"
    export PARTITION_SCHEME

    # Every scheme asks for these again or plans them itself, so an answer from
    # an earlier pass must not survive: a partition the user refused to ERASE
    # would be formatted after choosing "new", and an old shrink would run on
    # whatever has that number on the disk selected now. unset, not "":
    # config_save writes empty values too.
    unset ROOT_PARTITION SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB \
        SWAP_PARTITION ESP_PARTITION

    case "${scheme}" in
        dual-boot)
            # Reuse existing ESP
            if [[ -n "${WINDOWS_ESP:-}" ]] && \
               ! same_device "$(whole_disk_of "${WINDOWS_ESP}")" "${found_disk}"; then
                ESP_PARTITION="${WINDOWS_ESP}"
            else
                # Let user pick ESP. One on the disk of an interrupted installation
                # is never taken silently: our boot loader directory on it would
                # replace the one that installation has.
                local -a esp_items=()
                local esp esp_desc
                for esp in "${ESP_PARTITIONS[@]}"; do
                    esp_desc="EFI System Partition on $(whole_disk_of "${esp}")"
                    if same_device "$(whole_disk_of "${esp}")" "${found_disk}"; then
                        esp_desc+=" - the boot loader of the INTERRUPTED installation will be replaced"
                    fi
                    esp_items+=("${esp}" "${esp_desc}")
                done
                ESP_PARTITION=$(dialog_menu "Select ESP" "${esp_items[@]}") \
                    || return "${TUI_BACK}"
            fi
            ESP_REUSE="yes"
            export ESP_PARTITION ESP_REUSE

            # For dual-boot, select the partition for root
            local -a part_items=()
            _get_partition_info_for_dialog "${TARGET_DISK}" "${ESP_PARTITION}"

            if [[ ${#part_items[@]} -gt 0 ]]; then
                local use_existing
                use_existing=$(dialog_menu "Root Partition" \
                    "new"      "Create new partition in free space" \
                    "existing" "Use existing partition") \
                    || return "${TUI_BACK}"

                if [[ "${use_existing}" == "existing" ]]; then
                    ROOT_PARTITION=$(dialog_menu "Select Root Partition" "${part_items[@]}") \
                        || return "${TUI_BACK}"

                    # Warn if selected partition has a detected OS
                    if [[ -n "${DANGEROUS_PARTITIONS[${ROOT_PARTITION}]:-}" ]]; then
                        local os_name="${DANGEROUS_PARTITIONS[${ROOT_PARTITION}]}"

                        dialog_msgbox "WARNING: Existing OS Detected" \
                            "!!! DANGER !!!\n\n\
The partition you selected contains:\n\n\
  ${ROOT_PARTITION}: ${os_name}\n\n\
Formatting this partition will PERMANENTLY DESTROY\n\
this operating system and ALL its data.\n\n\
Type ERASE in the next dialog to confirm."

                        local erase_confirm
                        erase_confirm=$(dialog_inputbox "Confirm Destruction" \
                            "Type ERASE to confirm destruction of ${os_name} on ${ROOT_PARTITION}:" \
                            "") || return "${TUI_BACK}"

                        if [[ "${erase_confirm}" != "ERASE" ]]; then
                            dialog_msgbox "Cancelled" \
                                "Partition selection cancelled. You typed: '${erase_confirm}'"
                            return "${TUI_BACK}"
                        fi
                    fi

                    export ROOT_PARTITION
                else
                    # "Create new" — check free space, launch shrink wizard if needed
                    local free_mib
                    free_mib=$(disk_get_free_space_mib "${TARGET_DISK}")
                    if [[ ${free_mib} -lt ${PORTEUX_MIN_SIZE_MIB} ]]; then
                        _shrink_wizard "${TARGET_DISK}" "${ESP_PARTITION}" \
                            || return "${TUI_BACK}"
                    fi
                fi
            fi
            ;;
        auto)
            ESP_REUSE="no"
            export ESP_REUSE

            dialog_yesno "WARNING: Data Destruction" \
                "Auto-partitioning will DESTROY ALL DATA on:\n\n  ${TARGET_DISK}${size_note:+\n\n${size_note}}\n\nAre you sure?" "defaultno" \
                || return "${TUI_BACK}"
            ;;
        manual)
            dialog_msgbox "Manual Partitioning" \
                "You will be dropped to a shell for manual partitioning.\n\n\
Required partitions:\n\
  1. ESP (EFI System Partition) — at least 512 MiB, vfat\n\
  2. Root partition — your choice of filesystem\n\
  3. (Optional) Swap partition\n\n\
After partitioning, type 'exit' to return.\n\
You will then be asked to specify partition paths."

            PS1="(porteux-partition) \w \$ " bash --norc --noprofile || true

            ESP_PARTITION=$(dialog_inputbox "ESP Partition" \
                "Enter the path to the ESP partition:" \
                "/dev/${TARGET_DISK##*/}1") || return "${TUI_BACK}"
            ROOT_PARTITION=$(dialog_inputbox "Root Partition" \
                "Enter the path to the root partition:" \
                "/dev/${TARGET_DISK##*/}2") || return "${TUI_BACK}"

            local answer=0
            dialog_yesno "Swap Partition" "Did you create a swap partition?" || answer=$?
            # Esc goes back
            if [[ ${answer} -gt 1 ]]; then return "${TUI_BACK}"; fi
            if [[ ${answer} -eq 0 ]]; then
                SWAP_PARTITION=$(dialog_inputbox "Swap Partition" \
                    "Enter the path to the swap partition:" \
                    "/dev/${TARGET_DISK##*/}3") || return "${TUI_BACK}"
                export SWAP_PARTITION
            fi

            answer=0
            dialog_yesno "ESP Reuse" \
                "Is this an existing ESP with other bootloaders? (e.g., Windows)" || answer=$?
            if [[ ${answer} -gt 1 ]]; then return "${TUI_BACK}"; fi
            if [[ ${answer} -eq 0 ]]; then ESP_REUSE="yes"; else ESP_REUSE="no"; fi

            export ESP_PARTITION ROOT_PARTITION ESP_REUSE
            ;;
    esac

    einfo "Disk: ${TARGET_DISK}, Scheme: ${PARTITION_SCHEME}"
    return "${TUI_NEXT}"
}
