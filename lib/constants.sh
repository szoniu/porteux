#!/usr/bin/env bash
# constants.sh — Global constants for the PorteuX installer
source "${LIB_DIR}/protection.sh"

readonly INSTALLER_VERSION="1.1.0"
readonly INSTALLER_NAME="PorteuX TUI Installer"

# Paths (use defaults, allow override from environment)
: "${MOUNTPOINT:=/mnt/porteux}"
: "${LOG_FILE:=/tmp/porteux-installer.log}"
: "${CHECKPOINT_DIR:=/tmp/porteux-installer-checkpoints}"
: "${CHECKPOINT_DIR_SUFFIX:=/tmp/porteux-installer-checkpoints}"
: "${CONFIG_FILE:=/tmp/porteux-installer.conf}"
# The copy on the disk being installed, for --resume
: "${CONFIG_ON_TARGET:=/tmp/porteux-installer.conf}"

# PorteuX ISO URLs
readonly PORTEUX_DOWNLOAD_BASE="https://sourceforge.net/projects/porteux/files"
readonly PORTEUX_GITHUB_RELEASES="https://github.com/porteux/porteux/releases"

# Available desktop variants (ISO names)
readonly -a PORTEUX_DESKTOPS=(
    "cinnamon"
    "cosmic"
    "gnome"
    "kde"
    "lxde"
    "lxqt"
    "mate"
    "xfce"
)

# Optional modules available for download
readonly -a PORTEUX_OPTIONAL_MODULES=(
    "05-devel"
    "08-multilanguage"
    "0050-multilib-lite"
)

# Slackware "current" package tree — for the stock packages PorteuX's curated .xzm
# modules don't bundle but the desktop needs (iso-codes for gnome-control-center's
# input/region chooser; gnome-keyring for storing GUI-entered secrets). Overridable
# so a closer mirror can be used. mirrors.slackware.com redirects; curl -L follows.
: "${SLACKWARE_PKG_MIRROR:=https://mirrors.slackware.com/slackware/slackware64-current/slackware64}"

# PorteuX directory structure on target
readonly PORTEUX_BASE_DIR="porteux"
# THREE distinct module directories — do not conflate them (upstream
# boot/docs/cheatcodes.txt: `baseonly` = "load only the default modules found in
# /porteux/base"; `noload` "affects all modules ... including /porteux/base and
# /porteux/modules"; `load=` pulls from /porteux/optional):
#   base/     — the release's base modules shipped inside the ISO (000-kernel,
#               001-core, 002-gui, 002-xtra, 003-<desktop>). Auto-loaded. Only
#               a full-release upgrade (new ISO) replaces these.
#   modules/  — extra modules the user keeps; ALSO auto-loaded at every boot,
#               in every persistence mode. This is where the installer drops
#               08-multilanguage and any wizard-selected optional module.
#   optional/ — parked modules, NOT auto-loaded; need `activate` or `load=`.
readonly PORTEUX_BASE_MODULES_DIR="${PORTEUX_BASE_DIR}/base"
readonly PORTEUX_MODULES_DIR="${PORTEUX_BASE_DIR}/modules"
readonly PORTEUX_OPTIONAL_DIR="${PORTEUX_BASE_DIR}/optional"
# Persistence: the boot parameter points at the BASE directory (changes=/porteux,
# folder mode — continuous save; NOT the live-USB EXIT: buffer). PorteuX creates a
# "changes" subdirectory inside it for the AUFS overlay (see upstream porteux.cfg +
# boot/docs/cheatcodes.txt). PORTEUX_CHANGES_DIR is therefore where the installer
# pre-seeds config (it IS that overlay subdir), while PORTEUX_PERSISTENCE_DIR is
# what goes into the changes= boot parameter.
readonly PORTEUX_PERSISTENCE_DIR="${PORTEUX_BASE_DIR}"
readonly PORTEUX_CHANGES_DIR="${PORTEUX_BASE_DIR}/changes"
readonly PORTEUX_BOOT_DIR="boot"
# FAT32 has no owners, permissions or links, so the first stage of PorteuX refuses a folder
# of changes there and keeps everything in RAM. On such a partition the changes are a
# filesystem in this file. A file on FAT32 ends one byte below 4 GiB.
readonly PORTEUX_CHANGES_FILE="${PORTEUX_BASE_DIR}/changes.dat"
readonly CHANGES_FILE_MIN_MIB=512
readonly CHANGES_FILE_MAX_MIB=4095
readonly CHANGES_FILE_RESERVE_MIB=2048   # of the partition, for the system and its modules
readonly CHANGES_FILE_NVIDIA_MIB=600     # more: the driver lies there packed and unpacked
# The phases that write into it. A new file is empty, so they run again.
readonly -a CHANGES_FILE_PHASES=(optional_modules system_config users umpc_quirks)

# Partition sizes (MiB)
readonly ESP_SIZE_MIB=512
readonly SWAP_DEFAULT_SIZE_MIB=4096
readonly SWAP_FILE_RESERVE_MIB=512   # left free next to a swap file
readonly PORTEUX_MIN_SIZE_MIB=4096  # 4 GiB minimum for PorteuX

# GPT partition type GUIDs (for sfdisk)
readonly GPT_TYPE_EFI="C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
readonly GPT_TYPE_LINUX="0FC63DAF-8483-4772-8E79-3D69D8477DE4"
readonly GPT_TYPE_SWAP="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"
readonly GPT_TYPE_WINDOWS_DATA="EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"

# Timeouts
readonly COUNTDOWN_DEFAULT=10
readonly DIALOG_TIMEOUT=0

# Gum (bundled TUI backend)
: "${GUM_VERSION:=0.17.0}"

# Exit codes for TUI screens
readonly TUI_NEXT=0
readonly TUI_BACK=1
readonly TUI_ABORT=2

# Checkpoint names (single-process — no chroot phases)
readonly -a CHECKPOINTS=(
    "preflight"
    "disks"
    "iso_download"
    "iso_verify"
    "iso_extract"
    "bootloader"
    "persistence"
    "optional_modules"
    "system_config"
    "users"
    "umpc_quirks"
    "finalize"
)

# What screen_user_config collects and a preset may lack. Read by
# validate_config (required) and by the preset skip in run_wizard (which
# stops at the password screen when any of these is empty) — one list, so the
# skip cannot jump past something the summary then rejects.
readonly -a ACCOUNT_VARS=(USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH)

# Configuration variable names (for save/load)
readonly -a CONFIG_VARS=(
    # Disk
    TARGET_DISK
    PARTITION_SCHEME
    FILESYSTEM
    SWAP_TYPE
    SWAP_SIZE_MIB
    ESP_PARTITION
    ESP_REUSE
    ROOT_PARTITION
    SWAP_PARTITION
    ROOT_UUID       # recorded after partitioning: whose configuration this is,
    ESP_UUID        # and how --resume knows an ESP or swap on another disk
    SWAP_UUID       # after the device names changed

    # PorteuX-specific
    DESKTOP_VARIANT
    DISPLAY_SERVER
    ISO_URL
    BOOT_MODE
    PERSISTENCE_MODE
    PERSISTENCE_SIZE_MIB
    ENABLE_DEVEL_MODULE
    ENABLE_MULTILANG_MODULE
    ENABLE_MULTILIB_MODULE
    NVIDIA_MODULE

    # System
    HOSTNAME
    TIMEZONE
    LOCALE
    KEYMAP

    # User
    ROOT_PASSWORD_HASH
    USERNAME
    USER_PASSWORD_HASH
    USER_GROUPS

    # GPU
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    HYBRID_GPU
    IGPU_VENDOR
    IGPU_DEVICE_NAME
    DGPU_VENDOR
    DGPU_DEVICE_NAME

    # Hardware detection
    ASUS_ROG_DETECTED
    WINDOWS_DETECTED
    LINUX_DETECTED
    DETECTED_OSES_SERIALIZED
    BLUETOOTH_DETECTED
    FINGERPRINT_DETECTED
    THUNDERBOLT_DETECTED
    SENSORS_DETECTED
    WEBCAM_DETECTED
    WWAN_DETECTED
    SURFACE_DETECTED
    SURFACE_MODEL

    # UMPC (GPD Pocket/Win, Chuwi MiniBook X)
    UMPC_DETECTED
    UMPC_VENDOR
    UMPC_MODEL
    UMPC_PANEL_ORIENTATION
    UMPC_VIDEO_CONNECTOR
    UMPC_FBCON_ROTATE
    UMPC_ALC287_QUIRK
    UMPC_GPD_FAN

    # Dual-boot
    SHRINK_PARTITION
    SHRINK_PARTITION_FSTYPE
    SHRINK_NEW_SIZE_MIB
)
