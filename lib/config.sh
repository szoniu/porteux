#!/usr/bin/env bash
# config.sh — Save/load configuration using ${VAR@Q} quoting
source "${LIB_DIR}/protection.sh"

# config_save — Serialize all CONFIG_VARS to a sourceable bash file
config_save() {
    local file="${1:-${CONFIG_FILE}}"
    local dir
    dir="$(dirname "${file}")"
    mkdir -p "${dir}"

    # A new file put in place of the old one: this may be the only copy on the disk
    # being installed, and a crash in the middle of writing would leave half of it.
    # mktemp makes it 0600 — it contains password hashes.
    local new
    new=$(mktemp "${file}.XXXXXX") || return 1
    (
        {
            echo "#!/usr/bin/env bash"
            echo "# PorteuX TUI Installer configuration"
            echo "# Generated: $(date -Iseconds)"
            echo "# Version: ${INSTALLER_VERSION}"
            echo ""

            local var
            for var in "${CONFIG_VARS[@]}"; do
                if [[ -n "${!var+x}" ]]; then
                    # Use ${VAR@Q} for safe quoting
                    echo "${var}=${!var@Q}"
                fi
            done
        } > "${new}"
    )
    sync "${new}" 2>/dev/null || sync
    mv -f "${new}" "${file}"

    einfo "Configuration saved to ${file}"
}

# _config_plain_lines <file> — Its assignments to known variables, safe to source
#
# The file can be somebody else's (a preset, or a fixed name in /tmp) and the installer
# runs as root, so the value must be text and nothing else: what config_save writes ('…'
# and $'…'), "…" with nothing to expand in it, or a plain word. Checking the name alone
# let HOSTNAME=x$(command) through (porteux#8). Returns 1 when any line is not like that.
#
# Blank means space and tab here, not [[:space:]]: to bash a CR is part of the word, so
# after it "#" starts no comment. Comments are not passed on at all.
_config_plain_lines() {
    local file="$1" line name bad=0 line_num=0
    local q="'" value assignment
    value="([[:alnum:]_@%+=:,./^-]|\\\\${q}|${q}[^${q}]*${q}|[\$]${q}([^${q}\\\\]|\\\\.)*${q}|\"[^\"\$\`\\\\]*\")*"
    assignment="^[ "$'\t'"]*(export[ "$'\t'"]+)?([A-Z_][A-Z0-9_]*)=(${value})([ "$'\t'"]+#.*)?[ "$'\t'"]*\$"

    while IFS= read -r line || [[ -n "${line}" ]]; do
        (( line_num++ )) || true
        line="${line%$'\r'}"     # a file saved on Windows
        if [[ "${line}" =~ ^[[:space:]]*(#|$) ]]; then continue; fi

        name="${line#"${line%%[![:space:]]*}"}"
        if [[ "${name}" =~ ^export[[:space:]]+(.*)$ ]]; then name="${BASH_REMATCH[1]}"; fi
        name="${name%%[!A-Za-z0-9_]*}"
        if [[ " ${CONFIG_VARS[*]} " != *" ${name} "* ]]; then
            ewarn "Unknown variable at line ${line_num}: ${name} (skipping)"
        elif [[ "${line}" =~ ${assignment} ]]; then
            # set -e is off here, and /tmp can be full
            printf '%s=%s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" || bad=1
        else
            eerror "Line ${line_num} of ${file}: the value of ${name} is not plain text. Write it in single quotes, without \$( ) and variables"
            bad=1
        fi
    done < "${file}"
    return "${bad}"
}

# _config_values_fit <plain lines> — Do the values stay text where they are used?
#
# Sizes are compared as numbers, and bash works those out, a command in an index
# included. The login, the locale and the keymap are written without quotes into
# scripts that root runs in the installed system (rc.porteux-setup, lang.sh, rc.keymap),
# and the login and the panel settings go on the kernel command line, where a space
# starts another parameter: one plain word. Devices and the address of the ISO end up in
# commands, where "-" at the start would be an option. A hash goes to chpasswd as 'user:hash', where
# a second line would set the password of root. Everything else: nothing a shell would
# act on. Free text (names of devices) never gets into such a place.
_config_values_fit() (
    bad=0
    # shellcheck disable=SC1090  # assignments of plain text only, and in a subshell
    source "$1" || exit 1
    LC_ALL=C    # A-Z are those 26 letters
    while IFS='=' read -r name _; do
        value="${!name}"
        case "${name}" in
            SWAP_SIZE_MIB|SHRINK_NEW_SIZE_MIB|PERSISTENCE_SIZE_MIB)
                if [[ "${value}" =~ ^(0|[1-9][0-9]*)?$ ]]; then continue; fi
                eerror "${name} has to be a number" ;;
            *_PASSWORD_HASH)
                if [[ "${value}" =~ ^[]A-Za-z0-9./\$=,\!*_[-]*$ ]]; then continue; fi
                eerror "${name} has to be a password hash" ;;
            TARGET_DISK|*_PARTITION)
                if [[ "${value}" =~ ^(/dev/[A-Za-z0-9_./:+@=-]+)?$ ]]; then continue; fi
                eerror "${name} has to be a device in /dev" ;;
            ISO_URL)
                if [[ "${value}" =~ ^([a-z]+://[^\ \$\`\"\\\'[:cntrl:]]+)?$ ]]; then continue; fi
                eerror "${name} has to be an address: https://..." ;;
            TIMEZONE)
                if [[ "${value}" =~ ^([A-Za-z][A-Za-z0-9_+/-]*)?$ ]]; then continue; fi
                eerror "${name} has to be a time zone, like Europe/Warsaw" ;;
            USERNAME|LOCALE|KEYMAP|UMPC_PANEL_ORIENTATION|UMPC_VIDEO_CONNECTOR|UMPC_FBCON_ROTATE)
                if [[ "${value}" =~ ^([A-Za-z0-9_][A-Za-z0-9_.@-]*)?$ ]]; then continue; fi
                eerror "${name} has to be one plain word" ;;
            DETECTED_OSES_SERIALIZED|*_DEVICE_NAME|*_MODEL|UMPC_VENDOR)
                continue ;;
            *)  if [[ "${value}" != *[\$\`\"\\\'[:cntrl:]]* ]]; then continue; fi
                eerror "${name} must not contain quotes, \$, \`, \\ or control characters" ;;
        esac
        bad=1
    done < "$1"
    exit "${bad}"
)

# config_is_ours <file> — Was it put there by root, or by whoever runs this?
#
# The file of a fixed name in /tmp can be anybody's, and plain values are enough for harm:
# another disk, the hash of somebody else's password. sudo and doas say who has asked, so
# --configure as a user and then "sudo ./install.sh --install" works.
config_is_ours() {
    local mode owner asked="${SUDO_UID:-}"
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r mode _ owner _ <<< "$(command ls -ldn "$1" 2>/dev/null)" || return 1
    if [[ "${mode:5:1}" == "w" || "${mode:8:1}" == "w" ]]; then return 1; fi     # others can write to it
    if [[ -z "${asked}" && -n "${DOAS_USER:-}" ]]; then asked=$(id -u "${DOAS_USER}" 2>/dev/null) || asked=""; fi
    [[ "${owner}" == "0" || "${owner}" == "${EUID}" ]] || [[ "${EUID}" == "0" && -n "${asked}" && "${owner}" == "${asked}" ]]
}

# require_own_config — Stop at a config nobody has named and somebody else has written
#
# One that is not there stops it as well: let through, it could be put there by somebody
# else before config_load reads it.
require_own_config() {
    if [[ ! -e "${CONFIG_FILE}" && ! -L "${CONFIG_FILE}" ]]; then die "Configuration file not found: ${CONFIG_FILE}. Make one with ./install.sh --configure, or name yours with --config"; fi
    if config_is_ours "${CONFIG_FILE}"; then return 0; fi
    die "${CONFIG_FILE} was not written by root or by you, or others can change it. Nothing was changed. If it is the one you want, look into it and name it: ./install.sh --install --config ${CONFIG_FILE}"
}

# config_load — Load configuration from file
config_load() {
    local file="${1:-${CONFIG_FILE}}"

    if [[ ! -f "${file}" ]]; then
        eerror "Configuration file not found: ${file}"
        return 1
    fi
    if [[ ! -r "${file}" ]]; then
        eerror "Configuration file cannot be read: ${file}"
        return 1
    fi

    # Only what has passed the check is sourced, and nothing of the file is taken when
    # a single line has not: half a configuration is worse than none.
    local safe_file
    safe_file=$(mktemp "${TMPDIR:-/tmp}/porteux-config-safe.XXXXXX") || return 1
    if ! _config_plain_lines "${file}" > "${safe_file}" || ! _config_values_fit "${safe_file}"; then
        rm -f "${safe_file}"
        eerror "Nothing was loaded from ${file}"
        return 1
    fi
    # shellcheck disable=SC1090
    source "${safe_file}"
    rm -f "${safe_file}"

    einfo "Configuration loaded from ${file}"
}

# config_get — Get a config variable value (for external scripts)
config_get() {
    local var="$1"
    echo "${!var:-}"
}

# config_set — Set a config variable
config_set() {
    local var="$1" value="$2"

    # Validate variable name is in CONFIG_VARS
    local found=0
    local known_var
    for known_var in "${CONFIG_VARS[@]}"; do
        if [[ "${var}" == "${known_var}" ]]; then
            found=1
            break
        fi
    done

    if [[ ${found} -eq 0 ]]; then
        ewarn "Setting unknown config variable: ${var}"
    fi

    printf -v "${var}" '%s' "${value}"
    export "${var}"
}

# config_dump — Print current configuration to stdout
config_dump() {
    local var
    for var in "${CONFIG_VARS[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            echo "${var}=${!var@Q}"
        fi
    done
}

# config_diff — Compare two config files, showing differences
config_diff() {
    local file1="$1" file2="$2"
    diff --unified=0 \
        <(sort "${file1}" | grep -v '^#' | grep -v '^$') \
        <(sort "${file2}" | grep -v '^#' | grep -v '^$') || true
}

# validate_config — Check configuration consistency before installation
# Prints error messages to stdout. Returns 0 if valid, 1 if errors found.
validate_config() {
    local -a errors=()

    # --- Required variables (must be non-empty) ---
    local -a required=(
        TARGET_DISK FILESYSTEM HOSTNAME TIMEZONE LOCALE
        GPU_VENDOR "${ACCOUNT_VARS[@]}"
    )
    local var
    for var in "${required[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            errors+=("${var} is required but not set")
        fi
    done

    # --- Enum validation (only check if non-empty) ---
    if [[ -n "${PARTITION_SCHEME:-}" ]] && \
       [[ "${PARTITION_SCHEME}" != "auto" && "${PARTITION_SCHEME}" != "dual-boot" && "${PARTITION_SCHEME}" != "manual" ]]; then
        errors+=("PARTITION_SCHEME='${PARTITION_SCHEME}' — must be auto, dual-boot, or manual")
    fi

    if [[ -n "${FILESYSTEM:-}" ]] && \
       [[ "${FILESYSTEM}" != "ext4" && "${FILESYSTEM}" != "btrfs" && "${FILESYSTEM}" != "xfs" && "${FILESYSTEM}" != "fat32" ]]; then
        errors+=("FILESYSTEM='${FILESYSTEM}' — must be ext4, btrfs, xfs, or fat32")
    fi

    if [[ -n "${SWAP_TYPE:-}" ]] && \
       [[ "${SWAP_TYPE}" != "partition" && "${SWAP_TYPE}" != "file" && "${SWAP_TYPE}" != "none" ]]; then
        errors+=("SWAP_TYPE='${SWAP_TYPE}' — must be partition, file, or none")
    fi

    if [[ -n "${DESKTOP_VARIANT:-}" ]]; then
        local valid_desktop=0
        local dv
        for dv in cinnamon cosmic gnome kde lxde lxqt mate xfce; do
            [[ "${DESKTOP_VARIANT}" == "${dv}" ]] && { valid_desktop=1; break; }
        done
        if [[ ${valid_desktop} -eq 0 ]]; then
            errors+=("DESKTOP_VARIANT='${DESKTOP_VARIANT}' — must be one of: cinnamon, cosmic, gnome, kde, lxde, lxqt, mate, xfce")
        fi
    fi

    if [[ -n "${BOOT_MODE:-}" ]] && \
       [[ "${BOOT_MODE}" != "normal" && "${BOOT_MODE}" != "fresh" && "${BOOT_MODE}" != "copy2ram" && "${BOOT_MODE}" != "text" ]]; then
        errors+=("BOOT_MODE='${BOOT_MODE}' — must be normal, fresh, copy2ram, or text")
    fi

    if [[ -n "${PERSISTENCE_MODE:-}" ]] && \
       [[ "${PERSISTENCE_MODE}" != "changes" && "${PERSISTENCE_MODE}" != "none" ]]; then
        errors+=("PERSISTENCE_MODE='${PERSISTENCE_MODE}' — must be changes or none")
    fi

    if [[ -n "${GPU_VENDOR:-}" ]] && \
       [[ "${GPU_VENDOR}" != "nvidia" && "${GPU_VENDOR}" != "amd" && "${GPU_VENDOR}" != "intel" && "${GPU_VENDOR}" != "none" && "${GPU_VENDOR}" != "unknown" ]]; then
        errors+=("GPU_VENDOR='${GPU_VENDOR}' — must be nvidia, amd, intel, none, or unknown")
    fi

    if [[ -n "${NVIDIA_MODULE:-}" ]] && \
       [[ "${NVIDIA_MODULE}" != "yes" && "${NVIDIA_MODULE}" != "no" ]]; then
        errors+=("NVIDIA_MODULE='${NVIDIA_MODULE}' — must be yes or no")
    fi

    # --- Format validation ---
    # Hostname: RFC 1123
    if [[ -n "${HOSTNAME:-}" ]] && \
       [[ ! "${HOSTNAME}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        errors+=("HOSTNAME='${HOSTNAME}' — invalid (RFC 1123: alphanumeric + hyphens, 1-63 chars)")
    fi

    # Locale: xx_XX.UTF-8
    if [[ -n "${LOCALE:-}" ]] && \
       [[ ! "${LOCALE}" =~ ^[a-z]{2}_[A-Z]{2}\.UTF-8$ ]]; then
        errors+=("LOCALE='${LOCALE}' — must match xx_XX.UTF-8 format")
    fi

    # The rules of config_load: what is saved now has to load again for --resume
    local plain problem
    if plain=$(mktemp "${TMPDIR:-/tmp}/porteux-config-safe.XXXXXX"); then
        config_dump > "${plain}"
        while IFS= read -r problem; do
            errors+=("${problem#\[ERROR\] }")
        done < <(_config_values_fit "${plain}" 2>&1)
        rm -f "${plain}"
    fi

    # --- Block device checks (skip in DRY_RUN) ---
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        if [[ -n "${TARGET_DISK:-}" && "${PARTITION_SCHEME:-auto}" != "manual" ]] && \
           [[ ! -b "${TARGET_DISK}" ]]; then
            errors+=("TARGET_DISK='${TARGET_DISK}' — block device does not exist")
        fi

        if [[ "${PARTITION_SCHEME:-}" == "dual-boot" && "${ESP_REUSE:-no}" == "yes" ]] && \
           [[ -n "${ESP_PARTITION:-}" && ! -b "${ESP_PARTITION}" ]]; then
            errors+=("ESP_PARTITION='${ESP_PARTITION}' — block device does not exist")
        fi

        if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]] && \
           [[ -n "${ROOT_PARTITION:-}" && ! -b "${ROOT_PARTITION}" ]]; then
            errors+=("ROOT_PARTITION='${ROOT_PARTITION}' — block device does not exist")
        fi
    fi

    # --- Cross-field logic ---
    # By its form: in dd "4G" means 4 Gi blocks of 1 MiB, and that fills the disk
    if [[ -n "${SWAP_SIZE_MIB:-}" && ! "${SWAP_SIZE_MIB}" =~ ^[0-9]{1,7}$ ]]; then
        errors+=("SWAP_SIZE_MIB='${SWAP_SIZE_MIB}' — must be a number of MiB, without a unit")
    elif [[ "${SWAP_TYPE:-}" == "file" && ! "${SWAP_SIZE_MIB:-0}" =~ [1-9] ]]; then
        errors+=("SWAP_TYPE=file requires SWAP_SIZE_MIB > 0")
    fi
    # Linux does not swap to a file on FAT, and everybody could read it there
    if [[ "${SWAP_TYPE:-}" == "file" && "${FILESYSTEM:-}" == "fat32" ]]; then
        errors+=("SWAP_TYPE=file does not work on FILESYSTEM=fat32")
    fi
    # A preset goes past the screen that does not offer it
    if [[ "${SWAP_TYPE:-}" == "partition" ]] && ! swap_partition_is_made; then
        errors+=("SWAP_TYPE=partition does not work with PARTITION_SCHEME=dual-boot, which adds only the root partition. Choose a swap file, or none")
    fi

    if [[ "${FILESYSTEM:-}" == "fat32" && "${PERSISTENCE_MODE:-changes}" == "changes" && -n "${PERSISTENCE_SIZE_MIB:-}" ]] && \
       ! changes_file_size_ok "${PERSISTENCE_SIZE_MIB}" "${CHANGES_FILE_MAX_MIB}"; then
        errors+=("PERSISTENCE_SIZE_MIB='${PERSISTENCE_SIZE_MIB}' — on fat32 the changes are one file of ${CHANGES_FILE_MIN_MIB} to ${CHANGES_FILE_MAX_MIB} MiB")
    fi

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]] && \
       [[ -z "${ESP_PARTITION:-}" ]]; then
        errors+=("PARTITION_SCHEME=dual-boot requires ESP_PARTITION to be set")
    fi

    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        # Empty as well: only the entry in the partition table would be made smaller then
        if [[ "${SHRINK_PARTITION_FSTYPE:-}" != "ntfs" && "${SHRINK_PARTITION_FSTYPE:-}" != "ext4" && "${SHRINK_PARTITION_FSTYPE:-}" != "btrfs" ]]; then
            errors+=("SHRINK_PARTITION_FSTYPE='${SHRINK_PARTITION_FSTYPE:-}' — must be ntfs, ext4, or btrfs")
        fi
        if [[ -z "${SHRINK_NEW_SIZE_MIB:-}" || "${SHRINK_NEW_SIZE_MIB:-0}" -le 0 ]]; then
            errors+=("SHRINK_PARTITION set requires SHRINK_NEW_SIZE_MIB > 0")
        fi
    fi

    # --- Output ---
    if [[ ${#errors[@]} -gt 0 ]]; then
        local err
        for err in "${errors[@]}"; do
            echo "- ${err}"
        done
        return 1
    fi

    return 0
}
