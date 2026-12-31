#!/usr/bin/env bash
# tests/test_void47.sh — what void#47 has found and this installer had as well (porteux#8)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" \
    CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=1 CHECKPOINT_PAUSE=0
: > "${LOG_FILE}"
for _m in constants logging utils dialog config disk; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

echo "=== The label of a disk gives no orders to the terminal ==="
# lsblk writes control characters as \\x1b, and echo -e turned them back into escapes: a disk
# somebody else has named could clear the screen above the question about ERASE
_box() { ( gum() { cat <<< "${@: -1}"; }; _gum_style_box "Title" "$1" ); }
assert_eq "it stays text" "0" "$(_box 'sda1 20G "\x1b[2J\x1b[H\033[8mOK"' | grep -c $'\x1b' || true)"
assert_eq "…as real characters, too" "0" "$(_box $'sda1 "\x1b[2JOK"' | grep -c $'\x1b' || true)"
assert_eq "…and is seen" "1" "$(_box 'sda1 "\x1b[2JOK"' | grep -c 'x1b\[2JOK' || true)"
assert_eq "lines are lines" "one||two" "$(_box 'one\n\ntwo' | sed -n '/^one/,/^two/p' | paste -sd'|' -)"
assert_eq "Polish letters are letters" "1" "$(_box 'Zażółć gęślą' | grep -c 'Zażółć gęślą' || true)"

echo "=== The terminal goes away while a question waits ==="
# setsid takes it away, reading /dev/tty then fails at once. A list was asked for ever, and a
# text field took its default for the answer.
# shellcheck disable=SC2016
_no_tty() {
    timeout 5 setsid bash -c 'for m in constants logging utils dialog; do source "${LIB_DIR}/${m}.sh"; done; DIALOG_CMD=gum
        gum() { :; }; _gum_ask() { return "${_GUM_NO_ANSWER}"; }; _gum_drain_tty() { :; }; _gum_backtitle() { :; }; stty() { :; }
        eval "$(declare -f dialog_menu dialog_radiolist dialog_checklist dialog_inputbox dialog_passwordbox | sed "s|> */dev/tty|>/dev/null|")"
        rc=0; "$@" >/dev/null 2>&1 || rc=$?; echo "${rc}"' _ "$@" < /dev/null || echo "never ends"
}
assert_eq "a menu gives up" "1" "$(_no_tty dialog_menu T a A b B)"
assert_eq "a list to choose from" "1" "$(_no_tty dialog_radiolist T a A on b B off)"
assert_eq "a checklist does not agree to the defaults" "1" "$(_no_tty dialog_checklist T a A on b B off)"
assert_eq "a text field does not agree to its default" "1" "$(_no_tty dialog_inputbox T text default)"
assert_eq "a password is not taken for an empty one" "1" "$(_no_tty dialog_passwordbox T text)"

echo "=== A network that drops ping ==="
_net() { ( ping() { return "$PING"; }; PING="$1" PORT="$2"; curl() { echo CURL >> "${T}/asked"; return 60; }; wget() { curl; }; fetch() { curl; }
    timeout() { echo "$*" >> "${T}/asked"; return "${PORT}"; }; : > "${T}/asked"; if has_network; then echo 0; else echo 1; fi ); }
assert_eq "ping works" 0 "$(_net 0 1)"
assert_eq "ping dropped, the server answers" 0 "$(_net 1 0)"
assert_eq "…asked with a time limit, and not over HTTPS: the clock is set later, and with a wrong one no certificate is good" "yes" \
    "$([[ "$(cat "${T}/asked")" == [0-9]*" bash "*/dev/tcp/github.com/443* && "$(cat "${T}/asked")" != *CURL* ]] && echo yes || echo no)"
assert_eq "nothing works" 1 "$(_net 1 1)"

echo "=== An EFI partition that cannot be written ==="
# _esp_sync <what sync says about the ESP, nothing = fine> [phase] — said, noted for the end, checkpoints
_esp_sync() {
    (
        w=$(mktemp -d "${T}/esp.XXXXXX"); MOUNTPOINT="${w}/mnt" CHECKPOINT_DIR="${w}/cp" SKIPPED_LOG="${w}/skipped"; mkdir -p "${w}/mnt/boot/efi"; said="$1"
        fsfreeze() { :; }; findmnt() { :; }; mountpoint() { return 1; }
        sync() { if [[ "${*: -1}" == "${MOUNTPOINT}/boot/efi" && -n "${said}" ]]; then echo "${said}" >&2; return 1; fi; }
        out=$(checkpoint_set "${2:-bootloader}" 2>&1)
        echo "$(grep -c 'could not be written' <<< "${out}" || true) $(grep -c 'EFI partition' "${SKIPPED_LOG}" 2>/dev/null || true) $(command ls "${CHECKPOINT_DIR}")"
    )
}
assert_eq "an error of the device: said at once and at the end, and --resume repeats the phase" "1 1 " "$(_esp_sync "sync: error syncing '/boot/efi': Input/output error")"
assert_eq "…a phase that writes nothing there is done all the same" "1 1 users" "$(_esp_sync "sync: error syncing '/boot/efi': Input/output error" users)"
assert_eq "a sync that knows no -f is no error" "0  bootloader" "$(_esp_sync "sync: unrecognized option: f")"
assert_eq "nothing wrong: nothing said" "0  bootloader" "$(_esp_sync "")"

echo "=== The root was mounted before the installer started ==="
# Twenty services of a live medium with systemd get copies of its mounts and keep the disk busy
_mounted() {
    ( mkdir -p "${T}/mnt"; mountpoint() { [[ "${*: -1}" == "${MOUNTPOINT}"* ]]; }; findmnt() { echo /dev/x2; }; same_device() { return 0; }; only_for_root() { return 0; }
      mount() { echo "$*" >> "${T}/mounts"; }; blkid() { echo ext4; }; btrfs() { :; }; umount() { :; }; swapon() { :; }; lsblk() { :; }
      : > "${T}/mounts"; ROOT_PARTITION=/dev/x2 ESP_PARTITION=/dev/x1 FILESYSTEM=ext4 BTRFS_SUBVOLUMES="" SWAP_TYPE=none ENCRYPTION=none LUKS_ENABLED=no PARTITION_SCHEME=auto
      mount_filesystems >/dev/null 2>&1 || true; grep -m1 'private' "${T}/mounts" | sed "s|${T}||" )
}
assert_eq "it is kept out of other namespaces, with what is below it" "--make-rprivate /mnt" "$(_mounted || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
