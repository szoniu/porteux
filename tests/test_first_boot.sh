#!/usr/bin/env bash
# tests/test_first_boot.sh — the script that makes the account at the first start, also when
# the power goes out during that start (void#57)
#
# The real script, with its paths moved into a directory and stubs instead of the tools.
# With the real ones: tests/e2e/accounts.sh.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"
for _m in constants logging utils system; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
_configure_autologin() { :; }
ROOT_PASSWORD_HASH='$6$a$ROOT' USERNAME=jan USER_PASSWORD_HASH='$6$a$JAN' USER_GROUPS=wheel,nosuch system_create_users >/dev/null 2>&1
script=$(find "${MOUNTPOINT}" -name rc.porteux-setup)
assert_eq "a script sh can read" "0" "$(rc=0; sh -n "${script}" || rc=$?; echo "${rc}")"
R="${T}/r"; B="${T}/bin"; mkdir -p "${B}"
sed "s|/usr/s\\?bin/|${B}/|g; s|/etc/|${R}/etc/|g; s|/var/|${R}/var/|g; s|^PATH=.*|PATH=${B}:${PATH}|" "${script}" > "${T}/script"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "${B}/$1"; chmod +x "${B}/$1"; }
stub id 'case "$1" in -u) [ -n "$THERE" ] || exit 1; echo "$THERE" ;; -g) echo 1000 ;; esac'
stub getent 'case "$1 $2" in "group wheel") ;; "group 1000") [ -z "$NO_GROUP" ] ;; "passwd jan") echo "jan:x:1000:1000::$HOME_AT:/bin/bash" ;; *) exit 2 ;; esac'
for c in useradd usermod groupadd chown; do stub "$c" "echo $c \"\$*\" >> ${T}/calls"; done
stub chpasswd "echo \"chpasswd \$(cut -d: -f1)\" >> ${T}/calls"
# _start [uid of the account that is there] — one start of the computer
_start() { : > "${T}/calls"; THERE="${1:-}" HOME_AT="${R}/home/jan" NO_GROUP="${NO_GROUP:-}" sh "${T}/script"; sed "s|${R}||g" "${T}/calls" | paste -sd'|'; }
_fresh() { rm -rf "${R}"; mkdir -p "${R}"/{etc/skel,var/log}; echo setting > "${R}/etc/skel/.bashrc"; }

echo "=== The first start ==="
_fresh
assert_eq "the account is made, in the groups there are" "chpasswd root|useradd -m -G wheel -s /bin/bash jan|chpasswd jan" "$(_start)"
assert_eq "the account could not be made: tried again at the next start" "chpasswd root|useradd -m -G wheel -s /bin/bash jan|chpasswd jan" "$(_start)"
_start 1000 >/dev/null
assert_eq "it is there: and only once" "" "$(_start 1000)"
echo "=== The power went out during it ==="
_fresh; stub getent 'case "$1 $2" in "group wheel"|"group jan") ;; *) exit 2 ;; esac'
assert_eq "only its group was written: useradd takes that one" "chpasswd root|useradd -m -g jan -G wheel -s /bin/bash jan|chpasswd jan" "$(_start)"
stub getent 'case "$1 $2" in "group wheel") ;; "group 1000") [ -z "$NO_GROUP" ] ;; "passwd jan") echo "jan:x:1000:1000::$HOME_AT:/bin/bash" ;; *) exit 2 ;; esac'
_fresh
assert_eq "/etc/passwd was written, nothing after it" \
    "chpasswd root|groupadd -g 1000 jan|usermod -a -G wheel jan|chown -R jan:1000 /home/jan|chpasswd jan" "$(NO_GROUP=1 _start 1000)"
assert_eq "…the home directory is there with its settings" "setting" "$(cat "${R}/home/jan/.bashrc")"
_fresh; mkdir -p "${R}/home/jan"; echo mine > "${R}/home/jan/.bashrc"; _start 1000 >/dev/null
assert_eq "what is in it already stays" "mine" "$(cat "${R}/home/jan/.bashrc")"
_fresh; touch "${R}"/etc/{shadow.ciomTZntL,shadow+,passwd.lock,passwd.812,passwd.20261230,shadow.1.bak,passwd,passwd-,shadow.cio}; _start >/dev/null
assert_eq "copies of the hashes and locks go, nothing else does" "passwd passwd- passwd.20261230 shadow.1.bak shadow.cio" \
    "$(find "${R}/etc" -maxdepth 1 -type f ! -name '.*' -printf '%f\n' | LC_ALL=C sort | paste -sd' ' -)"
_fresh
assert_eq "an account of the system by that name is not taken over, and gets no password" "chpasswd root" "$(_start 33)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
