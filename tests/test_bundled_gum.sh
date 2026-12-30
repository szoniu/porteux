#!/usr/bin/env bash
# tests/test_bundled_gum.sh — where the bundled gum is unpacked and run from (void#47)
#
# It used to be a directory of a fixed name in /tmp, used as it was when it already
# existed: whatever another user had put there was started by root.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _PORTEUX_INSTALLER=1 T
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=0
unset GUM_BACKEND

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

if [[ "$(uname -sm)" != "Linux x86_64" ]]; then
    echo "  SKIP: the bundled gum needs Linux x86_64"
    exit 0
fi

# Started with SIGINT ignored, as by a CI runner, the installer could not trap it
RESET_INT=()
for _try in "env --default-signal=INT" "perl -e \$SIG{INT}='DEFAULT';exec@ARGV"; do
    read -ra _words <<< "${_try}"
    if [[ -z "$( (trap '' INT; "${_words[@]}" bash -c 'kill -INT $$; echo ignored') 2>&1 )" ]]; then
        RESET_INT=("${_words[@]}"); break
    fi
done

# The whole installer with its own traps: only its last line, the call of main, is
# replaced by the commands of the case.
if [[ "$(tail -1 "${SCRIPT_DIR}/install.sh")" != 'main "$@"' ]]; then
    echo "  FAIL: the last line of install.sh is not the call of main"; exit 1
fi
SYSTEM_GUM=$(command -v gum || true)
export SYSTEM_GUM
# _installer <case> <commands> — run them, print the exit code. The case has a
# directory for temporary files of its own: ${T}/<case>/tmp
_installer() {
    local dir="${T}/$1" rc=0
    mkdir -p "${dir}/tmp"
    {
        sed '$d' "${SCRIPT_DIR}/install.sh" | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|"
        # The live medium has no gum, the machine that runs the test may have one
        cat <<'NOGUM'
command() {
    if [[ "$*" != "-v gum" ]]; then builtin command "$@"; return; fi
    local found; found=$(builtin command -v gum) || return 1
    [[ "${found}" != "${SYSTEM_GUM}" ]] && echo "${found}"
}
NOGUM
        echo "$2"
    } > "${dir}/installer.sh"
    CASE="${dir}" TMPDIR="${dir}/tmp" "${RESET_INT[@]}" bash "${dir}/installer.sh" > "${dir}/out" 2>&1 < /dev/null || rc=$?
    echo "${rc}"
}
# _left <case> — directories of gum still there after the run
_left() { find "${T}/$1/tmp" -mindepth 1 -maxdepth 1 -name '*gum*' | wc -l | tr -d " "; }
_said() { cat "${T}/$1/$2" 2>/dev/null || true; }

# init_dialog runs twice when --resume ends in the wizard
# shellcheck disable=SC2016  # expanded by the installer under test
USE='init_dialog; init_dialog; gum --version > "${CASE}/version"; echo "${GUM_CMD}" > "${CASE}/cmd"
command ls -ld "${GUM_CMD%/*}" | cut -c1-10 > "${CASE}/mode"; find "${TMPDIR}" -maxdepth 1 -name "*gum*" | wc -l | tr -d " " > "${CASE}/dirs"'

echo "=== A new private directory for every run ==="
assert_eq "the installer runs gum and ends well" "0" "$(_installer first "${USE}")"
assert_eq "it is the gum from the archive" "yes" "$([[ "$(_said first version)" == "gum version v"* ]] && echo yes || echo no)"
first="$(_said first cmd)"
assert_eq "unpacked where temporary files belong" "${T}/first/tmp" "$(dirname "$(dirname "${first:-/none/none}")")"
assert_eq "only its owner gets in" "drwx------" "$(_said first mode)"
assert_eq "asked for twice, unpacked once" "1" "$(_said first dirs)"
assert_eq "gone at the end" "no" "$([[ -e "${first%/*}" ]] && echo yes || echo no)"

echo "=== A program waiting at the place of the last run is not started ==="
mkdir -p "${first%/*}"
printf '#!/bin/sh\necho planted >> "%s/planted"\n' "${T}" > "${first}"; chmod +x "${first}"
assert_eq "the installer runs gum and ends well" "0" "$(_installer first "${USE}")"
assert_eq "…not the one that was waiting" "not started" "$([[ -e "${T}/planted" ]] && echo started || echo "not started")"
assert_eq "…but one from a different directory" "yes" "$([[ -n "$(_said first cmd)" && "$(_said first cmd)" != "${first}" ]] && echo yes || echo no)"

echo "=== The directory never gets into PATH ==="
# Anybody can read its name in /tmp. In the chroot, and here once it is deleted, that
# name is free: a directory made there would have come first for every command.
# shellcheck disable=SC2016
assert_eq "the installer ends well" "0" "$(_installer path 'before="${PATH}"; init_dialog; [[ "${PATH}" == "${before}" ]] && echo same > "${CASE}/path"
dir="${GUM_CMD%/*}"; remove_bundled_gum; mkdir "${dir}"
printf "#!/bin/sh\necho started >> \"%s\"\n" "${CASE}/planted" > "${dir}/mountpoint"; chmod +x "${dir}/mountpoint"; cp "${dir}/mountpoint" "${dir}/gum"
mountpoint -q / || true; command -v gum > "${CASE}/gum" || true; gum --version || true')"
assert_eq "PATH is as it was" "same" "$(_said path path)"
assert_eq "…a directory made under the freed name is not used" "" "$(_said path planted)"
assert_eq "…and there is no gum any more" "" "$(_said path gum)"

echo "=== Nothing is left, however the installer ends ==="
# shellcheck disable=SC2016
{
    assert_eq "an error: its exit code" "1" "$(_installer error "${USE}; false")"
    assert_eq "…and no directory" "1 0" "$(_said error dirs) $(_left error)"
    assert_eq "Ctrl-C: its exit code" "130" "$(_installer int "${USE}; kill -INT \$\$; sleep 5")"
    assert_eq "…and no directory" "1 0" "$(_said int dirs) $(_left int)"
    # rm fails: the rest of the cleanup is still done, and the exit code stays
    assert_eq "the directory cannot be deleted: its exit code" "3" \
        "$(_installer stuck 'release_all_untouched() { echo done > "${CASE}/rest"; }; init_dialog; rm() { return 1; }; exit 3')"
    assert_eq "…and the rest is cleaned up" "done" "$(_said stuck rest)"
    assert_eq "TERM: its exit code" "143" "$(_installer term "${USE}; kill -TERM \$\$; sleep 5")"
    assert_eq "…and no directory" "1 0" "$(_said term dirs) $(_left term)"
}

echo "=== Without gum ==="
mkdir "${T}/data"; head -c 100000 "${SCRIPT_DIR}/data/gum.tar.gz" > "${T}/data/gum.tar.gz"
# shellcheck disable=SC2016
_installer damaged 'DATA_DIR="${T}/data"; rc=0; _try_gum_backend || rc=$?; echo "${rc} ${GUM_CMD:-none}" > "${CASE}/tried"
find "${TMPDIR}" -maxdepth 1 -name "*gum*" | wc -l | tr -d " " > "${CASE}/dirs"' > /dev/null
assert_eq "a damaged archive: another backend" "1 none" "$(_said damaged tried)"
assert_eq "…and its directory is gone at once" "0" "$(_said damaged dirs)"
# shellcheck disable=SC2016
GUM_BACKEND=0 _installer off 'rc=0; _try_gum_backend || rc=$?; echo "${rc}" > "${CASE}/tried"
find "${TMPDIR}" -maxdepth 1 -name "*gum*" | wc -l | tr -d " " > "${CASE}/dirs"' > /dev/null
assert_eq "GUM_BACKEND=0: nothing is unpacked" "1 0" "$(_said off tried) $(_said off dirs)"

echo "=== Only what this process has unpacked is removed ==="
# The phase in the chroot is a second installer with the environment of the first
mkdir "${T}/precious"
assert_eq "the installer ends well" "0" "$(_GUM_DIR="${T}/precious" _installer inherited ':')"
assert_eq "a directory named in the environment stays" "yes" "$([[ -d "${T}/precious" ]] && echo yes || echo no)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
