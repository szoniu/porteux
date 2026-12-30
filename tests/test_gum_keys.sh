#!/usr/bin/env bash
# tests/test_gum_keys.sh — keys pressed before a gum window is there, and the
# terminal it leaves behind (void#54)
#
# A terminal in its normal mode turns Enter into a line feed. An Enter pressed
# before gum took the terminal over waited there as Ctrl+J, which gum reads as
# "down", and the next Enter confirmed the wrong item. gum here is the real one, on
# a pseudo-terminal; a wrapper holds its start until the early key has been typed,
# so the result does not depend on how busy the machine is.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _PORTEUX_INSTALLER=1 SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=0
: > "${LOG_FILE}"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

if [[ "$(uname -sm)" != "Linux x86_64" ]] || ! command -v script &>/dev/null; then
    echo "  SKIP: the bundled gum needs Linux x86_64, the test needs script(1)"
    exit 0
fi

tar xzf "${DATA_DIR}/gum.tar.gz" -C "${T}"
mkdir -p "${T}/bin"
mv "$(find "${T}" -type f -name gum | head -1)" "${T}/gum-real"
cat > "${T}/bin/gum" <<WRAPPER
#!/usr/bin/env bash
if [[ "\$1" == choose || "\$1" == input ]]; then
    if [[ ! -e "\${CASE}/typed" ]]; then
        : > "\${CASE}/starting"
        until [[ -e "\${CASE}/typed" ]]; do sleep 0.05; done
        # From the pipe, through script(1), to the terminal. With GUM_HANGS gum
        # never gets to the key, so only a signal can end this.
        sleep "\${GUM_HANGS:-0.5}"
    fi
    [[ -z "\${GUM_FAILS:-}" ]] || exit "\${GUM_FAILS}"
fi
exec "${T}/gum-real" "\$@"
WRAPPER
chmod +x "${T}/bin/gum"

# The dialog under test, with the state of the terminal before and after it
cat > "${T}/dialog.sh" <<'DIALOG'
#!/usr/bin/env bash
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
export DIALOG_CMD=gum
stty -g < /dev/tty > "${CASE}/before"
rc=0; "$@" > "${CASE}/answer" || rc=$?
stty -g < /dev/tty > "${CASE}/after"
echo "${rc}" > "${CASE}/code"
DIALOG

# The whole installer with its own traps: only its last line, the call of main, is
# replaced by the dialog. init_dialog runs twice when --resume ends in the wizard.
if [[ "$(tail -1 "${SCRIPT_DIR}/install.sh")" != 'main "$@"' ]]; then
    echo "  FAIL: the last line of install.sh is not the call of main"; exit 1
fi
# _under_test <file> <commands>
_under_test() {
    { sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"; echo "$2"; } > "${T}/$1"
}
# shellcheck disable=SC2016  # expanded by the script under test
_under_test install-under-test.sh 'init_dialog; init_dialog; answer=$(dialog_menu "Test" a "First" b "Second"); echo "${answer}" > "${CASE}/answer"'
# A message box is not run in $( ): bash itself waits for the key, in the main shell.
# Through cat, because gum style asks a terminal for its colours and waits.
# shellcheck disable=SC2016
_under_test message.sh 'init_dialog; exec > >(cat); echo x > "${CASE}/starting"; dialog_msgbox "Test" "▸ read me"; echo went-on > "${CASE}/answer"'
# Emptying the buffer reads the terminal too. It waits longer here, so that the key
# comes while it does.
# shellcheck disable=SC2016
_under_test drain.sh 'init_dialog; eval "$(declare -f _gum_drain_tty | sed "s/-t 0.1/-t 8/")"
echo x > "${CASE}/starting"; echo "▸" > /dev/tty; _gum_drain_tty; echo went-on > "${CASE}/answer"'
# gum closes at once every time, so the plain question is asked instead. The mark the
# later key waits for is shown by the last try.
# shellcheck disable=SC2016
_under_test plain.sh 'init_dialog; _GUM_PHANTOM_ESC_MS=5000
gum() {
    [[ "$1" == choose ]] || return 0
    echo x >> "${CASE}/asked"
    if [[ "$(grep -c x "${CASE}/asked")" -ge 3 ]]; then echo "▸" > /dev/tty; fi
    return 1
}
echo x > "${CASE}/starting"; rc=0; dialog_yesno "Test" "Turn it on?" ${DEFAULT:-} || rc=$?; echo "said ${rc}" > "${CASE}/answer"'
cat > "${T}/installer.sh" <<'INSTALLER'
#!/usr/bin/env bash
trap : INT
stty -g < /dev/tty > "${CASE}/before"
rc=0; bash "$1" || rc=$?
stty -g < /dev/tty > "${CASE}/after"
echo "${rc}" > "${CASE}/code"
INSTALLER

# Started with SIGINT ignored, as by a CI runner or with & in a script, everything
# below ignores it too, and Ctrl-C on the terminal does nothing. bash cannot undo
# that. GNU timeout does, by accident; others do not. So: whatever is seen to work.
RESET_INT=()
for _try in "env --default-signal=INT" "perl -e \$SIG{INT}='DEFAULT';exec@ARGV"; do
    read -ra _words <<< "${_try}"
    if [[ -z "$( (trap '' INT; "${_words[@]}" bash -c 'kill -INT $$; echo ignored') 2>&1 )" ]]; then
        RESET_INT=("${_words[@]}"); break
    fi
done

# _case <name> <early key> <later key> <command...> — run the command on a terminal
# of its own. The early key is typed after the installer has thrown away what was
# waiting and before gum has started. Without one, nothing is typed until the window
# is on the screen. The later key follows every 1.5 s until the command is done.
_case() {
    local early="$2" later="$3" n
    export CASE="${T}/case-$1"; shift 3
    mkdir -p "${CASE}"
    {
        for n in {1..300}; do [[ -e "${CASE}/starting" ]] && break; sleep 0.1; done
        printf '%b' "${early}"
        : > "${CASE}/typed"
        if [[ -z "${early}" ]]; then
            for n in {1..300}; do
                if [[ -e "${CASE}/code" ]] || grep -q '▸' "${CASE}/screen" 2>/dev/null; then break; fi
                sleep 0.1
            done
        fi
        for n in {1..150}; do
            sleep 0.3
            [[ -e "${CASE}/code" ]] && break
            (( n % 5 )) || printf '%b' "${later}"
        done
    } | PATH="${T}/bin:${PATH}" TERM=xterm-256color COLORFGBG="15;0" \
        timeout 90 "${RESET_INT[@]}" script -qfec "$(printf '%q ' bash "$@")" "${CASE}/screen" > /dev/null 2>&1 || true
}
_read() { cat "${T}/case-$1/$2" 2>/dev/null || true; }

D="${T}/dialog.sh"
_case radio '\r' '\r' "${D}" dialog_radiolist "Test" a "First" off b "Second" on &
_case yesno '\r' '\r' "${D}" dialog_yesno "Test" "Turn it on?" &
_case menu '\r' '\r' "${D}" dialog_menu "Test" a "First" b "Second" &
_case check '\r' '\r' "${D}" dialog_checklist "Test" a "First" on b "Second" off &
_case input '\r' '\r' "${D}" dialog_inputbox "Test" "Name?" "porteux" &
_case down '' '\e[B\r' "${D}" dialog_menu "Test" a "First" b "Second" &
_case esc '' '\e' "${D}" dialog_menu "Test" a "First" b "Second" &
_case ctrlc '' '\003' "${D}" dialog_menu "Test" a "First" b "Second" &
GUM_FAILS=2 _case error '' '' "${D}" dialog_menu "Test" a "First" b "Second" &
_case message '' '\003' "${T}/installer.sh" "${T}/message.sh" &
_case anykey '' 'x' "${T}/installer.sh" "${T}/message.sh" &
_case drain '' '\003' "${T}/installer.sh" "${T}/drain.sh" &
_case plain '' '\003' "${T}/installer.sh" "${T}/plain.sh" &
_case plainno '' 'n' "${T}/installer.sh" "${T}/plain.sh" &
_case plainenter '' '\r' "${T}/installer.sh" "${T}/plain.sh" &
DEFAULT=defaultno _case plaindefno '' '\r' "${T}/installer.sh" "${T}/plain.sh" &
_case plainesc '' '\e' "${T}/installer.sh" "${T}/plain.sh" &
_case yesnodef '\r' '\r' "${D}" dialog_yesno "Test" "Turn it on?" defaultno &
GUM_HANGS=60 _case killed '\003' '' "${T}/installer.sh" "${T}/install-under-test.sh" &
wait

echo "=== An Enter pressed before the window is an Enter ==="
assert_eq "radiolist: the default item" "0 b" "$(_read radio code) $(_read radio answer)"
assert_eq "yes/no: Yes, the item the window opens on" "0" "$(_read yesno code)"
assert_eq "menu: the first item" "0 a" "$(_read menu code) $(_read menu answer)"
assert_eq "checklist: what was ticked" "0 a" "$(_read check code) $(_read check answer)"
assert_eq "input box: the default text" "0 porteux" "$(_read input code) $(_read input answer)"
assert_eq "keys pressed in the window work as before" "0 b" "$(_read down code) $(_read down answer)"

echo "=== The terminal is left as it was ==="
for c in radio yesno menu check input down esc ctrlc error message anykey drain plain plainno plainenter plaindefno plainesc yesnodef killed; do
    assert_eq "${c}: the same state before and after" "$(_read "${c}" before)" "$(_read "${c}" after)"
    assert_eq "${c}: …which was read at all" "yes" "$([[ "$(_read "${c}" after)" == *:*:* ]] && echo yes || echo no)"
done
assert_eq "Esc is not an answer" "yes" "$([[ "$(_read esc code)" -gt 0 && -z "$(_read esc answer)" ]] && echo yes || echo no)"
assert_eq "Ctrl-C in the window is not an answer" "yes" "$([[ "$(_read ctrlc code)" -gt 0 && -z "$(_read ctrlc answer)" ]] && echo yes || echo no)"
assert_eq "a failure of gum is passed on" "2" "$(_read error code)"
assert_eq "Ctrl-C in a message box ends the installer" "130 " "$(_read message code) $(_read message answer)"
assert_eq "any other key goes on" "0 went-on" "$(_read anykey code) $(_read anykey answer)"
assert_eq "Ctrl-C while the buffer is emptied ends the installer" "130 " "$(_read drain code) $(_read drain answer)"
assert_eq "Ctrl-C in the plain question ends the installer" "130 " "$(_read plain code) $(_read plain answer)"
assert_eq "a question that is not to be answered by accident opens on No" "1" "$(_read yesnodef code)"
assert_eq "…also the plain one, where Enter is the default" "said 1 said 0" "$(_read plaindefno answer) $(_read plainenter answer)"
assert_eq "…and Esc goes back, it is no 'no'" "said 128" "$(_read plainesc answer)"
assert_eq "the plain question takes an answer" "0 said 1" "$(_read plainno code) $(_read plainno answer)"
assert_eq "Ctrl-C before the window ends the installer" "130 " "$(_read killed code) $(_read killed answer)"

# Nothing was saved (no init_dialog): the least a shell needs is still put back
export CASE="${T}/case-bare"; mkdir "${CASE}"
cat > "${T}/bare.sh" <<'BARE'
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
stty -echo -icrnl < /dev/tty; restore_terminal
stty -a < /dev/tty | tr ' ;' '\n\n' | grep -xE -- '-?(echo|icrnl)' | sort | paste -sd' ' > "${CASE}/after"
BARE
timeout 60 script -qec "bash ${T}/bare.sh" /dev/null < /dev/null > /dev/null 2>&1 || true
assert_eq "without a saved state: echo and Enter work" "echo icrnl" "$(_read bare after)"

echo "=== An answer nobody had the time to read the question for ==="
# gum is a stub here and so is the clock: every line of the plan is
# "<milliseconds it took> <answer>"
cat > "${T}/asked.sh" <<'ASKED'
#!/usr/bin/env bash
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
DIALOG_CMD=gum
_gum_drain_tty() { :; }
_gum_time_ms() { cat "${CASE}/clock"; }
gum() {
    if [[ "$1" == --version ]]; then echo $(( $(cat "${CASE}/clock") + START )) > "${CASE}/clock"; fi
    [[ "$1" == choose ]] || return 0
    cat > /dev/null
    local n took answer
    echo x >> "${CASE}/asked"; n=$(grep -c x "${CASE}/asked")
    read -r took answer <<< "$(sed -n "${n}p" "${CASE}/plan")"
    echo $(( $(cat "${CASE}/clock") + took )) > "${CASE}/clock"
    echo "${answer}"
}
printf '%s\n' "$@" > "${CASE}/plan"; echo 1000 > "${CASE}/clock"; : > "${CASE}/asked"
answer=$(dialog_menu "Test" a "First" b "Second")
echo "${answer} $(grep -c x "${CASE}/asked")" > "${CASE}/answer"
ASKED
# _asked <plan line...> — the answer and how many times the window was shown
_asked() {
    export START="${START:-0}" CASE="${T}/case-asked"; rm -rf "${CASE}"; mkdir "${CASE}"
    timeout 60 script -qec "$(printf '%q ' bash "${T}/asked.sh" "$@")" /dev/null < /dev/null > /dev/null 2>&1 || true
    _read asked answer
}
assert_eq "after 80 ms: the window is shown again" "b 2" "$(_asked "80 a — First" "2000 b — Second")"
assert_eq "after 2 s: taken" "a 1" "$(_asked "2000 a — First" "2000 b — Second")"
assert_eq "gum needs 400 ms to start, the answer came 100 ms later: shown again" "b 2" \
    "$(START=400 _asked "500 a — First" "2400 b — Second")"
# A live medium sets its clock from the network, also while a window is open
assert_eq "the clock went back an hour: taken" "a 1" "$(_asked "-3600000 a — First" "2000 b — Second")"
assert_eq "three times in a row: taken, no endless loop" "a 3" "$(_asked "80 b — Second" "80 b — Second" "80 a — First" "80 b — Second")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
