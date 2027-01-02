#!/usr/bin/env bash
# hardware.sh — Hardware detection: CPU, GPU, disks, ESP, installed OSes, peripherals
source "${LIB_DIR}/protection.sh"

# --- CPU Detection ---

# detect_cpu — Detect CPU vendor, model name, core count
# No CPU_MARCH detection (PorteuX uses binary packages, not source-compiled)
detect_cpu() {
    CPU_VENDOR=$(grep -m1 'vendor_id' /proc/cpuinfo 2>/dev/null | awk -F': ' '{print $2}') || CPU_VENDOR="unknown"
    CPU_MODEL=$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | awk -F': ' '{print $2}') || CPU_MODEL="unknown"
    CPU_CORES=$(nproc 2>/dev/null) || CPU_CORES=4

    export CPU_VENDOR CPU_MODEL CPU_CORES

    einfo "CPU: ${CPU_MODEL}"
    einfo "CPU cores: ${CPU_CORES}"
}

# --- GPU Detection ---

# _classify_gpu_vendor — Return vendor name from PCI vendor ID
_classify_gpu_vendor() {
    case "$1" in
        "${GPU_VENDOR_NVIDIA}") echo "nvidia" ;;
        "${GPU_VENDOR_AMD}")    echo "amd" ;;
        "${GPU_VENDOR_INTEL}")  echo "intel" ;;
        *)                      echo "unknown" ;;
    esac
}

# detect_gpu — Detect all GPUs, classify iGPU/dGPU, detect hybrid setups
detect_gpu() {
    GPU_VENDOR=""
    GPU_DEVICE_ID=""
    GPU_DEVICE_NAME=""
    GPU_DRIVER=""
    GPU_USE_NVIDIA_OPEN="no"
    HYBRID_GPU="no"
    IGPU_VENDOR=""
    IGPU_DEVICE_NAME=""
    DGPU_VENDOR=""
    DGPU_DEVICE_NAME=""

    # Collect all GPU lines from lspci
    local -a gpu_lines=()
    local line
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        gpu_lines+=("${line}")
    done < <(lspci -nn 2>/dev/null | grep -i 'vga\|3d\|display' || true)

    if [[ ${#gpu_lines[@]} -eq 0 ]]; then
        ewarn "No GPU detected via lspci"
        GPU_VENDOR="unknown"
        GPU_DRIVER="mesa-dri"
        export GPU_VENDOR GPU_DEVICE_ID GPU_DEVICE_NAME GPU_DRIVER GPU_USE_NVIDIA_OPEN
        export HYBRID_GPU IGPU_VENDOR IGPU_DEVICE_NAME DGPU_VENDOR DGPU_DEVICE_NAME
        return
    fi

    # Parse each GPU: extract PCI slot, vendor ID, device ID, name
    local -a gpu_slots=() gpu_vendor_ids=() gpu_device_ids=() gpu_names=() gpu_vendors=()
    local gpu_line
    for gpu_line in "${gpu_lines[@]}"; do
        einfo "GPU line: ${gpu_line}"

        # PCI slot is the first field (e.g. "00:02.0" or "01:00.0")
        local pci_slot
        pci_slot=$(echo "${gpu_line}" | awk '{print $1}') || true

        # Extract vendor:device from [xxxx:yyyy]
        local pci_ids
        pci_ids=$(echo "${gpu_line}" | grep -o '\[[0-9a-fA-F]\{4\}:[0-9a-fA-F]\{4\}\]' | tail -1) || true
        local vid did
        vid=$(echo "${pci_ids}" | tr -d '[]' | cut -d: -f1)
        did=$(echo "${pci_ids}" | tr -d '[]' | cut -d: -f2)

        local vname
        vname=$(_classify_gpu_vendor "${vid}")

        local dname
        dname=$(echo "${gpu_line}" | sed 's/.*: //')

        gpu_slots+=("${pci_slot}")
        gpu_vendor_ids+=("${vid}")
        gpu_device_ids+=("${did}")
        gpu_names+=("${dname}")
        gpu_vendors+=("${vname}")
    done

    if [[ ${#gpu_lines[@]} -ge 2 ]]; then
        # Multiple GPUs — classify iGPU vs dGPU by VENDOR COMPOSITION.
        # NVIDIA is always discrete, Intel always integrated; AMD is decided
        # from what else is present. The old "AMD on PCI bus 00 = iGPU"
        # heuristic was wrong: modern AMD APU iGPUs sit on a high bus
        # (c1:/64:), never 00 — that slot belongs to the Intel iGPU. It
        # misclassified AMD-iGPU + NVIDIA-dGPU laptops (Legion/ROG AMD),
        # which then lost hybrid/PRIME handling entirely. Fixed first in the
        # Gentoo installer, then void (c3f2020).
        local igpu_idx=-1 dgpu_idx=-1
        local i
        local -a amd_idxs=()
        for (( i=0; i<${#gpu_lines[@]}; i++ )); do
            local vendor="${gpu_vendors[$i]}"
            case "${vendor}" in
                nvidia) dgpu_idx=${i} ;;
                intel)  igpu_idx=${i} ;;
                amd)    amd_idxs+=("${i}") ;;
            esac
        done

        if (( ${#amd_idxs[@]} == 1 )); then
            if [[ ${dgpu_idx} -ge 0 && ${igpu_idx} -lt 0 ]]; then
                igpu_idx=${amd_idxs[0]}        # AMD iGPU + NVIDIA dGPU
            elif [[ ${igpu_idx} -ge 0 && ${dgpu_idx} -lt 0 ]]; then
                dgpu_idx=${amd_idxs[0]}        # Intel iGPU + AMD dGPU
            else
                dgpu_idx=${amd_idxs[0]}        # AMD as the extra GPU
            fi
        elif (( ${#amd_idxs[@]} >= 2 )); then
            # AMD iGPU + AMD dGPU (e.g. Framework 16): same driver either
            # way, assign deterministically so hybrid is reported correctly.
            igpu_idx=${amd_idxs[0]}
            dgpu_idx=${amd_idxs[1]}
        fi

        if [[ ${igpu_idx} -ge 0 && ${dgpu_idx} -ge 0 ]]; then
            HYBRID_GPU="yes"
            IGPU_VENDOR="${gpu_vendors[$igpu_idx]}"
            IGPU_DEVICE_NAME="${gpu_names[$igpu_idx]}"
            DGPU_VENDOR="${gpu_vendors[$dgpu_idx]}"
            DGPU_DEVICE_NAME="${gpu_names[$dgpu_idx]}"

            # Primary GPU_VENDOR = dGPU vendor (controls driver install)
            GPU_VENDOR="${DGPU_VENDOR}"
            GPU_DEVICE_ID="${gpu_device_ids[$dgpu_idx]}"
            GPU_DEVICE_NAME="${DGPU_DEVICE_NAME}"

            # Get driver recommendation from dGPU
            local recommendation
            recommendation=$(get_gpu_recommendation "${gpu_vendor_ids[$dgpu_idx]}" "${gpu_device_ids[$dgpu_idx]}")
            GPU_DRIVER=$(echo "${recommendation}" | cut -d'|' -f1)
            GPU_USE_NVIDIA_OPEN=$(echo "${recommendation}" | cut -d'|' -f2)

            einfo "Hybrid GPU detected: iGPU=${IGPU_DEVICE_NAME} + dGPU=${DGPU_DEVICE_NAME}"
        else
            # Multiple GPUs but can't classify — use first one
            HYBRID_GPU="no"
            GPU_VENDOR="${gpu_vendors[0]}"
            GPU_DEVICE_ID="${gpu_device_ids[0]}"
            GPU_DEVICE_NAME="${gpu_names[0]}"

            local recommendation
            recommendation=$(get_gpu_recommendation "${gpu_vendor_ids[0]}" "${gpu_device_ids[0]}")
            GPU_DRIVER=$(echo "${recommendation}" | cut -d'|' -f1)
            GPU_USE_NVIDIA_OPEN=$(echo "${recommendation}" | cut -d'|' -f2)
        fi
    else
        # Single GPU
        HYBRID_GPU="no"
        GPU_VENDOR="${gpu_vendors[0]}"
        GPU_DEVICE_ID="${gpu_device_ids[0]}"
        GPU_DEVICE_NAME="${gpu_names[0]}"

        local recommendation
        recommendation=$(get_gpu_recommendation "${gpu_vendor_ids[0]}" "${gpu_device_ids[0]}")
        GPU_DRIVER=$(echo "${recommendation}" | cut -d'|' -f1)
        GPU_USE_NVIDIA_OPEN=$(echo "${recommendation}" | cut -d'|' -f2)
    fi

    export GPU_VENDOR GPU_DEVICE_ID GPU_DEVICE_NAME GPU_DRIVER GPU_USE_NVIDIA_OPEN
    export HYBRID_GPU IGPU_VENDOR IGPU_DEVICE_NAME DGPU_VENDOR DGPU_DEVICE_NAME

    einfo "GPU: ${GPU_DEVICE_NAME} (${GPU_VENDOR})"
    einfo "Driver: ${GPU_DRIVER}"
    [[ "${HYBRID_GPU}" == "yes" ]] && einfo "Hybrid: ${IGPU_VENDOR} iGPU + ${DGPU_VENDOR} dGPU"
    [[ "${GPU_VENDOR}" == "nvidia" ]] && einfo "NVIDIA open kernel: ${GPU_USE_NVIDIA_OPEN}"
}

# --- ASUS ROG Detection ---

# detect_asus_rog — Detect ASUS ROG/TUF hardware via DMI
detect_asus_rog() {
    ASUS_ROG_DETECTED=0

    local board_vendor="" product_name=""
    if [[ -f /sys/class/dmi/id/board_vendor ]]; then
        board_vendor=$(cat /sys/class/dmi/id/board_vendor 2>/dev/null) || true
    fi
    if [[ -f /sys/class/dmi/id/product_name ]]; then
        product_name=$(cat /sys/class/dmi/id/product_name 2>/dev/null) || true
    fi

    if [[ "${board_vendor}" == *"ASUSTeK"* ]] && [[ "${product_name}" =~ (ROG|TUF) ]]; then
        ASUS_ROG_DETECTED=1
        einfo "ASUS ROG/TUF hardware detected: ${product_name}"
    fi

    export ASUS_ROG_DETECTED
}

# --- Microsoft Surface Detection ---

# detect_surface — Detect Microsoft Surface hardware via DMI
detect_surface() {
    SURFACE_DETECTED=0
    SURFACE_MODEL=""

    local sys_vendor="" product_name=""
    if [[ -f /sys/class/dmi/id/sys_vendor ]]; then
        sys_vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null) || true
    fi
    if [[ -f /sys/class/dmi/id/product_name ]]; then
        product_name=$(cat /sys/class/dmi/id/product_name 2>/dev/null) || true
    fi

    if [[ "${sys_vendor}" == "Microsoft Corporation" ]] && [[ "${product_name}" == Surface* ]]; then
        SURFACE_DETECTED=1
        SURFACE_MODEL="${product_name}"
        einfo "Microsoft Surface detected: ${product_name}"
    fi

    export SURFACE_DETECTED SURFACE_MODEL
}

# --- UMPC / Portrait Panel Detection ---

# detect_umpc — Detect UMPCs with portrait-native panels and hardware quirks.
# Sets panel orientation override + fbcon rotation so first boot displays
# correctly (GRUB menu, console, SDDM/Plasma/GNOME). Also flags ALC287
# Auto-Mute quirk and GPD fan-daemon need.
#
# panel_orientation= values (DRM cmdline override consumed by KMS):
#   normal | upside_down | left_side_up | right_side_up
# Pocket 4 + MiniBook X panels are physically rotated such that, without
# correction, image top appears on user's LEFT. Empirically validated by
# upstream community work (Rubenduburck/gpd-pocket-4-linux, sonnyp/linux-minibook-x):
# correct value is "right_side_up" paired with framebuffer console rotate=1.
#
# fbcon=rotate values: 0=normal, 1=CW90, 2=180, 3=CCW90
# _umpc_internal_panel_connector — Echo the DRM connector name (e.g. "DSI-1",
# "eDP-1") of a *connected* internal panel whose native/preferred mode is
# portrait (height > width). Used as a DMI fallback for Chuwi units that report
# generic/blank product/board strings, and to replace the hard-coded connector
# guess with the connector the kernel actually enumerates. Returns 1 if none.
_umpc_internal_panel_connector() {
    local c status modes w h name
    for c in /sys/class/drm/card*-DSI-* /sys/class/drm/card*-eDP-*; do
        [[ -d "${c}" && -f "${c}/status" && -f "${c}/modes" ]] || continue
        read -r status < "${c}/status" 2>/dev/null || continue
        [[ "${status}" == "connected" ]] || continue
        read -r modes < "${c}/modes" 2>/dev/null || continue   # first line = preferred
        w="${modes%%x*}"
        h="${modes#*x}"; h="${h%%[^0-9]*}"
        [[ "${w}" =~ ^[0-9]+$ && "${h}" =~ ^[0-9]+$ ]] || continue
        if (( h > w )); then
            name="${c##*/}"          # e.g. card0-DSI-1
            echo "${name#card*-}"    # e.g. DSI-1
            return 0
        fi
    done
    return 1
}

detect_umpc() {
    UMPC_DETECTED=0
    UMPC_VENDOR=""
    UMPC_MODEL=""
    UMPC_PANEL_ORIENTATION=""
    UMPC_VIDEO_CONNECTOR=""
    UMPC_FBCON_ROTATE=""
    UMPC_ALC287_QUIRK=0
    UMPC_GPD_FAN=0

    local sys_vendor="" product_name="" board_name=""
    [[ -f /sys/class/dmi/id/sys_vendor ]] && sys_vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null) || true
    [[ -f /sys/class/dmi/id/product_name ]] && product_name=$(cat /sys/class/dmi/id/product_name 2>/dev/null) || true
    [[ -f /sys/class/dmi/id/board_name ]] && board_name=$(cat /sys/class/dmi/id/board_name 2>/dev/null) || true

    # GPD devices (sys_vendor == "GPD")
    if [[ "${sys_vendor}" == "GPD" ]]; then
        UMPC_VENDOR="GPD"
        # Match by product_name AND board_name to disambiguate (some GPD models
        # share product codes). Pocket = portrait, Win = landscape.
        case "${product_name}${board_name}" in
            *Pocket*4*|*G1628-04*)
                UMPC_DETECTED=1
                UMPC_MODEL="Pocket 4"
                UMPC_PANEL_ORIENTATION="right_side_up"
                UMPC_VIDEO_CONNECTOR="eDP-1"
                UMPC_FBCON_ROTATE="1"
                UMPC_ALC287_QUIRK=1
                UMPC_GPD_FAN=1
                ;;
            *Pocket*3*|*G1618-03*)
                UMPC_DETECTED=1
                UMPC_MODEL="Pocket 3"
                UMPC_PANEL_ORIENTATION="right_side_up"
                UMPC_VIDEO_CONNECTOR="eDP-1"
                UMPC_FBCON_ROTATE="1"
                UMPC_GPD_FAN=1
                ;;
            *Win*Mini*|*G1617*)
                UMPC_DETECTED=1
                UMPC_MODEL="Win Mini"
                # Landscape panel — no rotation needed
                UMPC_GPD_FAN=1
                ;;
            *Win*Max*2*|*G1619-04*|*G1619-05*)
                UMPC_DETECTED=1
                UMPC_MODEL="Win Max 2"
                UMPC_GPD_FAN=1
                ;;
            *Win*4*|*G1618-04*)
                UMPC_DETECTED=1
                UMPC_MODEL="Win 4"
                UMPC_GPD_FAN=1
                ;;
        esac
    fi

    # Chuwi MiniBook X (Intel N100/N150, 10.51" 1920x1200 portrait-native panel
    # driven over DSI bridge — connector is DSI-1, not eDP-1)
    if [[ "${sys_vendor}" == CHUWI* ]]; then
        local _chuwi_conn=""
        case "${product_name}${board_name}" in
            *MiniBook*X*)
                UMPC_DETECTED=1
                UMPC_MODEL="${product_name}"
                ;;
            *)
                # Some MiniBook X units report generic/blank DMI ("Default
                # string", "To be filled by O.E.M.") with no "MiniBook" in
                # product or board name. Fall back to the defining trait: a
                # connected portrait-native internal panel.
                _chuwi_conn=$(_umpc_internal_panel_connector) || true
                if [[ -n "${_chuwi_conn}" ]]; then
                    UMPC_DETECTED=1
                    UMPC_MODEL="${product_name:-MiniBook X}"
                    ewarn "Chuwi with generic DMI — portrait panel on ${_chuwi_conn}, assuming MiniBook X"
                fi
                ;;
        esac
        if [[ "${UMPC_DETECTED}" == "1" && "${UMPC_VENDOR}" != "CHUWI" ]]; then
            UMPC_VENDOR="CHUWI"
            UMPC_PANEL_ORIENTATION="right_side_up"
            UMPC_FBCON_ROTATE="1"
            # Prefer the connector the kernel actually enumerates over the
            # historical hard-coded "DSI-1" guess (some firmware exposes the
            # panel as DSI-2 or eDP-1, which silently breaks panel_orientation).
            [[ -z "${_chuwi_conn}" ]] && { _chuwi_conn=$(_umpc_internal_panel_connector) || true; }
            UMPC_VIDEO_CONNECTOR="${_chuwi_conn:-DSI-1}"
        fi
    fi

    if [[ "${UMPC_DETECTED}" == "1" ]]; then
        einfo "UMPC detected: ${UMPC_VENDOR} ${UMPC_MODEL}"
        if [[ -n "${UMPC_PANEL_ORIENTATION}" ]]; then
            einfo "  Panel orientation: ${UMPC_PANEL_ORIENTATION} on ${UMPC_VIDEO_CONNECTOR} (fbcon=rotate:${UMPC_FBCON_ROTATE})"
        fi
        [[ "${UMPC_ALC287_QUIRK}" == "1" ]] && einfo "  ALC287 Auto-Mute quirk: will install runtime fix"
        [[ "${UMPC_GPD_FAN}" == "1" ]] && einfo "  GPD fan: will write POST-INSTALL note (manual install required)"
    fi

    export UMPC_DETECTED UMPC_VENDOR UMPC_MODEL UMPC_PANEL_ORIENTATION
    export UMPC_VIDEO_CONNECTOR UMPC_FBCON_ROTATE UMPC_ALC287_QUIRK UMPC_GPD_FAN
}

# --- Peripheral Detection ---

# detect_bluetooth — Detect Bluetooth hardware via /sys/class/bluetooth
detect_bluetooth() {
    BLUETOOTH_DETECTED=0
    if [[ -d /sys/class/bluetooth ]] && ls /sys/class/bluetooth/hci* &>/dev/null 2>&1; then
        BLUETOOTH_DETECTED=1
        einfo "Bluetooth hardware detected"
    fi
    export BLUETOOTH_DETECTED
}

# detect_fingerprint — Detect fingerprint readers via USB vendor IDs
detect_fingerprint() {
    FINGERPRINT_DETECTED=0
    if ! command -v lsusb &>/dev/null; then
        export FINGERPRINT_DETECTED; return 0
    fi
    local lsusb_out
    lsusb_out=$(lsusb 2>/dev/null) || true
    # 06cb=Synaptics, 27c6=Goodix, 147e=AuthenTec, 138a=Validity
    if echo "${lsusb_out}" | grep -qiE '06cb:|27c6:|147e:|138a:'; then
        FINGERPRINT_DETECTED=1
        einfo "Fingerprint reader detected"
    # 04f3=Elan (ambivalent — touchpads and fingerprint — look for "fingerprint" in description)
    elif echo "${lsusb_out}" | grep -qi '04f3:' && echo "${lsusb_out}" | grep -qi 'fingerprint\|fprint'; then
        FINGERPRINT_DETECTED=1
        einfo "Fingerprint reader detected (Elan)"
    fi
    export FINGERPRINT_DETECTED
}

# detect_thunderbolt — Detect Thunderbolt controllers via sysfs or lspci
detect_thunderbolt() {
    THUNDERBOLT_DETECTED=0
    if [[ -d /sys/bus/thunderbolt/devices ]] && ls /sys/bus/thunderbolt/devices/[0-9]* &>/dev/null 2>&1; then
        THUNDERBOLT_DETECTED=1
        einfo "Thunderbolt controller detected"
    elif lspci -nn 2>/dev/null | grep -qi 'thunderbolt\|USB4'; then
        THUNDERBOLT_DETECTED=1
        einfo "Thunderbolt controller detected (lspci)"
    fi
    export THUNDERBOLT_DETECTED
}

# detect_sensors — Detect IIO sensors (accelerometer, gyroscope, ALS)
detect_sensors() {
    SENSORS_DETECTED=0
    if [[ -d /sys/bus/iio/devices ]]; then
        local dev
        for dev in /sys/bus/iio/devices/iio:device*; do
            [[ -d "${dev}" ]] || continue
            local dev_name
            dev_name=$(cat "${dev}/name" 2>/dev/null) || continue
            case "${dev_name}" in
                *accel*|*gyro*|*als*|*light*|*incli*)
                    SENSORS_DETECTED=1; einfo "IIO sensor detected: ${dev_name}"; break ;;
            esac
        done
    fi
    export SENSORS_DETECTED
}

# detect_webcam — Detect webcam via /sys/class/video4linux
detect_webcam() {
    WEBCAM_DETECTED=0
    if [[ -d /sys/class/video4linux ]]; then
        local dev
        for dev in /sys/class/video4linux/video*; do
            [[ -d "${dev}" ]] || continue
            local dev_name
            dev_name=$(cat "${dev}/name" 2>/dev/null) || true
            if [[ -n "${dev_name}" ]]; then
                WEBCAM_DETECTED=1; einfo "Webcam detected: ${dev_name}"; break
            fi
        done
    fi
    export WEBCAM_DETECTED
}

# detect_wwan — Detect WWAN LTE modem via PCI (Intel XMM7360)
detect_wwan() {
    WWAN_DETECTED=0
    if lspci -nnd 8086:7360 2>/dev/null | grep -q .; then
        WWAN_DETECTED=1
        einfo "WWAN modem detected: Intel XMM7360 LTE Advanced"
    fi
    export WWAN_DETECTED
}

# --- Disk Detection ---

# detect_disks — List available block devices
# Populates AVAILABLE_DISKS array: "device|size|model|transport"
detect_disks() {
    declare -ga AVAILABLE_DISKS=()

    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        local name size model tran
        read -r name size model tran <<< "${line}"
        AVAILABLE_DISKS+=("${name}|${size}|${model:-unknown}|${tran:-unknown}")
        einfo "Disk: /dev/${name} -- ${size} -- ${model:-unknown} (${tran:-unknown})"
    done < <(lsblk -dno NAME,SIZE,MODEL,TRAN 2>/dev/null | grep -v '^loop\|^sr\|^rom\|^ram\|^zram')

    export AVAILABLE_DISKS

    if [[ ${#AVAILABLE_DISKS[@]} -eq 0 ]]; then
        ewarn "No suitable disks detected"
    fi
}

# get_disk_list_for_dialog — Format disks for dialog menu
get_disk_list_for_dialog() {
    local entry
    for entry in "${AVAILABLE_DISKS[@]}"; do
        local name size model tran
        IFS='|' read -r name size model tran <<< "${entry}"
        echo "/dev/${name}"
        echo "${size} ${model} (${tran})"
    done
}

# --- ESP / Windows Detection ---

# detect_esp — Find existing EFI System Partitions
# Populates ESP_PARTITIONS array and checks for Windows
detect_esp() {
    declare -ga ESP_PARTITIONS=()
    WINDOWS_DETECTED=0
    WINDOWS_ESP=""

    # Use lsblk to find EFI System Partitions by GPT type GUID, or 0xef in an MS-DOS table:
    # an installation made in BIOS mode has it. So has a live medium, which is an ISO.
    local part parttype
    while IFS=' ' read -r part parttype; do
        [[ -z "${part}" || -z "${parttype}" ]] && continue
        if [[ "${parttype,,}" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]] ||
           [[ "${parttype}" == "0xef" && "$(lsblk -dnro FSTYPE "$(whole_disk_of "${part}")" 2>/dev/null)" != "iso9660" ]]; then
            ESP_PARTITIONS+=("${part}")
            einfo "Found ESP: ${part}"

            # Check for Windows Boot Manager
            local tmp_mount
            tmp_mount=$(mktemp -d /tmp/esp-check-XXXXXX)
            # FAT has no journal that a read-only mount would replay. Nothing else is
            # mounted here, whatever the type of the partition says.
            if mount -t vfat -o ro "${part}" "${tmp_mount}" 2>/dev/null; then
                if [[ -d "${tmp_mount}/EFI/Microsoft/Boot" ]]; then
                    WINDOWS_DETECTED=1
                    WINDOWS_ESP="${part}"
                    einfo "Windows Boot Manager found on ${part}"
                fi
                umount "${tmp_mount}" 2>/dev/null || true
            fi
            rmdir "${tmp_mount}" 2>/dev/null || true
        fi
    done < <(lsblk -lno PATH,PARTTYPE 2>/dev/null)

    export ESP_PARTITIONS WINDOWS_DETECTED WINDOWS_ESP
}

# --- Installed OS Detection ---

# detect_installed_oses — Scan partitions for installed operating systems
# Populates DETECTED_OSES associative array: partition -> OS name
detect_installed_oses() {
    declare -gA DETECTED_OSES=()
    LINUX_DETECTED=0
    # Filesystems nobody can say of whether a system is on them (void#56)
    declare -g UNREADABLE_PARTITIONS=""

    einfo "Scanning for installed operating systems..."

    # BitLocker: nobody can look into it, and an old blkid has no name for it, so a whole Windows
    # looked like an empty partition. Only partitions: a whole disk or a CD is not read.
    local part type fstype
    while read -r part type fstype; do
        [[ "${type}" == "part" ]] || continue
        case "${fstype}" in
            BitLocker) ;;
            ""|ntfs)   _is_bitlocker "${part}" || continue ;;
            *)         continue ;;
        esac
        DETECTED_OSES["${part}"]="Windows (BitLocker encrypted)"
        WINDOWS_DETECTED=1
    done < <(lsblk -lno PATH,TYPE,FSTYPE 2>/dev/null)
    export WINDOWS_DETECTED

    while IFS=' ' read -r part fstype; do
        [[ -z "${part}" || -z "${fstype}" ]] && continue
        if [[ "${DETECTED_OSES[${part}]:-}" == *BitLocker* ]]; then continue; fi

        # Skip ESP partitions
        local esp
        for esp in "${ESP_PARTITIONS[@]}"; do
            [[ "${part}" == "${esp}" ]] && continue 2
        done

        case "${fstype}" in
            ext2|ext3|ext4|xfs|f2fs)
                _detect_linux_on_partition "${part}" "${fstype}" ""
                ;;
            btrfs)
                _detect_linux_on_partition "${part}" "${fstype}" ""
                # Always: with one system found there can be another next to it, and the
                # user has to read the names of all that would be erased
                _detect_linux_on_partition "${part}" "${fstype}" "subvolid=5"
                ;;
            ntfs)
                _detect_ntfs_on_partition "${part}"
                ;;
        esac
    done < <(lsblk -lno PATH,FSTYPE 2>/dev/null | awk '$2 != "" {print}')

    # Like a container: that nobody can look into it is enough to ask for ERASE
    for part in ${UNREADABLE_PARTITIONS}; do
        # The second look at a btrfs can have found what the first one did not see
        [[ -z "${DETECTED_OSES[${part}]:-}" ]] || continue
        DETECTED_OSES["${part}"]="Unreadable filesystem — contents unknown"
        LINUX_DETECTED=1
    done

    export LINUX_DETECTED DETECTED_OSES

    # Log results
    if [[ ${#DETECTED_OSES[@]} -gt 0 ]]; then
        local p
        for p in "${!DETECTED_OSES[@]}"; do
            einfo "Detected OS: ${p} -> ${DETECTED_OSES[${p}]}"
        done
    else
        einfo "No other operating systems detected"
    fi

    serialize_detected_oses
}

# _note_unreadable <partition> — Nobody can say whether a system is on it, or another one
_note_unreadable() {
    local known="${DETECTED_OSES[$1]:-}"
    if [[ -n "${known}" ]]; then
        if [[ "${known}" != *"(and possibly others)" ]]; then DETECTED_OSES["$1"]="${known} (and possibly others)"; fi
        return 0
    fi
    if [[ " ${UNREADABLE_PARTITIONS:-} " != *" $1 "* ]]; then UNREADABLE_PARTITIONS+=" $1"; fi
}

# _journal_replayed <partition> — Is it mounted, and not in a way that skips the journal?
_journal_replayed() {
    local options
    _device_in_use "$1" || return 1
    # Nothing for the second disk of a btrfs: then nobody knows
    options=$(findmnt -rn -o OPTIONS -S "$1" 2>/dev/null) || options=""
    [[ -n "${options}" && "${options}" != *nologreplay* && "${options}" != *norecovery* && "${options}" != *noload* ]]
}

# _os_releases <directory> <depth> — Every etc/os-release below it, one per line
# Fails when something could not be read: then the list says nothing about the rest.
#
# In a btrfs each subvolume can hold a system: @ of openSUSE, Ubuntu and Void, root of
# Fedora, @rootfs of Debian, or systems/arch of somebody with ideas of his own. Those
# three first: what else is there may be an old copy. Deeper than 2 only in a mount of our
# own: below that of somebody else other disks can be mounted, and network ones. Not into
# a Nix store: it has tens of thousands of directories, and none of them is a system.
_os_releases() {
    local list rc=0
    local -a store=(-path '*/nix/store' -o -path '*/@nix/store')
    # /nix on a btrfs of its own; any other directory can be called store
    if [[ -d "$1/store/.links" ]]; then store+=(-o -path ./store); fi
    list=$(cd "$1" && find . -maxdepth "$2" \( "${store[@]}" \) -prune -o -path '*/etc/os-release' -print 2>/dev/null) || rc=1
    awk 'NF { n = 4; if ($0 ~ /^\.\/etc\//) n = 0; if ($0 ~ /^\.\/@\//) n = 1; if ($0 ~ /^\.\/root\//) n = 2; if ($0 ~ /^\.\/@rootfs\//) n = 3
              print n "\t" $0 }' <<< "${list}" | LC_ALL=C sort | cut -f2-
    return "${rc}"
}

# _os_releases_in_subvolumes <top level of a btrfs> — The same, however deep they lie
#
# _os_releases stops at four directories, and a subvolume can be anywhere. Asked only when
# that has found nothing: snapshots are subvolumes too, and their systems are old copies.
_os_releases_in_subvolumes() {
    local path list
    # Not read is not the same as empty
    list=$(btrfs subvolume list "$1" 2>/dev/null) || return 1
    while IFS= read -r path; do
        if [[ -n "${path}" && ( -e "$1/${path}/etc/os-release" || -L "$1/${path}/etc/os-release" ) ]]; then echo "./${path}/etc/os-release"; fi
    done < <(sed -n 's/^ID [0-9]* gen [0-9]* top level [0-9]* path //p' <<< "${list}")
}

# _os_name <directory> <file> — PRETTY_NAME from the os-release found there, or nothing
#
# Only from below that directory: a link in it can lead into the running system, whose
# name would then stand for the one on the disk. And as text one can show: somebody else
# has written it.
_os_name() {
    local base path="$1/$2" to name
    base=$(readlink -f "$1") || return 0
    if [[ -L "${path}" ]]; then
        to=$(readlink "${path}") || return 0
        if [[ "${to}" == /* ]]; then path="$1/${2%etc/os-release}${to}"; fi
    fi
    path=$(readlink -f "${path}") || return 0
    [[ "${path}" == "${base%/}/"* && -f "${path}" ]] || return 0
    name=$(head -c 65536 "${path}" 2>/dev/null | sed -n 's/^PRETTY_NAME="\?\([^"]*\)"\?$/\1/p' | head -1 | \
        tr -d '[:cntrl:]\\|' | LC_ALL=C sed $'s/\302[\200-\237]/?/g') || true    # taken out, its neighbours could make a new one
    printf '%s' "${name:0:80}"
}

# _detect_linux_on_partition <partition> <fstype> [mount option] — Find /etc/os-release
#
# What cannot be read, or can be in the journal only, is noted as unreadable: "nothing
# found" has to mean that there is nothing.
_detect_linux_on_partition() {
    local part="$1" fstype="$2" option="${3:-}"
    local existing_mount="" tmp_mount needs_umount=0 unclear=0 files file name names="" replayed=0 depth=2
    if [[ "${option}" == "subvolid=5" ]]; then depth=4; fi

    # Check if already mounted; that says nothing about the other subvolumes
    if [[ -z "${option}" ]]; then existing_mount=$(findmnt -n -o TARGET "${part}" 2>/dev/null | head -1) || true; fi
    if _journal_replayed "${part}"; then replayed=1; fi

    if [[ -n "${existing_mount}" ]]; then
        tmp_mount="${existing_mount}"
    else
        tmp_mount=$(mktemp -d /tmp/os-detect-XXXXXX)
        if ! mount_untouched "${part}" "${fstype}" "${tmp_mount}" "${option}"; then
            rmdir "${tmp_mount}" 2>/dev/null || true
            _note_unreadable "${part}"
            return 0
        fi
        needs_umount=1
    fi

    names="${DETECTED_OSES[${part}]:-}"    # from the first look at a btrfs
    files=$(_os_releases "${tmp_mount}" "${depth}") || unclear=1
    if [[ -z "${files}" && "${option}" == "subvolid=5" ]]; then files=$(_os_releases_in_subvolumes "${tmp_mount}") || unclear=1; fi
    while IFS= read -r file; do
        [[ -n "${file}" ]] || continue
        name=$(_os_name "${tmp_mount}" "${file}")
        # NixOS: its os-release is a link into the store of the running system
        if [[ -z "${name}" && -e "${tmp_mount}/${file%os-release}NIXOS" ]]; then name="NixOS"; fi
        # Without a name (cut off by a crash, a link that leads nowhere from here) it is a
        # system all the same. This is what os-prober calls it.
        name="${name:-Unknown Linux distribution}"
        if [[ -z "${names}" ]]; then names="${name}"
        elif [[ "${names}" != "${name}" && "${names}" != "${name} (also "* && "${names}" != *"(also ${name})"* ]]; then
            names+=" (also ${name})"
        fi
    done <<< "${files}"
    if [[ -n "${names}" ]]; then
        DETECTED_OSES["${part}"]="${names}"
        LINUX_DETECTED=1
    fi

    if [[ "${needs_umount}" -eq 1 ]]; then release_untouched "${tmp_mount}" || unclear=1; fi
    if [[ -z "${names}" && ${unclear} -eq 0 && ${replayed} -eq 0 ]]; then
        # Not found, but the journal may know more. Mounted by somebody who skipped it:
        # nobody can ask the kernel now.
        if [[ "${needs_umount}" -eq 0 ]] || ! journal_is_empty "${part}" "${fstype}" "${tmp_mount}"; then unclear=1; fi
    fi
    if [[ "${needs_umount}" -eq 1 ]]; then rmdir "${tmp_mount}" 2>/dev/null || true; fi
    if [[ ${unclear} -ne 0 ]]; then _note_unreadable "${part}"; fi
    return 0
}

# _detect_ntfs_on_partition — Check if NTFS partition is a Windows system drive
_detect_ntfs_on_partition() {
    local part="$1"

    local existing_mount
    existing_mount=$(findmnt -n -o TARGET "${part}" 2>/dev/null | head -1) || true

    local tmp_mount="" needs_umount=0
    if [[ -n "${existing_mount}" ]]; then
        tmp_mount="${existing_mount}"
    else
        tmp_mount=$(mktemp -d /tmp/os-detect-XXXXXX)

        if ! mount_untouched "${part}" ntfs "${tmp_mount}"; then
            rmdir "${tmp_mount}" 2>/dev/null || true
            _note_unreadable "${part}"
            return
        fi
        needs_umount=1
    fi

    if [[ -d "${tmp_mount}/Windows/System32" ]]; then
        DETECTED_OSES["${part}"]="Windows (system)"
        WINDOWS_DETECTED=1
        export WINDOWS_DETECTED
    fi

    if [[ "${needs_umount}" -eq 1 ]]; then
        release_untouched "${tmp_mount}" || true
        rmdir "${tmp_mount}" 2>/dev/null || true
    fi
}

# serialize_detected_oses — DETECTED_OSES assoc array -> serialized string
# Format: "/dev/sda1=Windows|/dev/sda3=openSUSE Tumbleweed"
serialize_detected_oses() {
    local result="" part
    for part in "${!DETECTED_OSES[@]}"; do
        local name="${DETECTED_OSES[${part}]}"
        # Sanitize: replace | and = in OS names with -
        name="${name//|/-}"
        name="${name//=/-}"
        [[ -n "${result}" ]] && result+="|"
        result+="${part}=${name}"
    done
    DETECTED_OSES_SERIALIZED="${result}"
    export DETECTED_OSES_SERIALIZED
}

# deserialize_detected_oses — Serialized string -> DETECTED_OSES assoc array
# Restores WINDOWS_DETECTED and LINUX_DETECTED flags
deserialize_detected_oses() {
    declare -gA DETECTED_OSES=()
    WINDOWS_DETECTED="${WINDOWS_DETECTED:-0}"
    LINUX_DETECTED="${LINUX_DETECTED:-0}"

    local serialized="${DETECTED_OSES_SERIALIZED:-}"
    [[ -z "${serialized}" ]] && return 0

    local IFS='|'
    local entry
    for entry in ${serialized}; do
        local part="${entry%%=*}"
        local name="${entry#*=}"
        [[ -z "${part}" || -z "${name}" ]] && continue
        DETECTED_OSES["${part}"]="${name}"

        # Restore flags
        if [[ "${name}" == *"Windows"* ]]; then
            WINDOWS_DETECTED=1
        else
            LINUX_DETECTED=1
        fi
    done

    export DETECTED_OSES WINDOWS_DETECTED LINUX_DETECTED
}

# --- Full Detection ---

# detect_all_hardware — Run all hardware detection
detect_all_hardware() {
    einfo "=== Hardware Detection ==="
    detect_cpu
    detect_gpu
    detect_asus_rog
    detect_surface
    detect_umpc
    detect_bluetooth
    detect_fingerprint
    detect_thunderbolt
    detect_sensors
    detect_webcam
    detect_wwan
    detect_disks
    detect_esp
    detect_installed_oses
    einfo "=== Hardware Detection Complete ==="
}

# get_hardware_summary — Format hardware info for display
get_hardware_summary() {
    local summary=""
    summary+="CPU: ${CPU_MODEL:-unknown}\n"
    summary+="  Cores: ${CPU_CORES:-?}\n"
    summary+="\n"
    if [[ "${HYBRID_GPU:-no}" == "yes" ]]; then
        summary+="GPU: Hybrid (iGPU + dGPU)\n"
        summary+="  iGPU: ${IGPU_DEVICE_NAME:-unknown} (${IGPU_VENDOR:-unknown})\n"
        summary+="  dGPU: ${DGPU_DEVICE_NAME:-unknown} (${DGPU_VENDOR:-unknown})\n"
        summary+="  PRIME render offload: available\n"
    else
        summary+="GPU: ${GPU_DEVICE_NAME:-unknown}\n"
        summary+="  Vendor: ${GPU_VENDOR:-unknown}\n"
    fi
    summary+="  Driver: ${GPU_DRIVER:-none}\n"
    [[ "${GPU_VENDOR:-}" == "nvidia" ]] && summary+="  Open kernel: ${GPU_USE_NVIDIA_OPEN:-no}\n"
    [[ "${ASUS_ROG_DETECTED:-0}" == "1" ]] && summary+="  ASUS ROG/TUF: detected\n"
    [[ "${SURFACE_DETECTED:-0}" == "1" ]] && summary+="  Microsoft Surface: ${SURFACE_MODEL:-detected}\n"
    if [[ "${UMPC_DETECTED:-0}" == "1" ]]; then
        summary+="  UMPC: ${UMPC_VENDOR} ${UMPC_MODEL}\n"
        if [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
            summary+="    Panel rotation fix: ${UMPC_PANEL_ORIENTATION} on ${UMPC_VIDEO_CONNECTOR}\n"
        fi
    fi
    [[ "${BLUETOOTH_DETECTED:-0}" == "1" ]] && summary+="  Bluetooth: detected\n"
    [[ "${FINGERPRINT_DETECTED:-0}" == "1" ]] && summary+="  Fingerprint reader: detected\n"
    [[ "${THUNDERBOLT_DETECTED:-0}" == "1" ]] && summary+="  Thunderbolt: detected\n"
    [[ "${SENSORS_DETECTED:-0}" == "1" ]] && summary+="  IIO sensors: detected (2-in-1)\n"
    [[ "${WEBCAM_DETECTED:-0}" == "1" ]] && summary+="  Webcam: detected\n"
    [[ "${WWAN_DETECTED:-0}" == "1" ]] && summary+="  WWAN LTE: Intel XMM7360 detected\n"
    summary+="\n"
    summary+="Disks:\n"
    local entry
    for entry in "${AVAILABLE_DISKS[@]}"; do
        local name size model tran
        IFS='|' read -r name size model tran <<< "${entry}"
        summary+="  /dev/${name}: ${size} ${model} (${tran})\n"
    done
    summary+="\n"
    if [[ ${#ESP_PARTITIONS[@]} -gt 0 ]]; then
        summary+="ESP partitions: ${ESP_PARTITIONS[*]}\n"
    fi
    summary+="\n"
    if [[ ${#DETECTED_OSES[@]} -gt 0 ]]; then
        summary+="Detected operating systems:\n"
        local p
        for p in "${!DETECTED_OSES[@]}"; do
            summary+="  ${p}: ${DETECTED_OSES[${p}]}\n"
        done
    else
        summary+="Detected operating systems: none\n"
    fi
    printf '%s\n' "${summary//\\n/$'\n'}"
}
