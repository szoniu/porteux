#!/usr/bin/env bash
# bootloader.sh — Bootloader installation for PorteuX (syslinux/GRUB)
source "${LIB_DIR}/protection.sh"

# _umpc_kernel_cmdline — Echo the UMPC panel-rotation kernel parameters when a
# UMPC with a rotated portrait panel was detected, otherwise echo nothing.
# Shared by both bootloader paths (syslinux APPEND for BIOS, GRUB linux line
# for EFI) so first boot — GRUB menu, fbcon console, SDDM/Plasma/GNOME —
# displays the right way up. fbcon=rotate handles the early console; the
# video=...:panel_orientation override is consumed by KMS-aware compositors.
_umpc_kernel_cmdline() {
    if [[ "${UMPC_DETECTED:-0}" == "1" ]] && [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
        printf 'fbcon=rotate:%s video=%s:panel_orientation=%s' \
            "${UMPC_FBCON_ROTATE}" "${UMPC_VIDEO_CONNECTOR}" "${UMPC_PANEL_ORIENTATION}"
    fi
}

# bootloader_install — Install and configure the bootloader
bootloader_install() {
    local target="${MOUNTPOINT:?MOUNTPOINT not set}"

    einfo "Installing bootloader..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would install bootloader"
        return 0
    fi

    if is_efi; then
        _bootloader_install_efi
    else
        _bootloader_install_bios
    fi

    einfo "Bootloader installation complete"
}

# _bootloader_install_efi — Configure EFI boot using the ISO's bundled EFI
# syslinux. PorteuX up to 2.x ships NO GRUB (3.0 does, see below): iso/EFI/BOOT/ contains bootx64.efi + *.c32 +
# ldlinux.e64 + syslinux.cfg, and that syslinux.cfg does
# `INCLUDE ../../boot/syslinux/porteux.cfg`. The INCLUDE path is relative to the
# loader, so the ESP must hold BOTH /EFI/BOOT and /boot/syslinux. All boot config
# lives in porteux.cfg — the single source of truth shared with the BIOS path.
_bootloader_install_efi() {
    local target="${MOUNTPOINT}"
    local esp="${target}/boot/efi"

    einfo "Configuring EFI boot (syslinux)..."

    if [[ ! -d "${target}/EFI/BOOT" ]]; then
        ewarn "No /EFI/BOOT in extracted ISO — EFI boot may need manual setup"
        return 0
    fi

    mkdir -p "${esp}"

    # Loader + its INCLUDE target must both sit on the ESP. Use `cp -rL` (NOT
    # `cp -a`): the ESP is FAT32, which has no Unix ownership/perms, so -a's
    # --preserve=all fails with "Operation not permitted". -L dereferences any
    # symlinks (FAT32 can't store them).
    try "Copying EFI boot files" cp -rL "${target}/EFI" "${esp}/"
    if [[ -d "${target}/boot/syslinux" ]]; then
        mkdir -p "${esp}/boot"
        # Copy ONLY boot/syslinux (the INCLUDE target). Copying all of
        # ${target}/boot/. recurses into the ESP mountpoint itself
        # (${target}/boot/efi) — cp rejects "copy a directory into itself".
        try "Copying boot files to ESP" cp -rL "${target}/boot/syslinux" "${esp}/boot/"
    fi

    # PorteuX 3.0 replaced syslinux with GRUB. Its bootx64.efi carries only the
    # fat, ext2 and iso9660 modules, so a kernel left on a btrfs or xfs root is
    # out of reach and the firmware ends at a "grub>" prompt. The loader looks
    # for /boot/porteux/initrd.zst on any readable device — give it the ESP.
    if [[ -d "${target}/boot/grub" ]]; then
        mkdir -p "${esp}/boot"
        local -a boot_dirs=("${target}/boot/porteux")
        # The loader reads boot/porteux/porteux.cfg; grub.cfg is there for Ventoy. On a
        # shared ESP it can be the menu of another system.
        if [[ ! -e "${esp}/boot/grub/grub.cfg" ]] || _is_porteux_grub_cfg "${esp}/boot/grub/grub.cfg"; then
            boot_dirs+=("${target}/boot/grub")
        else
            ewarn "boot/grub/grub.cfg on the ESP belongs to another system — left alone"
        fi
        try "Copying kernel, initrd and boot config to ESP" cp -rL "${boot_dirs[@]}" "${esp}/boot/"
    fi

    # Apply persistence + default boot mode + UMPC quirks to the cfg the firmware
    # actually reads (the one on the ESP) AND to the copy left on the data
    # partition. Keeping both in sync matters: the on-disk copy is what a rescue
    # boot, a BIOS fallback or `--fix-persistence` inspects, and a stale copy
    # there (upstream's changes=EXIT:) reads like the install lost persistence.
    _apply_boot_config "${esp}"
    _apply_boot_config "${target}"

    # Register a firmware boot entry (best-effort; the removable-media fallback
    # path /EFI/BOOT/bootx64.efi boots even without it).
    _configure_efi_boot_entry
}

# _configure_efi_boot_entry — Create EFI boot entry using efibootmgr
_configure_efi_boot_entry() {
    if ! command -v efibootmgr &>/dev/null; then
        ewarn "efibootmgr not available, skipping EFI boot entry creation"
        return 0
    fi

    # Best-effort only: the removable-media fallback /EFI/BOOT/bootx64.efi boots
    # even without a firmware entry. Don't abort the whole install if we don't
    # know the ESP partition (e.g. on a resume that couldn't recover it).
    if [[ -z "${ESP_PARTITION:-}" ]]; then
        ewarn "ESP_PARTITION unknown — skipping firmware boot entry (removable-media fallback will boot)"
        return 0
    fi
    local esp_part="${ESP_PARTITION}"
    local part_num
    part_num=$(echo "${esp_part}" | sed 's/.*[^0-9]\([0-9]*\)$/\1/')
    local disk
    disk=$(_partition_to_disk "${esp_part}")

    try "Creating EFI boot entry" efibootmgr \
        --create \
        --disk "${disk}" \
        --part "${part_num}" \
        --loader "\\EFI\\BOOT\\bootx64.efi" \
        --label "PorteuX" \
        --quiet 2>/dev/null || true

    einfo "EFI boot entry created"
}

# _bootloader_install_bios — Install syslinux for BIOS systems
_bootloader_install_bios() {
    local target="${MOUNTPOINT}"
    local disk="${TARGET_DISK:?TARGET_DISK not set}"

    einfo "Configuring syslinux for BIOS boot..."

    # PorteuX ISO includes syslinux configuration
    if [[ -d "${target}/boot/syslinux" ]]; then
        einfo "Syslinux configuration found in ISO"

        # Install syslinux MBR (if available)
        if command -v syslinux &>/dev/null; then
            # Install syslinux to the partition
            try "Installing syslinux" syslinux --install "${ROOT_PARTITION}"

            # Install MBR
            local mbr_bin=""
            local mbr_search=(
                "/usr/lib/syslinux/bios/mbr.bin"
                "/usr/share/syslinux/mbr.bin"
                "/usr/lib/syslinux/mbr/mbr.bin"
            )
            local p
            for p in "${mbr_search[@]}"; do
                if [[ -f "${p}" ]]; then
                    mbr_bin="${p}"
                    break
                fi
            done

            if [[ -n "${mbr_bin}" ]]; then
                try "Installing syslinux MBR" dd bs=440 count=1 conv=notrunc if="${mbr_bin}" of="${disk}"
                einfo "Syslinux MBR installed from ${mbr_bin}"
            else
                ewarn "syslinux MBR binary not found — MBR may need manual installation"
            fi
        elif command -v extlinux &>/dev/null; then
            # extlinux as fallback
            try "Installing extlinux" extlinux --install "${target}/boot/syslinux"
            einfo "extlinux installed"
        else
            ewarn "Neither syslinux nor extlinux found"
            ewarn "You may need to install syslinux manually"
        fi

        _apply_boot_config "${target}"
    else
        ewarn "No syslinux directory found in ISO — bootloader may need manual setup"
    fi
}

# _is_porteux_grub_cfg — is every entry of this grub.cfg one of PorteuX?
_is_porteux_grub_cfg() {
    grep -E '^[[:space:]]*linux[[:space:]]+/boot/porteux/' "$1" >/dev/null 2>&1 &&
        ! grep -E '^[[:space:]]*(linux|linuxefi|chainloader)[[:space:]]' "$1" | grep -v '/boot/porteux/' >/dev/null
}

# _apply_boot_config — The choices of the wizard in every boot config under $1
#
# The GRUB of PorteuX 3.0 reads boot/porteux/porteux.cfg next to the kernel; the ISO has
# a boot/grub/grub.cfg too, for Ventoy. Older releases have only boot/syslinux.
_apply_boot_config() {
    local cfg found=0
    for cfg in "$1/boot/grub/grub.cfg" "$1/boot/porteux/porteux.cfg" "$1/boot/syslinux/porteux.cfg"; do
        [[ -f "${cfg}" ]] || continue
        if [[ "${cfg}" == */grub.cfg ]] && ! _is_porteux_grub_cfg "${cfg}"; then continue; fi
        _rewrite_boot_config "${cfg}"; found=1
    done
    if [[ ${found} -eq 0 ]]; then ewarn "No boot config under $1/boot — persistence and boot mode not applied"; fi
}

# _other_systems_here — Is there another system on this computer, or something that cannot
# be looked into?
#
# Looked for now, not taken from the config: that one can be from before the disk was
# erased, and --install and --resume may have no list at all.
_other_systems_here() {
    (
        local part fstype list
        if declare -F detect_installed_oses >/dev/null; then detect_installed_oses >/dev/null 2>&1 || true; fi
        for part in "${!DETECTED_OSES[@]}" ${UNREADABLE_PARTITIONS:-}; do
            if ! same_device "${part}" "${ROOT_PARTITION:-}"; then exit 0; fi
        done
        # Encrypted, or a part of something bigger: whole systems are in there, with a
        # /boot next to them that can be mounted. No list: better one line too many.
        list=$(lsblk -lnpo PATH,FSTYPE 2>/dev/null) || exit 0
        while read -r part fstype; do
            case "${fstype}" in crypto_LUKS|LVM2_member|BitLocker|linux_raid_member) exit 0 ;; esac
        done <<< "${list}"
        exit 1
    )
}

# _leave_disks_alone_params — Boot parameters that keep PorteuX away from other disks
#
# The first stage of PorteuX (finit) mounts every partition it finds for writing, at every
# start. Under a hibernated system that destroys its files. "noauto" does not help, that
# stage does not ask for it; "nohd" does, and then it has to be told where it is itself.
# Measured with 3.0 (30.12.2026); what older releases do is not known.
_leave_disks_alone_params() {
    local uuid
    [[ -f "${MOUNTPOINT}/boot/porteux/initrd.zst" && "${DRY_RUN:-0}" != "1" ]] || return 0
    _other_systems_here || return 0
    uuid=$(get_uuid "${ROOT_PARTITION:-}") || uuid=""
    if [[ -z "${uuid}" ]]; then
        ewarn "The root partition has no UUID: PorteuX will mount the disks of other systems for writing at every start"
        return 0
    fi
    echo "nohd from=UUID:${uuid}"
}

# _rewrite_boot_config — Apply persistence, default boot mode, and UMPC panel
# rotation to PorteuX's syslinux config (porteux.cfg) in one awk pass.
#
# Grounded in the real upstream porteux.cfg (verified against
# github.com/porteux/porteux iso/boot/syslinux/porteux.cfg), which:
#   - ships NO `DEFAULT` directive (it relies on first-label autoboot), and the
#     labels are: graphical / fresh / copy2ram / text / text-fresh (no "normal");
#   - puts `changes=EXIT:/porteux` on `graphical` ONLY. `copy2ram` is bare
#     (`APPEND copy2ram kvm.enable_virt_at_load=0`) and `text` is bare too —
#     neither carries any changes= at all.
# So we: emit a real `DEFAULT <label>` for the chosen BOOT_MODE; for persistence
# `changes` put changes=/<base> (plain folder mode — continuous save for a
# permanent install, unlike upstream's live-only EXIT: buffer) on EVERY
# persistent label, not just the default one; for `none` strip changes= from
# every label (truly immutable); and prepend the UMPC rotation cmdline to every
# APPEND. The pass is idempotent (safe on resume).
#
# WHY every label and not just DEFAULT: the installed system's whole
# configuration — user accounts (rc.porteux-setup), passwords, hostname, locale,
# sudoers/polkit drop-ins and /usr/local/bin/porteux-update-modules — lives in
# the AUFS overlay under /porteux/changes. A label without `changes=` boots a
# system where none of it exists (root back to the stock `toor`, helper missing
# → "porteux-update-modules: command not found"). That bites exactly when the
# user follows the documented base-upgrade route: pick `Copy To RAM` from the
# boot menu to free the on-disk modules. The `fresh` labels are the deliberate
# exception — `baseonly norootcopy` means "stateless by design".
_rewrite_boot_config() {
    local cfg="$1"
    einfo "Updating boot configuration: ${cfg}"

    # Map BOOT_MODE to a label that actually exists in porteux.cfg.
    local deflabel
    case "${BOOT_MODE:-normal}" in
        text)     deflabel="text" ;;
        copy2ram) deflabel="copy2ram" ;;
        fresh)    deflabel="fresh" ;;
        *)        deflabel="graphical" ;;
    esac

    local persist="${PERSISTENCE_MODE:-changes}"
    # Permanent install → plain folder mode (continuous save, survives reboot/crash,
    # loads the pre-seeded /porteux/changes at boot). NOT EXIT: — that's upstream's
    # LIVE-USB default (RAM buffer, saved only at clean shutdown) and would drop the
    # pre-seeded user/system config and any unsaved changes. (FAT32 ESP/root would
    # need a .dat container instead — folder mode requires a Linux filesystem.)
    local changes_param="changes=/${PORTEUX_PERSISTENCE_DIR}"
    # A folder on FAT32 cannot hold the changes: what upstream has stays (porteux#5)
    if [[ "${FILESYSTEM:-}" == "fat32" ]]; then changes_param="changes=EXIT:/${PORTEUX_PERSISTENCE_DIR}"; fi
    # PorteuX rc.4 reads the `login=` cheatcode and rewrites
    # /etc/lightdm/lightdm.conf's autologin-user accordingly. This is the
    # native LightDM autologin path on PorteuX — drop-ins in lightdm.conf.d
    # are insufficient because lightdm.conf overrides them at runtime.
    local login_param=""
    [[ -n "${USERNAME:-}" ]] && login_param="login=${USERNAME}"
    local umpc_cmdline
    umpc_cmdline="$(_umpc_kernel_cmdline)"

    local alone
    alone=$(_leave_disks_alone_params)
    if [[ -n "${alone}" ]]; then einfo "Other systems are here: PorteuX will not mount their disks (${alone})"; fi

    local tmp grub=0
    if [[ "${cfg##*/}" == "grub.cfg" ]]; then grub=1; fi
    tmp="$(mktemp "${cfg}.XXXXXX")"
    awk -v deflabel="${deflabel}" -v persist="${persist}" \
        -v changes_param="${changes_param}" -v umpc="${umpc_cmdline}" \
        -v login_param="${login_param}" -v grub="${grub}" -v alone="${alone}" '
    BEGIN {
        curlabel=""; default_done=0
        # The entries of grub.cfg (3.0 and later) under the labels of porteux.cfg
        label["Graphics Mode"]="graphical"; label["Always Fresh"]="fresh"; label["Copy To RAM"]="copy2ram"
        label["Text Mode"]="text"; label["Text Mode Fresh"]="text-fresh"
        for (t in label) { if (label[t]==deflabel) { deftitle=t } }
    }
    # Drop any pre-existing DEFAULT directive; we re-emit our own (idempotent).
    toupper($1)=="DEFAULT" || /^set default=/ { next }
    {
        line=$0; head=""
        if (toupper($1)=="LABEL") { curlabel=$2 }
        if ($1=="menuentry") {
            title=line; sub(/^[^"\047]*["\047]/, "", title); sub(/["\047].*/, "", title)
            curlabel=(title in label) ? label[title] : title
        }
        if (toupper($1)=="APPEND") { head="APPEND"; at=index(line,$1)+length($1) }
        # linux <kernel> <arguments>
        if ($1=="linux") { at=index(line,$2)+length($2); head=substr(line, 1, at-1) }
        if (head != "") {
            rest=substr(line, at)   # the arguments
            # UMPC rotation first: prepend to every APPEND unless already present.
            if (umpc != "" && rest !~ /panel_orientation=/) {
                rest=" " umpc rest
            }
            # Persistence + login cheatcode reconciled on EVERY label that is
            # meant to boot the installed system with its overlay. Stripping is
            # unconditional (so `fresh` loses upstream leftovers and PERSISTENCE
            # =none really strips every label); re-adding skips *fresh* labels,
            # whose whole point is a stateless `baseonly norootcopy` session.
            # Idempotent strip-then-prepend: re-runs / resumes never accumulate.
            gsub(/[[:space:]]+changes=[^[:space:]]+/, "", rest)
            sub(/^changes=[^[:space:]]+[[:space:]]*/, "", rest)
            gsub(/[[:space:]]+login=[^[:space:]]+/, "", rest)
            sub(/^login=[^[:space:]]+[[:space:]]*/, "", rest)
            # *fresh* labels stay stateless — UNLESS the user picked one as the
            # default boot mode, in which case honoring PERSISTENCE_MODE=changes
            # matters more (that is what origin/main did, and dropping it here
            # would boot the installed system with no accounts at all).
            if (tolower(curlabel) !~ /fresh/ || curlabel==deflabel) {
                if (login_param != "") { rest=" " login_param rest }
                if (persist=="changes") { rest=" " changes_param rest }
            }
            # Every entry, also the stateless ones: all of them mount the disks
            rest=rest " "
            while (rest ~ /[[:space:]]nohd[[:space:]]/) { sub(/[[:space:]]nohd[[:space:]]/, " ", rest) }
            gsub(/[[:space:]]from=[^[:space:]]*/, "", rest)
            sub(/[[:space:]]+$/, "", rest)
            if (alone != "") { rest=" " alone rest }
            line=head rest
        }
        # GRUB takes the default before the entries, syslinux right after the first line
        if (!grub) { print line; if (!default_done) { print "DEFAULT " deflabel; default_done=1 } }
        else { if (!default_done) { print "set default=\"" deftitle "\""; default_done=1 }; print line }
    }
    ' "${cfg}" > "${tmp}"

    if [[ -s "${tmp}" ]]; then
        cat "${tmp}" > "${cfg}"
        rm -f "${tmp}"
        einfo "Boot configuration updated (default=${deflabel}, persistence=${persist})"
    else
        rm -f "${tmp}"
        ewarn "Config rewrite produced empty output — leaving ${cfg} unchanged"
    fi
}

# _partition_to_disk — defined in lib/utils.sh
