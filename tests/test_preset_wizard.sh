#!/usr/bin/env bash
# tests/test_preset_wizard.sh — kreator po wczytaniu presetu (porteux#3).
#
# Usterki widoczne dopiero przy klawiaturze. Ekrany i run_wizard są prawdziwe;
# zaślepione są tylko okna dialogowe i polecenia dyskowe. Wzorzec: void#35.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _PORTEUX_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"
export NON_INTERACTIVE=1
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT
export LOG_FILE="${TEST_TMPDIR}/test.log"
export SKIPPED_LOG="${TEST_TMPDIR}/skipped.log"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export DRY_RUN=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/bootloader.sh"
source "${LIB_DIR}/preset.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"; (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"; (( FAIL++ )) || true
    fi
}

# ---------------------------------------------------------------------------
echo "=== Przeskok presetu: ekran haseł, gdy brakuje konta ==="

# _walk <"ekran=kod"...> — prawdziwy run_wizard na atrapach ekranów z listy
# z install.sh. Wypisuje ekrany odwiedzone po wyborze dysku.
_walk() {
    (
        local -a order
        read -ra order <<< "$(sed -n '/register_wizard_screens \\/,/screen_summary/p' \
            "${SCRIPT_DIR}/install.sh" | tr -d '\\' | tr '\n' ' ' | sed 's/register_wizard_screens//')"
        declare -A RC=()
        local pair s
        for pair in "$@"; do RC["${pair%=*}"]="${pair#*=}"; done
        _visit() {
            VISITED+=("${1#screen_}")
            # Kod jednorazowy: drugi raz ten sam ekran idzie dalej.
            local rc="${RC[$1]:-0}"
            RC["$1"]=0
            return "${rc}"
        }
        VISITED=()
        for s in "${order[@]}"; do eval "${s}() { _visit ${s}; }"; done
        register_wizard_screens "${order[@]}"
        run_wizard >/dev/null 2>&1
        local out="${VISITED[*]}"
        echo "${out#*disk_select}"
    )
}

export _PRESET_SKIP_TO_USER=1
export USERNAME="maciej" ROOT_PASSWORD_HASH='$6$a$b' USER_PASSWORD_HASH='$6$c$d'
assert_eq "komplet w presecie: prosto na podsumowanie" " summary" "$(_walk)"

for _missing in USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH; do
    assert_eq "brak ${_missing}: konto, potem podsumowanie" " user_config summary" \
        "$(unset "${_missing}"; _walk)"
done

assert_eq "Wstecz z ekranu konta: dalej już przegląd, bez przeskoku" \
    " user_config locale_config user_config preset_save summary" \
    "$(unset USERNAME; _walk screen_user_config=1)"

# Droga wstecz nie może zależeć od Esc na ekranie zapisu presetu: whiptail go
# nie obsługuje, a "No" prowadziło z powrotem na te same błędy.
assert_eq "Wstecz z podsumowania omija zapis presetu" \
    " summary user_config preset_save summary" "$(_walk screen_summary=1)"

dialog_menu() { echo "skip"; }
_PRESET_SKIP_TO_USER=1
screen_preset_load >/dev/null 2>&1 || true
assert_eq "nowa konfiguracja kasuje wcześniejszą zgodę na przeskok" "0" "${_PRESET_SKIP_TO_USER:-0}"
unset -f dialog_menu
unset _PRESET_SKIP_TO_USER

# ---------------------------------------------------------------------------
echo "=== Zapis presetu: Esc cofa, No idzie dalej ==="

dialog_msgbox() { :; }
preset_export() { EXPORTED+=("[$*]"); }

# _save <kod dialog_yesno> <kod inputbox> <ścieżka> [odpowiedź o hasłach] — kod ekranu
# i zapisane pliki. Bez odpowiedzi o hasłach: sam Enter, czyli to, na czym stoi kursor.
_save() {
    local yn="$1" in_rc="$2" path="$3" pw="${4:-}" rc=0
    local ROOT_PASSWORD_HASH="${ROOT_HASH-hash}" USER_PASSWORD_HASH="${USER_HASH-hash}"
    EXPORTED=()
    dialog_yesno() {
        if [[ "$1" != *Password* ]]; then return "${yn}"; fi
        if [[ -n "${pw}" ]]; then return "${pw}"; fi
        [[ "${3:-}" != "defaultno" ]]
    }
    dialog_inputbox() { [[ "${in_rc}" -eq 0 ]] || return "${in_rc}"; echo "${path}"; }
    screen_preset_save >/dev/null 2>&1 || rc=$?
    echo "${rc}:${EXPORTED[*]:-}"
}
assert_eq "No: dalej, bez zapisu"            "${TUI_NEXT}:"          "$(_save 1 0 /x)"
assert_eq "Esc w gumie (128): wstecz"        "${TUI_BACK}:"          "$(_save 128 0 /x)"
assert_eq "Esc w dialogu (255): wstecz"      "${TUI_BACK}:"          "$(_save 255 0 /x)"
assert_eq "Esc w polu ścieżki: wstecz"       "${TUI_BACK}:"          "$(_save 0 1 /x)"
assert_eq "pusta ścieżka: dalej, bez zapisu" "${TUI_NEXT}:"          "$(_save 0 0 "")"
assert_eq "Yes i ścieżka: zapis i dalej, po samym Enter bez haseł" "${TUI_NEXT}:[/x.conf]" "$(_save 0 0 /x.conf)"
assert_eq 'hasła w presecie dopiero po „Yes”'   "${TUI_NEXT}:[/x.conf with-passwords]" "$(_save 0 0 /x.conf 0)"
assert_eq "Esc w pytaniu o hasła (128): wstecz, bez zapisu" "${TUI_BACK}:" "$(_save 0 0 /x.conf 128)"
assert_eq "…także w dialog/whiptail (255)"      "${TUI_BACK}:"       "$(_save 0 0 /x.conf 255)"
assert_eq "jedno z dwóch haseł: też pyta" "${TUI_BACK}:" "$(ROOT_HASH="" _save 0 0 /x.conf 128)"
assert_eq "bez haseł w tej sesji nie ma o co pytać" "${TUI_NEXT}:[/x.conf]" "$(ROOT_HASH="" USER_HASH="" _save 0 0 /x.conf 0)"
assert_eq "okno po zapisie mówi, czy hasła są w pliku" "bez, z" "$(
    dialog_msgbox() { case "$2" in *"Passwords are not in it"*) echo -n bez ;; *) echo -n z ;; esac >&3; }
    { _save 0 0 /x.conf >/dev/null; echo -n ", " >&3; _save 0 0 /x.conf 0 >/dev/null; } 3>&1)"
# Na końcu kreatora config_save zapisuje CONFIG_FILE, z hasłami: preset pod tą nazwą byłby
# po chwili pełną konfiguracją
_save_paths() {
    (
        EXPORTED=(); CONFIG_FILE="${TEST_TMPDIR}/ta.conf"; echo 0 > "${TEST_TMPDIR}/ile"; ROOT_PASSWORD_HASH='hash'
        dialog_yesno() { [[ "${3:-}" != "defaultno" ]]; }
        dialog_msgbox() { echo "$1" >> "${TEST_TMPDIR}/okna2"; }; : > "${TEST_TMPDIR}/okna2"
        dialog_inputbox() { local n; n=$(<"${TEST_TMPDIR}/ile"); echo $(( n + 1 )) > "${TEST_TMPDIR}/ile"; if [[ ${n} -eq 0 ]]; then echo "${P1}"; else echo "${P2}"; fi; }
        P1="$1" P2="$2"; cd "${TEST_TMPDIR}"; screen_preset_save >/dev/null 2>&1; echo "${EXPORTED[*]:-} $(paste -sd'|' "${TEST_TMPDIR}/okna2")"
    )
}
assert_eq "plik tej instalacji to nie miejsce na preset: pyta o inny" "[/x.conf] Another Path, Please|Preset Saved" "$(_save_paths "${TEST_TMPDIR}/ta.conf" /x.conf)"
assert_eq "…także pod inną pisownią tej samej ścieżki" "[/x.conf] Another Path, Please|Preset Saved" "$(_save_paths "./../${TEST_TMPDIR##*/}/ta.conf" /x.conf)"
# --resume pracuje na prywatnej kopii, a na koniec wraca do zwykłej nazwy i zapisuje tam wszystko
assert_eq "…i nazwa, do której wróci --resume" "[/x.conf] Another Path, Please|Preset Saved" "$(_PLAIN_CONFIG_FILE="${TEST_TMPDIR}/zwykla.conf" _save_paths "${TEST_TMPDIR}/zwykla.conf" /x.conf)"
# readlink z busybox nic nie mówi o pliku, którego jeszcze nie ma
assert_eq "…także z readlink, który nie zna nieistniejących plików" "[/x.conf] Another Path, Please|Preset Saved" "$(readlink() { [[ -e "${*: -1}" ]] && command readlink "$@"; }; _save_paths "./../${TEST_TMPDIR##*/}/ta.conf" /x.conf)"
assert_eq "nigdzie nie da się zapisać, a pytania nikt nie czyta: nie kręci się bez końca" "${TUI_NEXT}:" "$(
    preset_export() { return 1; }; n=0; dialog_msgbox() { (( n++ )) || true; if (( n > 20 )); then echo "BEZ KONCA" >&2; exit 9; fi; }; _save 0 0 /x.conf)"
assert_eq "zapis się nie udał: okno nie mówi, że się udał" "Preset Not Saved" "$(
    preset_export() { [[ -e "${TEST_TMPDIR}/drugi" ]] || { touch "${TEST_TMPDIR}/drugi"; return 1; }; }; rm -f "${TEST_TMPDIR}/drugi"
    dialog_msgbox() { echo "$1" >&3; }; { _save 0 0 /x.conf >/dev/null; } 3>&1 | head -1)"

# ---------------------------------------------------------------------------
echo "=== Preset, którego nie da się bezpiecznie wczytać (porteux#8) ==="
mkdir -p "${TEST_TMPDIR}/must [1] Line"
_bad="${TEST_TMPDIR}/must [1] Line/zly.conf"; printf '%s\n' "KEYMAP='de'" 'HOSTNAME="$(id)"' > "${_bad}"
_import() {
    (
        KEYMAP=pl HOSTNAME=moj TARGET_DISK=/dev/sda _PRESET_SKIP_TO_USER=""
        dialog_menu() { echo file; }; dialog_inputbox() { echo "${_bad}"; }; dialog_yesno() { echo "PYTANIE" >> "${TEST_TMPDIR}/okna"; }
        dialog_msgbox() { echo "$1" >> "${TEST_TMPDIR}/okna"; echo "$2" > "${TEST_TMPDIR}/powod"; }
        : > "${TEST_TMPDIR}/okna"; rc=0; screen_preset_load >/dev/null 2>&1 || rc=$?
        echo "${rc} ${KEYMAP} ${HOSTNAME} ${TARGET_DISK} skok=${_PRESET_SKIP_TO_USER:-} $(paste -sd'|' "${TEST_TMPDIR}/okna")"
    )
}
assert_eq "komunikat i powrót, nic nie wczytane, bez pytania o przeskok" \
    "${TUI_BACK} pl moj /dev/sda skok= Preset Not Loaded" "$(_import)"
assert_eq "…z numerem linii i nazwą zmiennej" "1" "$(grep -c 'Line 2 .*HOSTNAME' "${TEST_TMPDIR}/powod" || true)"
assert_eq "…i nic poza powodem" "0" "$(grep -c 'INFO\|WARN' "${TEST_TMPDIR}/powod" || true)"

# ---------------------------------------------------------------------------
echo "=== btrfs: z układem i bez subwolumenów ==="

# _btrfs_mounts <czy @ jest już na dysku 0/1> — prawdziwy mount_filesystems
# z zaślepkami zamiast mount/umount/btrfs. Wypisuje montowania i układ.
_btrfs_mounts() {
    (
        local has_at="$1"
        CALLS="${TEST_TMPDIR}/mnt"; : > "${CALLS}"
        MOUNTPOINT="${TEST_TMPDIR}/target"; rm -rf "${MOUNTPOINT}"
        DRY_RUN=0 FILESYSTEM=btrfs ROOT_PARTITION=/dev/fake2 ESP_PARTITION=/dev/fake1 SWAP_TYPE=zram
        mountpoint() { local IFS=" "; [[ "${*: -1}" == "${MOUNTPOINT}" ]] && grep -q '^mount /dev/fake2' "${CALLS}"; }
        # mount_filesystems ma lokalne IFS=":", które widać też tutaj.
        mount() { local IFS=" "; echo "mount ${*//${MOUNTPOINT}/T}" >> "${CALLS}"; }
        umount() { echo "umount" >> "${CALLS}"; }
        btrfs() {
            case "$1 $2" in
                "subvolume list")   [[ "${has_at}" -eq 1 ]] && echo "ID 256 gen 9 top level 5 path @"; return 0 ;;
                "subvolume create") echo "create ${3##*/}" >> "${CALLS}" ;;
            esac
        }
        try() { shift; "$@"; }
        mount_filesystems >/dev/null 2>&1
        grep -v '/dev/fake1' "${CALLS}" | paste -sd'|' -
        echo "układ=[${BTRFS_SUBVOLUMES-unset}]"
    )
}

# Initrd PorteuX montuje partycję bez subvol= i szuka /porteux na samej górze.
# Dane w @ zainstalowałyby się poprawnie i nigdy nie wystartowały.
assert_eq "btrfs: root na samej górze, bez subwolumenów" \
    "mount /dev/fake2 T|mount --make-private T" "$(_btrfs_mounts 0 | head -1)"

# PorteuX 3.0 startuje GRUB-em, który czyta tylko FAT, ext i ISO. Jądro zostawione
# na btrfs albo xfs kończyło rozruch na znaku zachęty "grub>".
_esp_files() {
    (
        MOUNTPOINT="${TEST_TMPDIR}/px"; rm -rf "${MOUNTPOINT}"
        mkdir -p "${MOUNTPOINT}"/{EFI/BOOT,boot/efi,boot/porteux,"boot/$1"}
        touch "${MOUNTPOINT}/EFI/BOOT/bootx64.efi" "${MOUNTPOINT}/boot/porteux/"{vmlinuz,initrd.zst} \
            "${MOUNTPOINT}/boot/$1/porteux.cfg"
        try() { shift; "$@"; }
        _configure_efi_boot_entry() { :; }
        _apply_boot_config() { :; }
        _bootloader_install_efi >/dev/null 2>&1
        cd "${MOUNTPOINT}/boot/efi" && find . -type f | LC_ALL=C sort | paste -sd' ' -
    )
}
assert_eq "PorteuX 3.x: jądro, initrd i konfiguracja GRUB-a na partycji EFI" \
    "./EFI/BOOT/bootx64.efi ./boot/grub/porteux.cfg ./boot/porteux/initrd.zst ./boot/porteux/vmlinuz" \
    "$(_esp_files grub)"
assert_eq "PorteuX 2.x: syslinux jak dotąd" \
    "./EFI/BOOT/bootx64.efi ./boot/syslinux/porteux.cfg" "$(_esp_files syslinux)"

# Pusty dysk: nie ma czego odtworzyć i to nie jest błąd. Funkcja kończyła się
# gołym testem, więc zwracała 1 i set -e zatrzymywał każdą świeżą instalację.
_derive_rc() {
    (
        TARGET_DISK=/dev/nieistnieje ROOT_PARTITION="" ESP_PARTITION="" FILESYSTEM=btrfs
        lsblk() { :; }
        rc=0; _derive_esp_partition >/dev/null 2>&1 || rc=$?
        echo "${rc}"
    )
}
assert_eq "świeża instalacja na pustym dysku nie kończy się przed startem" "0" "$(_derive_rc)"

# ---------------------------------------------------------------------------
echo "=== Dysk: czekanie na węzły zaraz po sfdisk ==="

# _plan_run — prawdziwe disk_plan_auto i disk_execute_plan; try, czekanie
# i odczyt tablicy są zaślepione, więc nic nie dotyka urządzeń.
_plan_run() {
    (
        TARGET_DISK=/dev/nieistnieje FILESYSTEM=ext4 SWAP_TYPE=zram PARTITION_SCHEME=auto
        ESP_PARTITION="" BOOT_PARTITION="" ROOT_PARTITION="" SWAP_PARTITION="" LUKS_PARTITION=""
        : "$1"
        DISK_ACTIONS=() DISK_STDIN=()
        STEPS="${TEST_TMPDIR}/steps"; : > "${STEPS}"
        try() { case "$*" in *sfdisk*) echo sfdisk ;; *mkfs.vfat*) echo mkfs-esp ;; *) echo inne ;; esac >> "${STEPS}"; }
        cleanup_target_disk() { :; }
        _reread_partition_table() { :; }
        wait_for_block_device() { echo "czekaj:$1" >> "${STEPS}"; }
        sleep() { :; }
        disk_plan_auto >/dev/null 2>&1
        DRY_RUN=0
        disk_execute_plan >/dev/null 2>&1
        echo "$(paste -sd' ' "${STEPS}") root:${ROOT_PARTITION}"
    )
}
_steps=$(_plan_run no)
assert_eq "między sfdisk a mkfs czeka na ESP i root" \
    "sfdisk czekaj:/dev/nieistnieje1 czekaj:/dev/nieistnieje2 mkfs-esp" \
    "$(cut -d' ' -f1-4 <<< "${_steps}")"

# Dual-boot ze zmniejszaniem partycji pisze tablicę DWA razy: najpierw
# zmniejsza cudzą partycję, potem dopisuje nową. Czekanie po pierwszym zapisie
# szukało partycji, której jeszcze nie ma, i przerywało instalację w połowie.
_shrink_run() {
    (
        TARGET_DISK=/dev/nieistnieje PARTITION_SCHEME=dual-boot DUALBOOT_CREATE_ROOT=0 _DUALBOOT_RESOLVE_ROOT=0
        ESP_PARTITION=/dev/nieistnieje1 BOOT_PARTITION="" SWAP_PARTITION="" ROOT_PARTITION=/dev/nieistnieje4
        DISK_ACTIONS=() DISK_STDIN=()
        STEPS="${TEST_TMPDIR}/steps"; : > "${STEPS}"
        try() { case "$*" in *sfdisk*) echo sfdisk ;; *) echo inne ;; esac >> "${STEPS}"; }
        cleanup_target_disk() { :; }
        _reread_partition_table() { :; }
        wait_for_block_device() { echo "czekaj:$1" >> "${STEPS}"; }
        sleep() { :; }
        sfdisk() { :; }
        disk_plan_add_stdin "Resize partition" ",100M" sfdisk -N 3 /dev/nieistnieje
        disk_plan_add "Re-read partition table" true
        disk_plan_add_stdin "Create root" "type=L" sfdisk --append /dev/nieistnieje
        disk_plan_add "Format root" true
        DRY_RUN=0
        disk_execute_plan >/dev/null 2>&1
        paste -sd' ' "${STEPS}" | cut -d' ' -f1-6
    )
}
assert_eq "dual-boot ze zmniejszaniem: czekanie dopiero po ostatnim sfdisk" \
    "sfdisk inne sfdisk czekaj:/dev/nieistnieje1 czekaj:/dev/nieistnieje4 inne" "$(_shrink_run)"

# Partycja wymiany podana wcześniej w trybie manual nie należy do planu auto:
# czekanie na nią przerywało instalację już po zapisaniu nowej tablicy.
_stale_plan() {
    (
        TARGET_DISK=/dev/nieistnieje FILESYSTEM=ext4 SWAP_TYPE=zram PARTITION_SCHEME=auto
        LUKS_ENABLED=no ENCRYPTION=none
        SWAP_PARTITION=/dev/stary5 LUKS_PARTITION=/dev/stary6
        disk_plan_auto >/dev/null 2>&1
        echo "swap=[${SWAP_PARTITION}] luks=[${LUKS_PARTITION}]"
    )
}
assert_eq "plan auto nie dziedziczy starych partycji" "swap=[] luks=[/dev/stary6]" "$(_stale_plan)"

_missing_node() {
    (
        wait_for_block_device() { return 1; }
        die() { echo "PRZERWANE"; exit 1; }
        ESP_PARTITION=/dev/nieistnieje1 ROOT_PARTITION="" SWAP_PARTITION="" PARTITION_SCHEME=auto
        _wait_for_planned_partitions 2>/dev/null
    ) || true
}
assert_eq "brak węzła przerywa zamiast formatować" "PRZERWANE" "$(_missing_node)"

# ---------------------------------------------------------------------------
echo "=== Gum: zaznaczenia z przecinkiem w opisie ==="

# Prawdziwy gum z data/gum.tar.gz na pseudoterminalu — zaślepka nie wie, jak
# gum dzieli --selected.
if [[ "$(uname -sm)" == "Linux x86_64" ]] && command -v script &>/dev/null; then
    tar xzf "${DATA_DIR}/gum.tar.gz" -C "${TEST_TMPDIR}"
    mkdir -p "${TEST_TMPDIR}/gumbin"
    cp "$(find "${TEST_TMPDIR}" -type f -name gum | head -1)" "${TEST_TMPDIR}/gumbin/gum"

    cat > "${TEST_TMPDIR}/pick.sh" <<'PICK'
#!/usr/bin/env bash
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/dialog.sh"
export DIALOG_CMD=gum
"$@" > "${PICK_OUT}"
PICK
    # _pick <plik> <funkcja dialogu> <argumenty...> — sam Enter, co sekundę, aż
    # jest wynik: start gumu trwa różnie, a wcześniejsze klawisze giną.
    _pick() {
        export PICK_OUT="${TEST_TMPDIR}/$1"; shift
        ( for _ in {1..15}; do sleep 1; [[ -s "${PICK_OUT}" ]] && break; printf '\r'; done ) | \
            PATH="${TEST_TMPDIR}/gumbin:${PATH}" TERM=xterm-256color COLORFGBG="15;0" \
            timeout 20 script -qec "bash '${TEST_TMPDIR}/pick.sh' $(printf '%q ' "$@")" \
            /dev/null > /dev/null 2>&1 || true
    }
    _pick check dialog_checklist "Test" \
        "plain"  "Bez przecinka"      "on" \
        "off"    "Wyłączone (a, b)"   "off" \
        "hypr"   "Hyprland (a, b, c)" "on" &
    _pick radio dialog_radiolist "Test" \
        "a" "Pierwsza"                        "off" \
        "b" "Druga (domyślna, z przecinkiem)" "on" &
    wait
    assert_eq "checklist: Enter zachowuje wszystkie zaznaczenia" "plain hypr" \
        "$(cat "${TEST_TMPDIR}/check" 2>/dev/null)"
    assert_eq "radiolist: Enter zostawia domyślną" "b" \
        "$(cat "${TEST_TMPDIR}/radio" 2>/dev/null)"
else
    echo "  SKIP: gum wymaga Linux x86_64 i polecenia script"
fi

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
