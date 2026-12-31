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
hashes=$(find "${MOUNTPOINT}" -name .porteux-installer-accounts)
assert_eq "a script sh can read" "0" "$(rc=0; sh -n "${script}" || rc=$?; echo "${rc}")"
R="${T}/r"; B="${T}/bin"; mkdir -p "${B}"
sed "s|/usr/s\\?bin/|${B}/|g; s|/etc/|${R}/etc/|g; s|/var/|${R}/var/|g; s|^PATH=.*|PATH=${B}:${PATH}|" "${script}" > "${T}/script"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "${B}/$1"; chmod +x "${B}/$1"; }
stub id '[ ! -e "$HOME_AT.made" ] || THERE=1000; case "$1" in -u) [ -n "$THERE" ] || exit 1; echo "$THERE" ;; -g) echo 1000 ;; esac'
stub getent 'case "$1 $2" in "group wheel") ;; "group 1000") [ -z "$NO_GROUP" ] ;; "passwd jan") echo "jan:x:1000:1000::$HOME_AT:/bin/bash" ;; *) exit 2 ;; esac'
# NO_ACCOUNT: it cannot be made
stub useradd "echo useradd \"\$*\" >> ${T}/calls; [ -z \"\$NO_ACCOUNT\" ] || exit 1; mkdir -p \"\${HOME_AT%/*}\"; touch \"\$HOME_AT.made\""
for c in usermod groupadd chown; do stub "$c" "echo $c \"\$*\" >> ${T}/calls"; done
# NO_PASSWORD: whose cannot be set
stub chpasswd "who=\$(cut -d: -f1); echo \"chpasswd \$who\" >> ${T}/calls; [ \"\$who\" != \"\$NO_PASSWORD\" ]"
# _start [uid of the account that is there] — one start of the computer
_start() { : > "${T}/calls"; THERE="${1:-}" HOME_AT="${R}/home/jan" NO_GROUP="${NO_GROUP:-}" NO_PASSWORD="${NO_PASSWORD:-}" NO_ACCOUNT="${NO_ACCOUNT:-}" sh "${T}/script"; sed "s|${R}||g" "${T}/calls" | paste -sd'|'; }
_fresh() { rm -rf "${R}"; mkdir -p "${R}"/{etc/skel,var/log}; echo setting > "${R}/etc/skel/.bashrc"; if [[ -n "${hashes}" ]]; then cp -p "${hashes}" "${R}/etc/"; fi; }
# _secrets — files of the installed system that have a hash in them
_secrets() { grep -rlF '$6$' "${R}" "${T}/script" 2>/dev/null | sed "s|${R}||; s|${T}/||" | LC_ALL=C sort | paste -sd' ' - || true; }

echo "=== The first start ==="
_fresh
assert_eq "the account is made, in the groups there are" "chpasswd root|useradd -m -G wheel -s /bin/bash jan|chpasswd jan" "$(_start)"
assert_eq "it is there: and only once" "" "$(_start)"
_fresh
assert_eq "the account could not be made: no password for it" "chpasswd root|useradd -m -G wheel -s /bin/bash jan" "$(NO_ACCOUNT=1 _start)"
assert_eq "…tried again at the next start" "useradd -m -G wheel -s /bin/bash jan|chpasswd jan" "$(_start)"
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
echo "=== The hashes of the passwords (porteux#4) ==="
_mode() { command ls -l "$1" | cut -c2-10; }
assert_eq "nobody but root reads them" "rw-------" "$(_mode "${hashes:-/dev/null}")"
assert_eq "…nor the script" "rwx------" "$(_mode "${script}")"
# With the usual umask, from the very first moment: the disk can be looked at while it is being installed
assert_eq "…they were never open to others" "" "$(
    rm -rf "${T}/mnt2"; umask 022; MOUNTPOINT="${T}/mnt2"; chmod() { :; }
    ROOT_PASSWORD_HASH='$6$a$ROOT' USERNAME=jan USER_PASSWORD_HASH='$6$a$JAN' system_create_users >/dev/null 2>&1; find "${T}/mnt2" -type f -perm /044 -exec grep -lF '$6$' {} + )"
assert_eq "only in their file" "/etc/.porteux-installer-accounts" "$(_fresh; _secrets)"
_fresh; _start >/dev/null
assert_eq "gone after the first start that has made the account" "" "$(_secrets)"
_fresh; NO_ACCOUNT=1 _start >/dev/null
assert_eq "no account yet: they stay for the next start" "/etc/.porteux-installer-accounts" "$(_secrets)"
_fresh; NO_PASSWORD=jan _start 1000 >/dev/null
assert_eq "the password could not be set: they stay" "/etc/.porteux-installer-accounts" "$(_secrets)"
assert_eq "…and it is set at the next start" "yes" "$([[ "$(_start 1000)" == *"chpasswd jan"* ]] && echo yes || echo no)"
assert_eq "…then they go" "" "$(_secrets)"
_fresh; NO_PASSWORD=jan _start 1000 >/dev/null
assert_eq "root has a password by then, perhaps a new one: it is not set back" "no" "$([[ "$(_start 1000)" == *"chpasswd root"* ]] && echo yes || echo no)"
assert_eq "the log is for root only: a tool can quote the line it refuses" "rw-------" "$(_mode "${R}/var/log/porteux-installer-firstboot.log")"
_fresh; printf '%s\n' 'ro.t:$6$a$DOT' 'root:$6$a$ROOT' 'rooter:$6$a$LONG' > "${R}/etc/.porteux-installer-accounts"; sed 's/\bjan\b/ro.t/g' "${T}/script" > "${T}/script2"
stub chpasswd "cat >> ${T}/lines"; rm -f "${T}/lines"; mv "${T}/script" "${T}/script1"; mv "${T}/script2" "${T}/script"; _start 1000 >/dev/null; mv "${T}/script1" "${T}/script"
assert_eq "each gets its own line: a dot is no pattern, rooter is not root" 'root:$6$a$ROOT ro.t:$6$a$DOT' "$(paste -sd' ' "${T}/lines")"
stub chpasswd "who=\$(cut -d: -f1); echo \"chpasswd \$who\" >> ${T}/calls; [ \"\$who\" != \"\$NO_PASSWORD\" ]"
_fresh; NO_PASSWORD=root _start 1000 >/dev/null
assert_eq "the same for root" "/etc/.porteux-installer-accounts" "$(_secrets)"
_fresh; touch "${R}/etc/.porteux-installer-firstboot-done"
assert_eq "the power went out before they were deleted: nothing is done again" "" "$(_start 1000)"
assert_eq "…but they go" "" "$(_secrets)"
_fresh; rm "${R}/etc/.porteux-installer-accounts"
assert_eq "…or right after: the account is completed, no password is touched" "no" "$([[ "$(_start 1000)" == *chpasswd* ]] && echo yes || echo no)"
assert_eq "…and that was it" "" "$(_start 1000)"
_fresh; _start 33 >/dev/null
assert_eq "an account of the system by that name: they go as well" "" "$(_secrets)"
_fresh; _start 1000 >/dev/null
assert_eq "not in the log of the first start" "0" "$(grep -cF '$6$' "${R}/var/log/porteux-installer-firstboot.log" || true)"
# _only <variables> — installed with only one of the two passwords
_only() { ( rm -rf "${T}/mnt3"; MOUNTPOINT="${T}/mnt3"; unset ROOT_PASSWORD_HASH USERNAME USER_PASSWORD_HASH; eval "$1"; system_create_users >/dev/null 2>&1
    cut -d: -f1 "$(find "${T}/mnt3" -name .porteux-installer-accounts)" | paste -sd' ' - ); }
assert_eq "only root" "root" "$(_only "ROOT_PASSWORD_HASH='\$6\$a\$ROOT'")"
assert_eq "only the user" "jan" "$(_only "USERNAME=jan USER_PASSWORD_HASH='\$6\$a\$JAN'")"
assert_eq "root as the login of the user: the password of root is the one given for root" "root:\$6\$a\$ROOT" \
    "$(rm -rf "${T}/mnt4"; MOUNTPOINT="${T}/mnt4"; ROOT_PASSWORD_HASH='$6$a$ROOT' USERNAME=root USER_PASSWORD_HASH='$6$a$JAN' system_create_users >/dev/null 2>&1; cat "$(find "${T}/mnt4" -name .porteux-installer-accounts)")"
# PorteuX does not look at them then, so nothing would ever delete them
assert_eq "without saved changes the hashes are not written at all, and that is said" "0 1" "$(
    rm -rf "${T}/mnt5"; mkdir "${T}/mnt5"; : > "${SKIPPED_LOG}"; MOUNTPOINT="${T}/mnt5"; PERSISTENCE_MODE=none ROOT_PASSWORD_HASH='$6$a$ROOT' USERNAME=jan USER_PASSWORD_HASH='$6$a$JAN' system_create_users >/dev/null 2>&1
    echo "$(grep -rlF '$6$' "${T}/mnt5" | wc -l) $(grep -c 'toor' "${SKIPPED_LOG}" || true)")"
ROOT_PASSWORD_HASH='$6$b$NEW' USERNAME=jan USER_PASSWORD_HASH='$6$b$NEW' system_create_users >/dev/null 2>&1
assert_eq "the phase done again by --resume: the new ones, once" "2 0" "$(grep -c 'NEW' "${hashes:-/dev/null}" || true) $(grep -cE 'ROOT|JAN' "${hashes:-/dev/null}" || true)"

# The list with one name less replaces the only copy: on xfs its name can get to the disk first
_fresh; stub sync "echo \"sync \$(cut -d: -f1 ${R}/etc/.porteux-installer-accounts.new 2>/dev/null) of \$(cut -d: -f1 ${R}/etc/.porteux-installer-accounts | paste -sd, -)\" >> ${T}/calls"
assert_eq "the shorter list is on the disk before it replaces the longer one" "sync jan of root,jan" "$(_start 1000 | tr '|' '\n' | grep 'sync jan')"

echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
