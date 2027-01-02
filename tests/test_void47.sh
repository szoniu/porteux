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
# Taken out, its neighbours make a new one: 302 [302 200] 233
assert_eq "…nor does one come together from what is left" "0" "$(_box $'sda1 "\302\302\200\233OK"' | LC_ALL=C grep -c $'\302[\200-\237]' || true)"
assert_eq "…and is seen" "1" "$(_box 'sda1 "\x1b[2JOK"' | grep -c 'x1b\[2JOK' || true)"
assert_eq "lines are lines" "one||two" "$(_box 'one\n\ntwo' | sed -n '/^one/,/^two/p' | paste -sd'|' -)"
assert_eq "Polish letters are letters" "1" "$(_box 'Zażółć gęślą' | grep -c 'Zażółć gęślą' || true)"

# The scan says every disk in the log as well, with the model the device gives itself
_said() { python3 - "$@" <<'PTY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0: os.execvp("bash", ["bash", "-c", 'for m in constants logging; do source "${LIB_DIR}/${m}.sh"; done; einfo "$1"; einfo "one\\ntwo"', "_", sys.argv[1]])
out = b""
try:
    while True:
        b = os.read(fd, 4096)
        if not b: break
        out += b
except OSError: pass
print(out.count(b"\x1b[2J"), out.count(b"x1b[2JOK"), out.count(b"one\r\ntwo"))
PTY
}
assert_eq "nor in a message: text, and lines are lines" "0 1 1" "$(_said 'Disk: sda X\x1b[2JOK')"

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

# The wizard on a terminal of its own that goes away: exec 0<&- is not enough, /dev/tty stays
# shellcheck disable=SC2016
assert_eq "…the wizard ends as well, instead of going round between two screens" "yes" "$(
    timeout 20 python3 - "${LIB_DIR}" <<'PY' && echo yes || echo no
import os, pty, sys, time
code = r"""
for m in constants logging utils dialog; do source "$1/$m.sh"; done
trap "" HUP; n=0
a() { n=$((n+1)); if [ $n -gt 200 ]; then exit 9; fi; sleep 0.02; return 0; }
b() { return 1; }
register_wizard_screens a b; run_wizard; exit 0
"""
pid, fd = pty.fork()
if pid == 0:
    os.environ.update(_PORTEUX_INSTALLER="1", LIB_DIR=sys.argv[1], LOG_FILE="/dev/null", NON_INTERACTIVE="0")
    os.execvp("bash", ["bash", "-c", code, "_", sys.argv[1]])
time.sleep(0.6); os.close(fd)
sys.exit(0 if os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) == 1 else 1)
PY
)"

echo "=== A network that drops ping ==="
_net() { ( ping() { return "$PING"; }; PING="$1" PORT="$2"; curl() { echo CURL >> "${T}/asked"; return "${ANSWERS:-60}"; }; wget() { curl; }; fetch() { curl; }
    timeout() { echo "$*" >> "${T}/asked"; return "${PORT}"; }; : > "${T}/asked"; if has_network; then echo 0; else echo 1; fi ); }
assert_eq "ping works" 0 "$(_net 0 1)"
assert_eq "ping dropped, the server answers" 0 "$(_net 1 0)"
assert_eq "…asked with a time limit, and not over HTTPS: the clock is set later, and with a wrong one no certificate is good" "yes" \
    "$([[ "$(cat "${T}/asked")" == [0-9]*" bash "*/dev/tcp/github.com/443* && "$(cat "${T}/asked")" != *CURL* ]] && echo yes || echo no)"
assert_eq "nothing works" 1 "$(_net 1 1)"
# Through a proxy only what downloads gets out, and it knows more places where one can be set
assert_eq "the port does not answer, what downloads gets through" 0 "$(ANSWERS=0 _net 1 1)"

echo "=== An EFI partition that cannot be written ==="
# _esp_sync <what sync says about the ESP, nothing = fine> [phase] — said, noted for the end, checkpoints
_esp_sync() {
    (
        w=$(mktemp -d "${T}/esp.XXXXXX"); MOUNTPOINT="${w}/mnt" CHECKPOINT_DIR="${w}/cp" SKIPPED_LOG="${w}/skipped"; mkdir -p "${w}/mnt/boot/efi"; said="$1"
        fsfreeze() { :; }; findmnt() { :; }; mountpoint() { return 1; }
        sync() { if [[ "${*: -1}" == "${MOUNTPOINT}/boot/efi" && -n "${said}" ]]; then echo "${said}" >&2; return 1; fi; }
        stop=""; out=$(checkpoint_set "${2:-bootloader}" 2>&1) || stop="STOP "
        echo "${stop}$(grep -c 'could not be written' <<< "${out}" || true) $(grep -c . "${SKIPPED_LOG}" 2>/dev/null || true) $(command ls "${CHECKPOINT_DIR}")"
    )
}
# Going on ended with a system that does not start and with `finalize`, after which --resume
# does nothing. So nothing is noted for the end either: the phase is repeated.
assert_eq "an error of the device: the run stops there, and --resume repeats the phase" "STOP 1  " "$(_esp_sync "sync: error syncing '/boot/efi': Input/output error")"
assert_eq "…as musl says it" "STOP 1  " "$(_esp_sync "sync: syncfs: I/O error")"
assert_eq "…whichever phase it was: a kernel lies there too, with systemd-boot" "STOP 1  " "$(_esp_sync "sync: error syncing '/boot/efi': Input/output error" users)"
assert_eq "a sync that knows no -f is no error" "0  bootloader" "$(_esp_sync "sync: unrecognized option: f")"
assert_eq "nothing wrong: nothing said" "0  bootloader" "$(_esp_sync "")"

echo "=== The root was mounted before the installer started ==="
# Twenty services of a live medium with systemd get copies of its mounts and keep the disk busy.
# Cut off with the ESP mounted, they would keep that copy for ever: measured with two namespaces
_mounted() {
    ( mkdir -p "${T}/mnt"; gone=""; mountpoint() { [[ "${*: -1}" == "${MOUNTPOINT}"* && "${*: -1}" != "${gone}" ]]; }; same_device() { return 0; }; only_for_root() { return 0; }
      how="$1"; findmnt() { if [[ "$*" == *PROPAGATION* ]]; then echo "${how}"; else echo /dev/x2; fi; }
      mount() { echo "$*" >> "${T}/mounts"; }; blkid() { echo ext4; }; btrfs() { :; }; umount() { echo "umount $*" >> "${T}/mounts"; gone="$1"; }; swapon() { :; }; lsblk() { :; }
      : > "${T}/mounts"; ROOT_PARTITION=/dev/x2 ESP_PARTITION=/dev/x1 FILESYSTEM=ext4 BTRFS_SUBVOLUMES="" SWAP_TYPE=none ENCRYPTION=none LUKS_ENABLED=no PARTITION_SCHEME=auto
      mount_filesystems >/dev/null 2>&1 || true; sed "s|${T}||; s|.*/dev/x1 .*|ESP again|" "${T}/mounts" | paste -sd'|' - )
}
assert_eq "it is kept out of other namespaces, and so is the ESP" "umount /mnt/boot/efi|--make-rprivate /mnt|ESP again" "$(_mounted shared)"
assert_eq "nobody else has it: the ESP stays as it is" "--make-rprivate /mnt" "$(_mounted private)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
