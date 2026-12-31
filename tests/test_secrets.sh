#!/usr/bin/env bash
# tests/test_secrets.sh — hashe haseł w presecie: tylko na życzenie i tylko dla właściciela
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" NON_INTERACTIVE=1
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT
export LOG_FILE="${TEST_TMPDIR}/test.log" SKIPPED_LOG="${TEST_TMPDIR}/skipped.log" TMPDIR="${TEST_TMPDIR}"
for _m in constants logging utils config preset; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

echo "=== Preset: hashe haseł tylko na życzenie (porteux#4) ==="
ROOT_PASSWORD_HASH='$6$sol$HASHROOTA' USERNAME="maciej" USER_PASSWORD_HASH='$6$sol$HASHKONTA'
preset_export "${TEST_TMPDIR}/bez.conf" >/dev/null 2>&1
assert_eq "bez słowa o hasłach: hasha nie ma, także w komentarzu" "0" \
    "$(grep -c 'HASHROOTA\|HASHKONTA\|PASSWORD_HASH' "${TEST_TMPDIR}/bez.conf" || true)"
assert_eq "…a reszta konta zostaje" "USERNAME='maciej'" "$(grep '^USERNAME=' "${TEST_TMPDIR}/bez.conf" || true)"
assert_eq "…i plik mówi, że o hasła zapyta kreator" "1" "$(grep -c '^# .*asks for' "${TEST_TMPDIR}/bez.conf" || true)"
preset_export "${TEST_TMPDIR}/inne.conf" yes >/dev/null 2>&1
assert_eq "zgodą jest tylko with-passwords, nie byle co" "0" "$(grep -c 'HASHROOTA\|HASHKONTA' "${TEST_TMPDIR}/inne.conf" || true)"
( IFS=:; preset_export "${TEST_TMPDIR}/ifs.conf" >/dev/null 2>&1 )
assert_eq "…także gdy wołający zmienił IFS" "0" "$(grep -c 'HASHROOTA\|HASHKONTA' "${TEST_TMPDIR}/ifs.conf" || true)"
assert_eq "wczytany w nowej sesji: brakuje samych haseł" "ROOT_PASSWORD_HASH USER_PASSWORD_HASH" "$(
    unset "${ACCOUNT_VARS[@]}"; preset_import "${TEST_TMPDIR}/bez.conf" >/dev/null 2>&1
    for v in "${ACCOUNT_VARS[@]}"; do [[ -n "${!v:-}" ]] || echo "${v}"; done | paste -sd' ' -)"
assert_eq "wczytany po innym w tej samej sesji: nie dziedziczy cudzych haseł" "maciej brak brak" "$(
    USERNAME=alice ROOT_PASSWORD_HASH='$6$cudzy$1' USER_PASSWORD_HASH='$6$cudzy$2'
    preset_import "${TEST_TMPDIR}/bez.conf" >/dev/null 2>&1; echo "${USERNAME} ${ROOT_PASSWORD_HASH:-brak} ${USER_PASSWORD_HASH:-brak}")"
echo 'HOSTNAME="$(id)"' > "${TEST_TMPDIR}/zly.conf"
assert_eq "…a gdy się nie wczytał, nic się nie zmienia" '$6$moj$1 $6$moj$2' "$(
    ROOT_PASSWORD_HASH='$6$moj$1' USER_PASSWORD_HASH='$6$moj$2'
    preset_import "${TEST_TMPDIR}/zly.conf" >/dev/null 2>&1 || true; echo "${ROOT_PASSWORD_HASH:-brak} ${USER_PASSWORD_HASH:-brak}")"

echo "=== Preset z hashami: tylko dla właściciela ==="
_mode() { command ls -l "$1" | cut -c2-10; }
(
    umask 022
    preset_export "${TEST_TMPDIR}/nowy.conf" with-passwords >/dev/null 2>&1
    echo stary > "${TEST_TMPDIR}/stary.conf"; chmod 644 "${TEST_TMPDIR}/stary.conf"
    exec 3< "${TEST_TMPDIR}/stary.conf"; preset_export "${TEST_TMPDIR}/stary.conf" with-passwords >/dev/null 2>&1; cat <&3 > "${TEST_TMPDIR}/otwarty"
)
assert_eq "nowy preset ma prawa 600" "rw-------" "$(_mode "${TEST_TMPDIR}/nowy.conf")"
assert_eq "nadpisany preset też"     "rw-------" "$(_mode "${TEST_TMPDIR}/stary.conf")"
assert_eq "…a kto miał otwarty stary plik, nie zobaczy hashy" "stary" "$(cat "${TEST_TMPDIR}/otwarty")"
assert_eq "oba hashe są w presecie"  "2" \
    "$(grep -c '^[A-Z]*_PASSWORD_HASH=.*HASH\(ROOTA\|KONTA\)' "${TEST_TMPDIR}/nowy.conf" || true)"
mkdir "${TEST_TMPDIR}/katalog"
assert_eq "katalog zamiast pliku: odmowa i nic w nim" "nie 0" "$(preset_export "${TEST_TMPDIR}/katalog" >/dev/null 2>&1 && echo -n tak || echo -n nie; echo " $(find "${TEST_TMPDIR}/katalog" -type f | wc -l | tr -d ' ')")"
assert_eq "nie ma gdzie pisać: odmowa" "nie" "$(preset_export /proc/nie/ma.conf >/dev/null 2>&1 && echo tak || echo nie)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
