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

# _phase [shell code to run first] — The phase as the installer runs it: "goes on" or the exit
# code, then what is said to have been left out
_phase() {
    rm -rf "${T:?}"/{mnt,skipped,calls,log,tmp}; mkdir -p "${T}/mnt" "${T}/tmp"; : > "${T}/calls"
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
      tar() { mkdir -p "${@: -1}/usr/share"; echo data > "${@: -1}/usr/share/file"; }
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
assert_eq "it cannot be unpacked (no xz on the live medium)" "${BOTH}" "$(_phase 'tar() { return 2; }')"
assert_eq "…the second one is tried all the same" "get iso-codes-4.20.1-noarch-2.txz get sound-theme-freedesktop-0.8-noarch-1.txz" "$(paste -sd' ' "${T}/calls")"
assert_eq "…and nothing stays in the temporary directory" "" "$(find "${T}/tmp" -mindepth 1)"
assert_eq "it cannot be downloaded" "${BOTH}" "$(_phase 'eval "real_$(declare -f curl)"; curl() { [[ "$*" != *" -o "* ]] || return 22; real_curl "$@"; }')"
assert_eq "the server does not answer" "${BOTH}" "$(_phase 'curl() { return 6; }')"
assert_eq "…that is said, not only written down" "2" "$(grep -c 'Could not find' "${T}/screen" || true)"
assert_eq "only one of them is missing on the server" "goes on, left out: sound-theme-freedesktop" \
    "$(_phase 'curl() { local a="$*"; if [[ "${a}" == *" -o "* ]]; then : > "$(sed "s/.* -o \([^ ]*\).*/\1/" <<< "${a}")"; else echo "\"iso-codes-4.20.1-noarch-2.txz\""; fi; }')"

# Then the paths would start at /, and the package would be unpacked into /root of the live system
assert_eq "no temporary directory: nothing is unpacked anywhere" "${BOTH}" "$(_phase 'mktemp() { return 1; }; mkdir() { [[ "${@: -1}" != /root* ]] || echo "mkdir ${*: -1}" >> "${T}/calls"; command mkdir "$@"; }; tar() { echo "tar $*" >> "${T}/calls"; }')"
assert_eq "…and no directory is made in /root" "" "$(cat "${T}/calls")"
assert_eq "a module cut off half way (the disk is full) does not stay" "goes on" "$(_phase 'PERSISTENCE_MODE=changes; mksquashfs() { echo half > "$2"; return 1; }')"
assert_eq "…it would be loaded at every start" "" "$(_modules)"

echo "=== No mksquashfs on the live medium ==="
NO_SQUASH='unset -f mksquashfs; command() { [[ "$*" != "-v mksquashfs" ]] && builtin command "$@"; }'
assert_eq "the files go to the changes" "goes on" "$(_phase "PERSISTENCE_MODE=changes; ${NO_SQUASH}")"
assert_eq "…where the system finds them" "data" "$(cat "${T}"/mnt/porteux/changes/usr/share/file 2>/dev/null || true)"
assert_eq "without saved changes there is no place for them" "${BOTH}" "$(_phase "PERSISTENCE_MODE=none; ${NO_SQUASH}")"

echo "=== No xz: said before the disk is touched ==="
# _preflight <xz: yes|no> <iso_extract reached?> <optional_modules reached?>
_preflight() {
    rm -rf "${T}/points"; mkdir "${T}/points"
    if [[ "$2" == yes ]]; then touch "${T}/points/iso_extract"; fi
    if [[ "$3" == yes ]]; then touch "${T}/points/optional_modules"; fi
    { sed '$d' "${SCRIPT_DIR}/install.sh"; cat <<STUBS
is_root() { :; }; ensure_dns() { :; }; has_network() { :; }; sync_clock() { :; }; is_efi() { :; }; changes_file_problem() { :; }
command() { if [[ "\$1" == -v ]]; then [[ "\$2" != xz || "$1" == yes ]]; else builtin command "\$@"; fi; }
ISO_URL=https://e.pl/porteux.iso; preflight_checks
STUBS
    } | sed "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|" > "${T}/preflight.sh"
    CHECKPOINT_DIR="${T}/points" LOG_FILE="${T}/log" bash "${T}/preflight.sh" 2>&1 < /dev/null | grep -oE 'without xz|Preflight checks passed' | paste -sd'|' - || true
}
assert_eq "a word about it, and it goes on" "without xz|Preflight checks passed" "$(_preflight no no no)"
assert_eq "with xz there is nothing to say" "Preflight checks passed" "$(_preflight yes no no)"
assert_eq "--resume after that phase: nothing either" "Preflight checks passed" "$(_preflight no yes yes)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
