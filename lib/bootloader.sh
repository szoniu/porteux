#!/usr/bin/env bash
# bootloader.sh — Bootloader installation for PorteuX (GRUB since 3.0, syslinux before)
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

# _bootloader_install_efi — The boot files on the ESP and an entry in the firmware
_bootloader_install_efi() {
    if [[ ! -d "${MOUNTPOINT}/EFI/BOOT" ]]; then
        ewarn "No /EFI/BOOT in extracted ISO — EFI boot may need manual setup"
        return 0
    fi
    _copy_boot_files

    # Register a firmware boot entry (best-effort; the removable-media fallback
    # path /EFI/BOOT/bootx64.efi boots even without it).
    _configure_efi_boot_entry
}

# _copy_boot_files — Loader, kernel and boot config on the ESP. In BIOS mode the same
# partition is there, and the loader in the MBR reads the same files from it.
#
# PorteuX up to 2.x ships NO GRUB (3.0 does, see below): iso/EFI/BOOT/ contains bootx64.efi + *.c32 +
# ldlinux.e64 + syslinux.cfg, and that syslinux.cfg does
# `INCLUDE ../../boot/syslinux/porteux.cfg`. The INCLUDE path is relative to the
# loader, so the ESP must hold BOTH /EFI/BOOT and /boot/syslinux. All boot config
# lives in porteux.cfg — the single source of truth shared with the BIOS path.
_copy_boot_files() {
    local target="${MOUNTPOINT}"
    local esp="${target}/boot/efi"

    einfo "Copying boot files to the FAT partition..."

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
}

# _find_efibootmgr <directory> — How to run efibootmgr: _EFIBOOTMGR
#
# The medium of PorteuX 3.0 has none, so one is in data/, with its libraries. It is unpacked into
# <directory>, for this one use.
_EFIBOOTMGR=()
_find_efibootmgr() {
    local dir="$1/efibootmgr"
    if command -v efibootmgr &>/dev/null; then
        _EFIBOOTMGR=(efibootmgr)
        return 0
    fi
    tar -xzf "${DATA_DIR}/efibootmgr.tar.gz" -C "$1" 2>/dev/null || return 1
    _EFIBOOTMGR=(env "LD_LIBRARY_PATH=${dir}" "${dir}/efibootmgr")
    "${_EFIBOOTMGR[@]}" --version >/dev/null 2>&1
}

# _configure_efi_boot_entry — An entry of PorteuX in the firmware
#
# Best effort, so not through try: the loader of removable media, /EFI/BOOT/bootx64.efi, starts
# without an entry too. But next to another system the firmware goes on starting that one, and
# PorteuX looks as if it had not been installed (porteux#11). So a missing entry is said at the end.
_configure_efi_boot_entry() {
    local dir made=0 esp="" disk="PorteuX is on"
    if [[ -n "${ESP_PARTITION:-}" ]]; then
        esp=$(readlink -f "${ESP_PARTITION}") || esp="${ESP_PARTITION}"
        disk=$(_partition_to_disk "${esp}")     # the loader is there, which need not be TARGET_DISK
    fi
    skipped_step_forget "PorteuX has no entry"
    if [[ -z "${esp}" ]]; then
        # E.g. on a resume that could not recover it
        ewarn "ESP_PARTITION unknown — no boot entry in the firmware"
    elif ! dir=$(mktemp -d "${TMPDIR:-/tmp}/porteux-efi.XXXXXX"); then
        ewarn "No temporary directory (is ${TMPDIR:-/tmp} full?) — no boot entry in the firmware"
    else
        if ! _find_efibootmgr "${dir}"; then
            ewarn "efibootmgr not available — no boot entry in the firmware"
        elif "${_EFIBOOTMGR[@]}" --create \
                --disk "${disk}" \
                --part "$(sed 's/.*[^0-9]\([0-9]*\)$/\1/' <<< "${esp}")" \
                --loader "\\EFI\\BOOT\\bootx64.efi" --label "PorteuX" --quiet >> "${LOG_FILE}" 2>&1; then
            made=1
            einfo "EFI boot entry created"
        else
            ewarn "The firmware did not take the boot entry, see ${LOG_FILE}"
        fi
        rm -rf "${dir}"
    fi
    if [[ ${made} -eq 0 ]]; then
        skipped_step_record "PorteuX has no entry of its own in the firmware, so another system may start instead. Open the boot menu of this computer while it starts and choose the disk ${disk}"
    fi
}

# Also shown by the wizard, which offers no other scheme in BIOS mode
readonly BIOS_WHOLE_DISK="In BIOS mode PorteuX can only take a whole disk: its boot loader goes to the start of the disk and would replace the one of another system. To install next to another system, start this computer in UEFI mode."

# bios_problem — Why this installation would not start in BIOS mode. Nothing: it would.
bios_problem() {
    local sector
    if [[ "${PARTITION_SCHEME:-auto}" != "auto" ]]; then
        echo "${BIOS_WHOLE_DISK}"
    elif [[ "${_KEEP_DISK:-0}" == "1" && "$(_partition_table_of "${TARGET_DISK:-}")" != "dos" ]]; then
        echo "The interrupted installation was started in UEFI mode, and this computer is now in BIOS mode. Start it in UEFI mode to go on."
    elif [[ "$(basename "${ISO_URL:-}")" =~ ^porteux-[0-2]\. ]] && ! command -v zstd >/dev/null; then
        echo "The boot loader of PorteuX 2.x is packed with zstd, which this live system does not have. Take an ISO of PorteuX 3.0 or another live system."
    else
        sector=$(blockdev --getss "${TARGET_DISK:-}" 2>/dev/null) || sector=""
        if [[ "${sector:-512}" != "512" ]]; then
            echo "${TARGET_DISK} does not have sectors of 512 bytes, and the boot loader of PorteuX cannot start from such a disk in BIOS mode."
        fi
    fi
}

# bios_size_note — What of TARGET_DISK an MS-DOS table cannot reach; nothing up to 2 TiB
bios_size_note() {
    local bytes
    bytes=$(blockdev --getsize64 "${TARGET_DISK:-}" 2>/dev/null) || bytes=""
    if [[ "${bytes}" =~ ^[0-9]+$ && ${bytes} -gt $(( 2 ** 41 )) ]]; then
        echo "In BIOS mode only the first 2 TiB of this disk can be used. For all of it start this computer in UEFI mode."
    fi
}

# _bootloader_install_bios — The boot files on the FAT partition and a loader at the start
# of the disk
#
# Both come from the ISO: no live system has a syslinux or a GRUB that fits. The FAT
# partition is there as in UEFI mode, so the root can be anything the kernel reads.
_bootloader_install_bios() {
    local disk="${TARGET_DISK:?TARGET_DISK not set}"
    local boot="${MOUNTPOINT}/boot"

    einfo "Configuring BIOS boot..."
    if [[ "$(_partition_table_of "${disk}")" != "dos" ]]; then
        die "${disk} has a GPT partition table, and PorteuX does not start from one in BIOS mode. The boot loader was not installed. Start this computer in UEFI mode and run ./install.sh --resume"
    fi
    _copy_boot_files
    if [[ -f "${boot}/grub/boot.img" && -f "${boot}/grub/core.img" ]]; then
        _install_grub_mbr "${disk}" "${boot}/grub"
    elif [[ -f "${boot}/porteux-installer-for-linux.run" ]]; then
        _install_extlinux_mbr "${disk}" "${boot}/porteux-installer-for-linux.run"
    else
        die "There is no boot loader for BIOS in this ISO, the system would not start. Take an ISO of PorteuX 3.0 or later."
    fi
}

# _install_grub_mbr <disk> <directory> — boot.img and core.img of PorteuX 3.0
#
# What grub-install does, and the installer of upstream (in /boot of the ISO): core.img in
# the sectors from 1 on, boot.img in the first one, but without bytes 3-89, where some
# BIOSes keep the parameters of the disk, and without the partition table (from 440).
# Two NOPs at 102 turn off the workaround for BIOSes that give a wrong drive number: GRUB
# writes them for every hard disk.
_install_grub_mbr() {
    local disk="$1" boot_img="$2/boot.img" core_img="$2/core.img" sectors first dir
    sectors=$(( ($(stat -c %s "${core_img}") + 511) / 512 ))
    first=$(sfdisk --dump "${disk}" 2>/dev/null | sed -n 's/.*start= *\([0-9]*\).*/\1/p' | sort -n | head -1) || first=""
    if [[ ! "${first}" =~ ^[0-9]+$ || ${first} -le ${sectors} ]]; then
        die "The boot loader (${sectors} sectors) does not fit before the first partition of ${disk}, which begins at sector ${first:-?}"
    fi

    # A directory, for root only: everybody sees the names in /tmp, and next to a file there
    # another user can put a link that root would write through
    dir=$(mktemp -d "${TMPDIR:-/tmp}/porteux-mbr.XXXXXX")
    try "Reading the first sector of ${disk}" dd if="${disk}" of="${dir}/old" bs=512 count=1 status=none
    {
        dd if="${boot_img}" bs=1 count=3
        dd if="${dir}/old" bs=1 skip=3 count=87
        dd if="${boot_img}" bs=1 skip=90 count=12
        printf '\220\220'
        dd if="${boot_img}" bs=1 skip=104 count=336
    } > "${dir}/new" 2>/dev/null || true
    # A file cut off, a full /tmp or a sector that could not be read: nothing is written then
    if [[ ${sectors} -eq 0 || "$(stat -c %s "${dir}/new")" != "440" ]]; then
        rm -rf "${dir}"
        die "The boot loader for ${disk} could not be put together: a part of it is damaged. Nothing was written to the start of the disk. Run ./install.sh --resume to try again."
    fi
    try "Installing GRUB on ${disk}" dd if="${core_img}" of="${disk}" bs=512 seek=1 conv=notrunc,fsync status=none
    try "Writing the first sector of ${disk}" dd if="${dir}/new" of="${disk}" bs=440 count=1 conv=notrunc,fsync status=none
    if ! dd if="${disk}" bs=512 skip=1 count="${sectors}" status=none | head -c "$(stat -c %s "${core_img}")" | cmp -s - "${core_img}" ||
       ! head -c 440 "${disk}" | cmp -s - "${dir}/new"; then
        rm -rf "${dir}"
        die "The boot loader on ${disk} is not the one that was written, so PorteuX would not start. Run ./install.sh --resume to try again."
    fi
    rm -rf "${dir}"
    einfo "GRUB installed at the start of ${disk}"
}

# _install_extlinux_mbr <disk> <archive> — syslinux of PorteuX up to 2.9
#
# The ISO has it only inside the installer of upstream, a self-extracting archive.
_install_extlinux_mbr() {
    local disk="$1" dir
    dir=$(mktemp -d "${TMPDIR:-/tmp}/porteux-extlinux.XXXXXX")
    try "Unpacking syslinux" sh "$2" --quiet --accept --noexec --nox11 --target "${dir}"
    try "Installing syslinux" "${dir}/extlinux.x64" --install "${MOUNTPOINT}/boot/efi/boot/syslinux"
    if [[ "$(stat -c %s "${dir}/mbr.bin" 2>/dev/null)" != "440" ]]; then die "The boot loader in this ISO is damaged. Run ./install.sh --resume to try again."; fi
    try "Writing the first sector of ${disk}" dd if="${dir}/mbr.bin" of="${disk}" bs=440 count=1 conv=notrunc,fsync status=none
    rm -rf "${dir}"
    einfo "Syslinux installed on ${disk}"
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

# _swap_is_only_ours — Did this installation make the swap partition, on a disk of its own?
#
# A partition typed in by hand, or next to others, can be used by another system as well, and
# hold its session. The kernel, told to look there, wipes out one it cannot use.
_swap_is_only_ours() {
    [[ "${PARTITION_SCHEME:-}" == "auto" && -n "${ROOT_PARTITION:-}" && -n "${SWAP_PARTITION:-}" ]] || return 1
    local list part type ours
    list=$(lsblk -lnpo PATH,TYPE "$(whole_disk_of "${SWAP_PARTITION}")" 2>/dev/null) && [[ -n "${list}" ]] || return 1
    while read -r part type; do
        if [[ "${type}" != "part" ]]; then continue; fi
        for ours in "${ROOT_PARTITION}" "${SWAP_PARTITION}" "${ESP_PARTITION:-}"; do
            if same_device "${part}" "${ours}"; then continue 2; fi
        done
        return 1
    done <<< "${list}"
    return 0
}

# _hibernation_param — Where the kernel looks for a saved session: resume=, or noresume
#
# PorteuX turns on every swap partition it sees, and then the desktop offers hibernation.
# Without resume= the session is saved and the next start does not look for it: the work is
# lost, and so is the swap. noresume is read by elogind, which then does not offer it.
#
# The first stage of PorteuX knows nothing about it, the kernel itself looks for the session,
# very early. It waits for the disks inside the computer, not for USB ones, cards and eMMC.
_hibernation_param() {
    local partuuid=""
    if [[ "${SWAP_TYPE:-none}" == "partition" ]] && _swap_is_only_ours; then
        case "$(lsblk -dnro TRAN "$(whole_disk_of "${SWAP_PARTITION}")" 2>/dev/null || true)" in
            nvme|sata|ata|virtio) partuuid=$(get_partuuid "${SWAP_PARTITION}") || partuuid="" ;;
        esac
    fi
    if [[ "${partuuid}" =~ ^[A-Za-z0-9-]+$ ]]; then echo "resume=PARTUUID=${partuuid}"; else echo "noresume"; fi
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
# every label (truly immutable); prepend the UMPC rotation cmdline to every
# APPEND; and say in each where a hibernated session is (_hibernation_param).
# The pass is idempotent (safe on resume).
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
    # pre-seeded user/system config and any unsaved changes.
    local changes_param
    changes_param=$(persistence_get_boot_param)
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

    local hibernation
    hibernation=$(_hibernation_param)

    local tmp grub=0
    if [[ "${cfg##*/}" == "grub.cfg" ]]; then grub=1; fi
    tmp="$(mktemp "${cfg}.XXXXXX")"
    awk -v deflabel="${deflabel}" -v persist="${persist}" \
        -v changes_param="${changes_param}" -v umpc="${umpc_cmdline}" \
        -v login_param="${login_param}" -v grub="${grub}" -v alone="${alone}" \
        -v hibernation="${hibernation}" '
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
            # Whichever entry was used, the session is looked for in the same place
            while (rest ~ /[[:space:]]noresume[[:space:]]/) { sub(/[[:space:]]noresume[[:space:]]/, " ", rest) }
            gsub(/[[:space:]]resume=[^[:space:]]*/, "", rest)
            sub(/[[:space:]]+$/, "", rest)
            if (alone != "") { rest=" " alone rest }
            if (hibernation != "") { rest=rest " " hibernation }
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
