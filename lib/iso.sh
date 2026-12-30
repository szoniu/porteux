#!/usr/bin/env bash
# iso.sh — PorteuX ISO download, verification, and extraction
source "${LIB_DIR}/protection.sh"

# PORTEUX_RELEASE_API — GitHub "latest release" endpoint. PorteuX ISOs and
# optional .xzm modules are published as assets here, with date/version stamps in
# their filenames, so download URLs must be resolved from this metadata rather
# than constructed by hand.
: "${PORTEUX_RELEASE_API:=https://api.github.com/repos/porteux/porteux/releases/latest}"

# porteux_resolve_asset_url — Resolve a release asset's download URL by filename.
# $1: extended-regex matched (case-insensitive) against each browser_download_url.
# Echoes the first matching URL and returns 0; returns 1 on no match / no network.
porteux_resolve_asset_url() {
    local pattern="$1"
    command -v curl &>/dev/null || return 1

    # Cache the API response across calls — multiple modules + the ISO each call
    # this; one API hit (with retries) beats N (and the GitHub anon rate-limit).
    if [[ -z "${_PORTEUX_RELEASE_JSON:-}" ]]; then
        _PORTEUX_RELEASE_JSON=$(curl -fsSL --connect-timeout 10 --max-time 30 \
            --retry 5 --retry-delay 3 --retry-all-errors \
            "${PORTEUX_RELEASE_API}" 2>/dev/null || true)
        export _PORTEUX_RELEASE_JSON
    fi
    [[ -n "${_PORTEUX_RELEASE_JSON}" ]] || return 1

    local url
    url=$(printf '%s' "${_PORTEUX_RELEASE_JSON}" \
        | grep -oP '"browser_download_url":\s*"\K[^"]+' \
        | grep -iE "${pattern}" \
        | head -n1 || true)

    [[ -n "${url}" ]] || return 1
    printf '%s\n' "${url}"
}

# iso_get_url — Determine the ISO download URL for the selected desktop variant
# Sets: ISO_URL, ISO_FILENAME
#
# PorteuX ISO filenames embed the desktop-app version, e.g.
#   porteux-2.6-current-lxqt-2.3.0-x86_64.iso
# That version segment (here "2.3.0") differs per variant AND per release, so the
# filename CANNOT be reconstructed from variant + tag alone. We therefore query
# the GitHub release assets and pick the one matching the chosen variant, using
# its real browser_download_url.
iso_get_url() {
    local variant="${DESKTOP_VARIANT:?DESKTOP_VARIANT not set}"

    einfo "Resolving ISO URL for variant: ${variant}"

    if [[ -n "${ISO_URL:-}" ]]; then
        if [[ "${_ISO_AUTORESOLVED_VARIANT:-}" == "${variant}" ]]; then
            # Already auto-resolved for this exact variant — reuse.
            ISO_FILENAME="$(basename "${ISO_URL}")"
            return 0
        elif [[ -z "${_ISO_AUTORESOLVED_VARIANT:-}" ]]; then
            # URL came from a preset/env, not our own resolution — honor it verbatim.
            ISO_FILENAME="$(basename "${ISO_URL}")"
            einfo "Using custom ISO URL: ${ISO_URL}"
            return 0
        fi
        # Auto-resolved for a DIFFERENT variant (user changed DE via Back) — re-resolve.
        ISO_URL=""
    fi

    if ! command -v curl &>/dev/null; then
        die "curl is required to resolve the PorteuX ISO download URL"
    fi

    # Pick the asset whose filename matches porteux-...-<variant>-...-x86_64.iso
    ISO_URL=$(porteux_resolve_asset_url "/porteux-.*-${variant}-.*-x86_64\.iso$" || true)

    if [[ -z "${ISO_URL:-}" ]]; then
        # In dry-run we tolerate a missing/unreachable API (download is simulated).
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
            ewarn "Could not resolve ISO URL for '${variant}' (dry-run): using placeholder"
            ISO_FILENAME="porteux-${variant}-x86_64.iso"
            ISO_URL="https://github.com/porteux/porteux/releases/download/UNKNOWN/${ISO_FILENAME}"
            _ISO_AUTORESOLVED_VARIANT="${variant}"
            export ISO_URL ISO_FILENAME _ISO_AUTORESOLVED_VARIANT
            return 0
        fi
        die "Could not resolve a PorteuX ISO for variant '${variant}' from ${PORTEUX_RELEASE_API}.
Check network connectivity, or set a custom ISO_URL before running."
    fi

    ISO_FILENAME="$(basename "${ISO_URL}")"
    _ISO_AUTORESOLVED_VARIANT="${variant}"
    export ISO_URL ISO_FILENAME _ISO_AUTORESOLVED_VARIANT

    einfo "ISO URL: ${ISO_URL}"
    einfo "ISO filename: ${ISO_FILENAME}"
}

# _iso_ensure_filename — derive ISO_FILENAME from ISO_URL when unset.
# The URL resolver sets ISO_FILENAME during the wizard, but only ISO_URL is a
# CONFIG_VAR — so --install/resume (which load from the saved config) never get
# ISO_FILENAME and would hit "unbound variable" under set -u. Derive it here.
_iso_ensure_filename() {
    [[ -n "${ISO_FILENAME:-}" ]] && return 0
    [[ -n "${ISO_URL:-}" ]] || die "ISO_URL not set — cannot derive ISO filename"
    ISO_FILENAME="$(basename "${ISO_URL}")"
    export ISO_FILENAME
}

# _iso_ensure_file — ISO_FILE: the file that iso_download has left on the target
# With --resume that phase is skipped, and nothing else said where the file is.
_iso_ensure_file() {
    _iso_ensure_filename
    ISO_FILE="${ISO_FILE:-${MOUNTPOINT}/tmp/${ISO_FILENAME}}"
    export ISO_FILE
    [[ "${DRY_RUN:-0}" == "1" || -f "${ISO_FILE}" ]] ||
        die "The downloaded ISO (${ISO_FILE}) is not on the disk. Run ./install.sh --resume to download it again."
}

# iso_download — Download the PorteuX ISO
# Expects: ISO_URL, MOUNTPOINT (derives ISO_FILENAME from ISO_URL if unset)
iso_download() {
    _iso_ensure_filename
    local download_dir="${MOUNTPOINT}/tmp"
    mkdir -p "${download_dir}"

    local iso_path="${download_dir}/${ISO_FILENAME}"
    ISO_FILE="${iso_path}"
    export ISO_FILE

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would download ${ISO_URL} → ${iso_path}"
        return 0
    fi

    # If a (possibly partial) file exists, compare its size to the remote:
    # skip if already complete, otherwise resume the rest. Never blindly trust
    # an existing file — an interrupted download leaves a truncated ISO.
    if [[ -f "${iso_path}" ]]; then
        local remote_size local_size
        remote_size=$(curl -fsSLI "${ISO_URL}" 2>/dev/null \
            | awk 'tolower($1)=="content-length:"{v=$2} END{gsub(/\r/,"",v); print v}')
        local_size=$(stat -c%s "${iso_path}" 2>/dev/null || echo 0)
        if [[ -n "${remote_size}" && "${local_size}" == "${remote_size}" ]]; then
            einfo "ISO already complete (${local_size} bytes): ${iso_path}"
            return 0
        fi
        einfo "Resuming partial ISO download (${local_size}/${remote_size:-?} bytes)..."
    else
        einfo "Downloading ISO: ${ISO_FILENAME}"
    fi

    # -C - resumes from where a previous attempt stopped; --retry rides out
    # transient drops; try's "Retry" also resumes (same flags).
    try "Downloading PorteuX ISO" \
        curl -fSL -C - --retry 5 --retry-delay 3 --progress-bar \
            -o "${iso_path}" "${ISO_URL}"

    einfo "ISO downloaded: ${iso_path}"
}

# _release_asset_sha256 — Checksum of the file at URL $1, from the release metadata
# Prints nothing when there is none.
_release_asset_sha256() {
    # A mirror has no sums there, and asking takes minutes without a network
    [[ "$1" == https://github.com/porteux/* ]] || return 0
    # Loads the metadata when this run has not needed it yet
    if [[ -z "${_PORTEUX_RELEASE_JSON:-}" ]]; then porteux_resolve_asset_url "." >/dev/null || true; fi
    grep -oE '"(digest|browser_download_url)": *("[^"]*"|null)' <<< "${_PORTEUX_RELEASE_JSON:-}" \
        | awk -v url="\"$1\"" '/^"digest"/ { sum=$0 } /^"browser/ { if (index($0, url)) { print sum; exit }; sum="" }' \
        | sed -n 's/.*"sha256:\([0-9a-f]\{64\}\)"$/\1/p' || true
}

# iso_verify — Verify ISO integrity (if checksum available)
iso_verify() {
    _iso_ensure_file
    local iso_path="${ISO_FILE}"

    einfo "Verifying ISO integrity..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would verify ISO"
        return 0
    fi

    if [[ ! -f "${iso_path}" ]]; then
        die "ISO file not found: ${iso_path}"
    fi

    # Older releases have a sha256sum.txt next to the ISO, since 3.0 the only sum is in
    # the list of files of the release
    local expected_hash actual_hash
    expected_hash=$(curl -fsSL --max-time 10 "$(dirname "${ISO_URL:-}")/sha256sum.txt" 2>/dev/null \
        | awk -v f="${ISO_FILENAME}" 'index($0, f) { print $1; exit }') || expected_hash=""
    [[ -n "${expected_hash}" ]] || expected_hash=$(_release_asset_sha256 "${ISO_URL:-}")
    if [[ -n "${expected_hash}" ]]; then
        actual_hash=$(sha256sum "${iso_path}" | awk '{print $1}')
        if [[ "${actual_hash}" != "${expected_hash}" ]]; then
            eerror "SHA256 mismatch!"
            eerror "  Expected: ${expected_hash}"
            eerror "  Actual:   ${actual_hash}"
            # Its size may be right, and then the next run would not download it again
            rm -f "${iso_path}"
            eerror "The damaged file was removed. Run ./install.sh --resume to download it again."
            return 1
        fi
        einfo "SHA256 verification passed"
    else
        ewarn "No checksum found for ${ISO_FILENAME}, skipping verification"
    fi

    # Basic sanity check: file size should be > 100MB
    local size_bytes
    size_bytes=$(stat -c%s "${iso_path}" 2>/dev/null || stat -f%z "${iso_path}" 2>/dev/null || echo 0)
    local min_size=$((100 * 1024 * 1024))
    if [[ ${size_bytes} -lt ${min_size} ]]; then
        eerror "ISO file is suspiciously small (${size_bytes} bytes)"
        return 1
    fi

    einfo "ISO verification passed (${size_bytes} bytes)"
}

# iso_extract — Extract ISO contents to the target partition
# Expects: ISO_FILE, MOUNTPOINT
iso_extract() {
    _iso_ensure_file
    local iso_path="${ISO_FILE}"
    local target="${MOUNTPOINT:?MOUNTPOINT not set}"

    einfo "Extracting ISO to ${target}..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would extract ${iso_path} → ${target}"
        return 0
    fi
    # Writing over modules that are in use takes this system down
    require_disk_not_live "$(whole_disk_of "${ROOT_PARTITION:-}")"

    # Create mount point for ISO
    local iso_mount
    iso_mount=$(mktemp -d "${TMPDIR:-/tmp}/porteux-iso-mount.XXXXXX")

    try "Mounting ISO" mount -o loop,ro "${iso_path}" "${iso_mount}"

    # Copy all contents from ISO to target
    einfo "Copying ISO contents to target..."
    # The files of the ISO have an owner, and FAT32 cannot keep one: cp -a ends with an
    # error there, however often it is repeated (porteux#5)
    local how="-a"
    if target_on_fat; then how="-rL"; fi
    try "Extracting ISO contents" cp "${how}" "${iso_mount}/." "${target}/"

    # Unmount ISO
    try "Unmounting ISO" umount "${iso_mount}"
    rmdir "${iso_mount}"

    # Verify key directories exist
    if [[ ! -d "${target}/${PORTEUX_MODULES_DIR}" ]]; then
        ewarn "Creating modules directory: ${target}/${PORTEUX_MODULES_DIR}"
        mkdir -p "${target}/${PORTEUX_MODULES_DIR}"
    fi

    if [[ ! -d "${target}/${PORTEUX_OPTIONAL_DIR}" ]]; then
        mkdir -p "${target}/${PORTEUX_OPTIONAL_DIR}"
    fi

    einfo "ISO extracted successfully"
}

# iso_cleanup — Remove the downloaded ISO, called once its contents are safe on disk
iso_cleanup() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    rm -f "${MOUNTPOINT}"/tmp/porteux-*.iso
}
