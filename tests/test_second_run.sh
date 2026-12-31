#!/usr/bin/env bash
# tests/test_second_run.sh — An installer started next to a running one leaves it alone
# (gentoo#28). It used to delete the log of the first one, even with --dry-run.
#
# Nothing is mounted: mountpoint and umount are stubs, the target is a directory in /tmp.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
PIDS=()
trap 'kill -9 "${PIDS[@]}" 2>/dev/null || true; rm -rf "${T}"' EXIT

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

mkdir -p "${T}/bin" "${T}/tmp" "${T}/cp" "${T}/target"
# The first installer has its chroot mounted, and nothing here may unmount it
printf '#!/bin/sh\nexit 0\n' > "${T}/bin/mountpoint"
printf '#!/bin/sh\necho "$*" >> "%s/umount.log"\n' "${T}" > "${T}/bin/umount"
# --resume must not look at the disks of the machine the test runs on
printf '#!/bin/sh\nexit 0\n' > "${T}/bin/lsblk"
chmod +x "${T}/bin/"*

# _run <script> <options> — with files of its own, without a terminal
_run() {
    env -i PATH="${T}/bin:${PATH}" HOME="${T}" TERM=dumb TMPDIR="${T}/tmp" GUM_BACKEND=0 \
        LOG_FILE="${LOG:-${T}/run.log}" SKIPPED_LOG="${T}/run.skipped" CONFIG_FILE="${T}/run.conf" \
        MOUNTPOINT="${T}/target" CHECKPOINT_DIR="${T}/cp" LOCK_FILE="${LOCK:-${T}/lock}" ${INHERITED:-} \
        timeout 60 setsid -w bash "$@" 2>&1 < /dev/null
}
# _copy <commands> — the real install.sh, only its last line is replaced
_copy() {
    mkdir -p "${T}/copy"
    { sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"; echo "$1"; } > "${T}/copy/install.sh"
}
# _first — what the first installer has: its log, a checkpoint, its config
_first() {
    rm -rf "${T}/cp"; mkdir "${T}/cp"; echo "log of the first one" > "${T}/run.log"; : > "${T}/cp/disks"
    echo "FILESYSTEM='ext4'" > "${T}/run.conf"; rm -f "${T}/umount.log"
}
# _untouched — is all of it still there
_untouched() {
    echo "$(paste -sd'|' "${T}/run.log" || true) $(cat "${T}/run.conf" || true) $(find "${T}/cp" -type f -printf '%f') $(cat "${T}/umount.log" 2>/dev/null || true)"
}
ALL="log of the first one FILESYSTEM='ext4' disks "
_says() { grep -oE "$1" <<< "${out}" | head -1 || true; }
assert_eq "the last line of install.sh is the call this test replaces" 'main "$@"' "$(tail -1 "${SCRIPT_DIR}/install.sh")"

echo "=== Next to a running installer ==="
( exec -a "bash /root/porteux/install.sh" sleep 300 ) & FIRST=$!; PIDS+=("${FIRST}")
echo "${FIRST}" > "${T}/lock"
_first; rc=0; out=$(_run "${SCRIPT_DIR}/install.sh" --help) || rc=$?
assert_eq "--help answers" "0 Usage:" "${rc} $(_says 'Usage:')"
assert_eq "…and does not touch its mounts" "" "$(_says 'Tearing down chroot|Unmounting')"
assert_eq "…nor its files" "${ALL}" "$(_untouched)"
_first; rc=0; out=$(_run "${SCRIPT_DIR}/install.sh" --no-such-option) || rc=$?
assert_eq "a mistyped option: neither, and its log does not get the mistake" "1  ${ALL}" "${rc} $(_says 'Tearing down chroot|Unmounting') $(_untouched)"
_first; out=$(_run "${SCRIPT_DIR}/install.sh" --resume --config "${T}/run.conf") || true
assert_eq "options that do not go together: the same" "cannot be combined ${ALL}" "$(_says 'cannot be combined') $(_untouched)"

for mode in "" --configure --install --resume "--dry-run --configure"; do
    _first; rc=0
    # shellcheck disable=SC2086
    out=$(_run "${SCRIPT_DIR}/install.sh" ${mode}) || rc=$?
    assert_eq "'${mode}' is refused, with the process that is in the way" "1 already running (process ${FIRST})" \
        "${rc} $(_says 'already running \(process [0-9]+\)')"
    assert_eq "…before it mounts, unmounts or writes anything" " ${ALL}" "$(_says 'Tearing down chroot|Unmounting') $(_untouched)"
    assert_eq "…the lock stays with the first one" "${FIRST}" "$(cat "${T}/lock" 2>/dev/null)"
done
assert_eq "nothing is left behind" "" "$(ls "${T}/tmp")"

for mode in --dry-run "--dry-run --install" "--dry-run --resume"; do
    _first
    # shellcheck disable=SC2086
    out=$(_run "${SCRIPT_DIR}/install.sh" ${mode}) || true
    assert_eq "'${mode}' runs" " Mode:" "$(_says 'already running') $(_says 'Mode:')"
    assert_eq "…and leaves the log of the first one alone" "${ALL}" "$(_untouched)"
    assert_eq "…and its lock" "${FIRST}" "$(cat "${T}/lock" 2>/dev/null)"
done

echo "=== A dry run has files of its own ==="
_copy 'init_logging() { printf "own %s\n" "${LOG_FILE}" "${SKIPPED_LOG:-}" "${CHECKPOINT_DIR}" "${MOUNTPOINT}" "${CONFIG_FILE}"; exit 0; }; main'
out=$(_run "${T}/copy/install.sh" --dry-run) || true
shared=$(printf 'own %s\n' "" "${T}/run.log" "${T}/run.skipped" "${T}/cp" "${T}/target" "${T}/run.conf")
assert_eq "its log" "own ${T}/run-dry-run.log" "$(_says 'own .*')"
assert_eq "log, skipped steps, checkpoints, mount point and config" "5 0" \
    "$(grep -c '^own ' <<< "${out}") $(grep -cxF -- "${shared}" <<< "${out}")"
out=$(LOG=/dev/null _run "${T}/copy/install.sh" --dry-run) || true
assert_eq "no log wanted: no file next to /dev/null either" "own /dev/null" "$(_says 'own .*')"

echo "=== What is left of an installer that is gone ==="
_copy 'init_logging() { echo "WENT-ON $([[ "$(cat "${LOCK_FILE}")" == "$$" ]] && echo locked) ${LOG_FILE}"; exit 0; }; main'
_dead() { ( exit 0 ) & wait $!; echo $!; }
sleep 300 & OTHER=$!; PIDS+=("${OTHER}")
for left in "$(_dead)" "${OTHER}" "" "garbage /x"; do
    printf '%s\n' "${left}" > "${T}/lock"
    out=$(_run "${T}/copy/install.sh" --resume) || true
    assert_eq "'${left}' in the lock stops nobody, the next one takes it and has its log" "WENT-ON locked ${T}/run.log" "$(_says 'WENT-ON.*|already running')"
    assert_eq "…and gives it back at the end" "" "$(cat "${T}/lock" 2>/dev/null)"
done

echo "=== Two started in the same moment ==="
# After a crash both would read the dead number and go on. Here the first one is
# still busy with the lock when the second one comes.
_dead > "${T}/lock"
exec 8>> "${T}/lock"; flock 8
_run "${T}/copy/install.sh" --install > "${T}/second" 8>&- & second=$!
sleep 1.5; echo "${FIRST}" > "${T}/lock"; exec 8>&-
wait "${second}" || true; out=$(< "${T}/second")
assert_eq "the second one waits and then sees the first" "already running (process ${FIRST})" "$(_says 'WENT-ON|already running \(process [0-9]+\)')"

echo "=== A real one, killed ==="
_copy 'init_logging() { : > "${CHECKPOINT_DIR}/ready"; while :; do sleep 0.2; done; }; main'
_first; : > "${T}/lock"
_run "${T}/copy/install.sh" --install > /dev/null & PIDS+=("$!")
for _ in $(seq 1 100); do if [[ -e "${T}/cp/ready" ]]; then break; fi; sleep 0.1; done
real=$(cat "${T}/lock" 2>/dev/null || true); if [[ "${real}" =~ ^[0-9]+$ ]]; then PIDS+=("${real}"); fi
assert_eq "it has started, and the number is its own" "yes ${T}/copy/install.sh" \
    "$([[ -e "${T}/cp/ready" ]] && echo yes || echo no) $(tr '\0' '\n' 2>/dev/null < "/proc/${real:-none}/cmdline" | grep 'install\.sh$' || true)"
out=$(_run "${SCRIPT_DIR}/install.sh" --configure) || true
assert_eq "it holds the lock while it runs" "already running (process ${real:-?})" "$(_says 'already running \(process [0-9]+\)')"
if [[ "${real}" =~ ^[0-9]+$ ]]; then kill -9 "${real}"; while kill -0 "${real}" 2>/dev/null; do sleep 0.1; done; fi
assert_eq "kill -9 leaves it" "${real:-?}" "$(cat "${T}/lock" 2>/dev/null)"
_copy 'init_logging() { echo WENT-ON; exit 0; }; main'
out=$(_run "${T}/copy/install.sh" --resume) || true
assert_eq "…and --resume goes on all the same" "WENT-ON" "$(_says 'WENT-ON|already running')"

echo "=== Nowhere to put the lock ==="
out=$(LOCK="${T}/none/lock" _run "${T}/copy/install.sh" --resume) || true
assert_eq "is said, and is no reason to stop" "Cannot write ${T}/none/lock WENT-ON" "$(_says 'Cannot write [^:]*') $(_says 'WENT-ON')"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
