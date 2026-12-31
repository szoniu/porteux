#!/usr/bin/env bash
# tests/test_modules.sh — an extra package that cannot be had does not end the installation
# (porteux#6)
#
# The real functions; only curl, tar and mksquashfs are stubs.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# KEEP=1 _phase: goes on with what an interrupted run has left
# _phase [shell code to run first] — The phase as the installer runs it: "goes on" or the exit
# code, then what is said to have been left out
_phase() {
    if [[ -z "${KEEP:-}" ]]; then rm -rf "${T:?}"/{mnt,skipped}; fi
    rm -rf "${T:?}"/{calls,log,tmp}; mkdir -p "${T}/mnt" "${T}/tmp"; : > "${T}/calls"
    set +e
    ( set -euo pipefail; shopt -s inherit_errexit
      export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" \
          DRY_RUN=0 NON_INTERACTIVE=1 MOUNTPOINT="${T}/mnt" TMPDIR="${T}/tmp" CHECKPOINT_DIR="${T}/points" DESKTOP_VARIANT=kde LOCALE=en_US.UTF-8
      for m in constants logging utils modules; do source "${LIB_DIR}/${m}.sh"; done
      # The list of a directory, or the package itself (-o)
      curl() {
          local out="" list='<a href="iso-codes-4.20.1-noarch-2.txz">x</a> <a href="sound-theme-freedesktop-0.8-noarch-1.txz">x</a>'
          while [[ $# -gt 0 ]]; do if [[ "$1" == -o ]]; then out="$2"; fi; shift; done
          if [[ -n "${out}" ]]; then echo "get ${out##*/}" >> "${T}/calls"; : > "${out}"; else echo "${list}"; fi
      }
      # -tf: can it read a package at all?
      tar() { if [[ "$1" == -tf ]]; then return 0; fi; mkdir -p "${*: -1}/usr/share"; echo data > "${*: -1}/usr/share/file"; }
      mksquashfs() { echo module > "$2"; }
      eval "${1:-}"
      modules_download_optional
    ) >/dev/null 2>"${T}/screen"
    local rc=$?
    set -e
    if [[ ${rc} -eq 0 ]]; then printf 'goes on'; else printf 'stops with %s' "${rc}"; fi
    if [[ -s "${T}/skipped" ]]; then printf ', left out: %s' "$(cut -d, -f1 "${T}/skipped" | paste -sd' ' -)"; fi
    echo
}
BOTH="goes on, left out: iso-codes sound-theme-freedesktop"
_modules() { find "${T}/mnt" -name '*.xzm' -printf '%f\n' | LC_ALL=C sort | paste -sd' ' -; }

echo "=== Everything is there ==="
assert_eq "both packages, nothing left out" "goes on" "$(_phase)"
assert_eq "…as modules that load by themselves" "iso-codes-4.20.1-noarch-2.xzm sound-theme-freedesktop-0.8-noarch-1.xzm" "$(_modules)"

echo "=== A package that cannot be had ==="
assert_eq "it cannot be unpacked" "${BOTH}" "$(_phase 'tar() { [[ "$1" == -tf ]]; }')"
assert_eq "…the second one is tried all the same" "get iso-codes-4.20.1-noarch-2.txz get sound-theme-freedesktop-0.8-noarch-1.txz" "$(paste -sd' ' "${T}/calls")"
assert_eq "…and nothing stays in the temporary directory" "" "$(find "${T}/tmp" -mindepth 1)"
assert_eq "it cannot be downloaded" "${BOTH}" "$(_phase 'eval "real_$(declare -f curl)"; curl() { [[ "$*" != *" -o "* ]] || return 22; real_curl "$@"; }')"
assert_eq "the server does not answer" "${BOTH}" "$(_phase 'curl() { return 6; }')"
assert_eq "…that is said, not only written down" "2" "$(grep -c 'Could not find' "${T}/screen" || true)"
assert_eq "only one of them is missing on the server" "goes on, left out: sound-theme-freedesktop" \
    "$(_phase 'curl() { local a="$*"; if [[ "${a}" == *" -o "* ]]; then : > "$(sed "s/.* -o \([^ ]*\).*/\1/" <<< "${a}")"; else echo "\"iso-codes-4.20.1-noarch-2.txz\""; fi; }')"

# Then the paths would start at /, and the package would be unpacked into /root of the live system
assert_eq "no temporary directory: nothing is unpacked anywhere" "${BOTH}" "$(_phase 'mktemp() { return 1; }; mkdir() { if [[ "${*: -1}" == /root* ]]; then echo "mkdir ${*: -1}" >> "${T}/calls"; else command mkdir "$@"; fi; }; tar() { [[ "$1" == -tf ]] || echo "tar $*" >> "${T}/calls"; }')"
assert_eq "…and no directory is made in /root" "" "$(cat "${T}/calls")"
assert_eq "a module cut off half way (the disk is full) does not stay" "goes on" "$(_phase 'PERSISTENCE_MODE=changes; mksquashfs() { echo half > "$2"; return 1; }')"
assert_eq "…it would be loaded at every start" "" "$(_modules)"

assert_eq "GNOME needs one more" "goes on, left out: iso-codes sound-theme-freedesktop gnome-keyring" "$(_phase 'DESKTOP_VARIANT=gnome; curl() { return 6; }')"
assert_eq "no xz: said, and nothing is downloaded in vain" "${BOTH}|2|0" \
    "$(_phase 'tar() { return 2; }')|$(grep -c 'without xz' "${T}/screen" || true)|$(wc -l < "${T}/calls")"
assert_eq "a name from the server that leads out of the directory is not taken" "${BOTH}|0" \
    "$(_phase 'curl() { if [[ "$*" == *" -o "* ]]; then echo "get" >> "${T}/calls"; else echo "\"iso-codes-4/../../../x.txz\""; fi; }')|$(wc -l < "${T}/calls")"

echo "=== The disk is full ==="
FULL='PERSISTENCE_MODE=changes; mksquashfs() { echo half > "$2"; return 1; }; cp() { command mkdir -p "${*: -1}/usr/share"; echo ha > "${*: -1}/usr/share/file"; return 1; }'
assert_eq "left out" "${BOTH}" "$(_phase "${FULL}")"
assert_eq "…without a trace: half of a file would be there in the running system" "" "$(find "${T}/mnt" -type f)"

echo "=== Interrupted and resumed ==="
# The power goes out while mksquashfs writes the first one
_phase 'mksquashfs() { echo half > "$2"; exit 9; }' >/dev/null
assert_eq "what was cut off is not taken for a module" "goes on|module" "$(KEEP=1 _phase)|$(cat "${T}"/mnt/porteux/modules/iso-codes*.xzm)"
assert_eq "…and nothing else is left of it" "iso-codes-4.20.1-noarch-2.xzm sound-theme-freedesktop-0.8-noarch-1.xzm" "$(command ls -A "${T}/mnt/porteux/modules" | LC_ALL=C sort | paste -sd' ' -)"
_phase 'mksquashfs() { echo half > "$2"; exit 9; }' >/dev/null; KEEP=1 _phase 'curl() { return 6; }' >/dev/null
assert_eq "…also when the package cannot be had any more" "" "$(find "${T}/mnt" -type f)"
_phase 'curl() { return 6; }' >/dev/null; echo "Something else, left out by the user" >> "${T}/skipped"
assert_eq "had this time: no longer on the list, the rest of it stays" "goes on, left out: Something else" "$(KEEP=1 _phase)"
_phase 'curl() { return 6; }' >/dev/null
assert_eq "not this time either: there once" "${BOTH}" "$(KEEP=1 _phase 'curl() { return 6; }')"

echo "=== No mksquashfs on the live medium ==="
NO_SQUASH='unset -f mksquashfs; command() { [[ "$*" != "-v mksquashfs" ]] && builtin command "$@"; }'
assert_eq "the files go to the changes" "goes on" "$(_phase "PERSISTENCE_MODE=changes; ${NO_SQUASH}")"
assert_eq "…where the system finds them" "data" "$(cat "${T}"/mnt/porteux/changes/usr/share/file 2>/dev/null || true)"
assert_eq "without saved changes there is no place for them" "${BOTH}" "$(_phase "PERSISTENCE_MODE=none; ${NO_SQUASH}")"

echo "=== Said before the disk is touched ==="
# _preflight <tool that is missing, or -; xz: tar cannot read what is packed with it> <the answer: 0 yes, 1 no, 128 Esc> [shell code] — what is asked, then how it ends
_preflight() {
    rm -rf "${T}/points" "${T}/asked"; mkdir "${T}/points"
    { sed '$d' "${SCRIPT_DIR}/install.sh"; cat <<STUBS
is_root() { :; }; ensure_dns() { :; }; has_network() { :; }; sync_clock() { :; }; is_efi() { :; }; changes_file_problem() { :; }
command() { if [[ "\$1" == -v ]]; then [[ "\$2" != "$1" ]]; else builtin command "\$@"; fi; }
tar() { [[ "$1" != xz ]]; }
dialog_yesno() { echo "\$2" > "${T}/asked"; return $2; }
ISO_URL=https://e.pl/porteux.iso DESKTOP_VARIANT=kde NON_INTERACTIVE=0; ${3:-}
preflight_checks
STUBS
    } | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|" > "${T}/preflight.sh"
    CHECKPOINT_DIR="${T}/points" LOG_FILE="${T}/log" bash "${T}/preflight.sh" > "${T}/screen" 2>&1 < /dev/null || true
    if [[ -e "${T}/asked" ]]; then grep -oE 'without (xz|mksquashfs)' "${T}/asked" | head -1 | tr '\n' '|'; fi
    grep -oE 'Nothing was changed|Preflight checks passed' "${T}/screen" || true
}
assert_eq "no xz: asked, yes goes on" "without xz|Preflight checks passed" "$(_preflight xz 0)"
assert_eq "…no stops, the disk is as it was" "without xz|Nothing was changed" "$(_preflight xz 1)"
assert_eq "…Esc is not a yes" "without xz|Nothing was changed" "$(_preflight xz 128)"
assert_eq "nobody to ask: said, and it goes on" "Preflight checks passed 1" "$(_preflight xz 1 NON_INTERACTIVE=1) $(grep -c 'without xz' "${T}/screen" || true)"
assert_eq "everything is there: nothing to ask" "Preflight checks passed" "$(_preflight - 1)"
assert_eq "--resume after that phase: nothing either" "Preflight checks passed" "$(_preflight xz 1 'touch "${CHECKPOINT_DIR}/optional_modules"')"
assert_eq "no mksquashfs and no saved changes: the same question" "without mksquashfs|Nothing was changed" "$(_preflight mksquashfs 1 PERSISTENCE_MODE=none)"
assert_eq "…with saved changes they have a place" "Preflight checks passed" "$(_preflight mksquashfs 1 PERSISTENCE_MODE=changes)"

# The real tar of this machine, and the packages the check has built in
assert_eq "a tar that needs no xz next to it will do (bsdtar, busybox)" "" "$(
    export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" LOG_FILE=/dev/null; for m in constants logging utils modules; do source "${LIB_DIR}/${m}.sh"; done
    command() { [[ "$*" != "-v xz" ]] && builtin command "$@"; }; desktop_extras_problem )"

echo "=== Said at the end ==="
# The last window, not only a line above it: the next question clears the screen
_last_window() {
    ( set -euo pipefail; export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" LOG_FILE=/dev/null SKIPPED_LOG="${T}/skipped" DRY_RUN=0
      for m in constants logging utils; do source "${LIB_DIR}/${m}.sh"; done
      left_out_note )
}
printf 'iso-codes, an extra package\n2026-12-31T19:00:00Z\tSwap file: too small\tcmd: x\n' > "${T}/skipped"
assert_eq "what was left out, in one line each" "iso-codes, an extra package|Swap file: too small" "$(printf '%b' "$(_last_window)" | sed -n 's/^ *- //p' | paste -sd'|' -)"
rm "${T}/skipped"
assert_eq "nothing left out: no word" "" "$(_last_window)"
# whiptail cuts off what does not fit, without a word: this has to be at the top
assert_eq "the last window has it right after the first line" "2" "$(
    export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" LOG_FILE=/dev/null SKIPPED_LOG="${T}/skipped"; echo "iso-codes, x" > "${T}/skipped"
    for m in constants logging utils; do source "${LIB_DIR}/${m}.sh"; done; dialog_msgbox() { printf '%b\n' "$2"; }
    eval "$(sed -n '/local complete_msg=/,/dialog_msgbox "Installation Complete"/p' "${SCRIPT_DIR}/tui/progress.sh" | sed 's/^ *local //')" | grep -v '^$' | grep -n 'LEFT OUT' | cut -d: -f1 )"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
