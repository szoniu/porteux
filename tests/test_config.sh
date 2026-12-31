#!/usr/bin/env bash
# test_config.sh — Test config save/load round-trip
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

export _PORTEUX_INSTALLER=1
export DRY_RUN=1
export NON_INTERACTIVE=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/config.sh"

# Test round-trip
T=$(mktemp -d "${TMPDIR:-/tmp}/porteux-test-config.XXXXXX")
trap 'rm -rf "${T}"' EXIT
export LOG_FILE="${T}/test.log"
TMPFILE="${T}/config"

# Set some values
export TARGET_DISK="/dev/sda"
export PARTITION_SCHEME="auto"
export FILESYSTEM="ext4"
export DESKTOP_VARIANT="kde"
export BOOT_MODE="normal"
export PERSISTENCE_MODE="changes"
export HOSTNAME="testbox"
export TIMEZONE="Europe/Warsaw"
export LOCALE="pl_PL.UTF-8"
export KEYMAP="pl"
export USERNAME="testuser"
export ROOT_PASSWORD_HASH='$6$test$hash'
export USER_PASSWORD_HASH='$6$test$hash2'
export USER_GROUPS="wheel,audio,video"
export NVIDIA_MODULE="no"

# Save
config_save "${TMPFILE}"

# Clear
unset TARGET_DISK PARTITION_SCHEME FILESYSTEM DESKTOP_VARIANT
unset BOOT_MODE PERSISTENCE_MODE HOSTNAME TIMEZONE LOCALE KEYMAP

# Load
config_load "${TMPFILE}"

# Verify
errors=0
[[ "${TARGET_DISK}" == "/dev/sda" ]] || { echo "FAIL: TARGET_DISK"; errors=$((errors+1)); }
[[ "${DESKTOP_VARIANT}" == "kde" ]] || { echo "FAIL: DESKTOP_VARIANT"; errors=$((errors+1)); }
[[ "${BOOT_MODE}" == "normal" ]] || { echo "FAIL: BOOT_MODE"; errors=$((errors+1)); }
[[ "${PERSISTENCE_MODE}" == "changes" ]] || { echo "FAIL: PERSISTENCE_MODE"; errors=$((errors+1)); }
[[ "${HOSTNAME}" == "testbox" ]] || { echo "FAIL: HOSTNAME"; errors=$((errors+1)); }

if [[ ${errors} -eq 0 ]]; then
    echo "PASS: Config round-trip test (all variables preserved)"
else
    echo "FAIL: ${errors} variables lost in round-trip"
    exit 1
fi

# Test validation
export DESKTOP_VARIANT="invalid"
if validate_config 2>/dev/null; then
    echo "FAIL: Validation should reject invalid DESKTOP_VARIANT"
    exit 1
else
    echo "PASS: Validation correctly rejects invalid DESKTOP_VARIANT"
fi

# The config is read from a fixed name in /tmp and the installer runs as root, so a
# file made by somebody else must not get to run anything (porteux#8)
PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}
RAN="${T}/ran"
# _loads <line> — loaded? ran something? what are HOSTNAME and KEYMAP now?
_loads() {
    (
        rm -f "${RAN}"; HOSTNAME=before KEYMAP=de
        printf '%s\n' "KEYMAP='pl'" "$1" > "${TMPFILE}"
        rc=0; config_load "${TMPFILE}" >/dev/null 2>&1 || rc=$?
        echo "${rc} $([[ -e "${RAN}" ]] && echo RAN || echo quiet) ${HOSTNAME} ${KEYMAP}"
    )
}
# _value <NAME> <line> — what NAME is after loading that one line
_value() {
    (
        printf '%s\n' "$2" > "${TMPFILE}"
        config_load "${TMPFILE}" >/dev/null 2>&1 || { echo REFUSED; exit 0; }
        echo "${!1}"
    )
}

echo "=== Values are read, never run ==="
for line in "HOSTNAME=x\$(touch ${RAN})" "HOSTNAME=\"\$(touch ${RAN})\"" "HOSTNAME=\`touch ${RAN}\`" "HOSTNAME=x; touch ${RAN}" \
            "HOSTNAME=x touch ${RAN}" "HOSTNAME=x#\$(touch ${RAN})" "HOSTNAME \$(touch ${RAN})='x'" "HOSTNAME='x'\$(touch ${RAN})" \
            "HOSTNAME=<(touch ${RAN})" "HOSTNAME=\$'x'\$(touch ${RAN})" "HOSTNAME=(\$(touch ${RAN}))" "HOSTNAME=x&touch ${RAN}" \
            "HOSTNAME=\"\${KEYMAP:=\$(touch ${RAN})}\"" "export HOSTNAME=\$(touch ${RAN})" "HOSTNAME='x" \
            "export  HOSTNAME=\$(touch ${RAN})" $'export\tHOSTNAME='"\$(touch ${RAN})" "HOSTNAME[\$(touch ${RAN})]=x" "HOSTNAME+=\$(touch ${RAN})" \
            "HOSTNAME='x'"$'\r'"#\$(touch ${RAN})" "HOSTNAME='x'"$'\v'"#;touch ${RAN}" "HOSTNAME='x'"$'\f'"#\$(touch ${RAN})" $'\r'"HOSTNAME=x"; do
    assert_eq "refused as a whole: $(printf '%q' "${line//${RAN}/F}")" "1 quiet before de" "$(_loads "${line}")"
done

echo "=== Text that would become a command later ==="
# bash works out numbers in [[ -le ]]; lang.sh, rc.keymap and rc.porteux-setup are shell
# scripts that root runs in the installed system
for line in "SWAP_SIZE_MIB='a[\$(touch ${RAN})]'" "SHRINK_NEW_SIZE_MIB='1+1'" "PERSISTENCE_SIZE_MIB='1 '" "SWAP_SIZE_MIB='08'" \
            "KEYMAP='pl; touch ${RAN}'" "KEYMAP='\$(touch ${RAN})'" "KEYMAP=\$'\\x24(touch ${RAN})'" "LOCALE='C; touch ${RAN}'" \
            "LOCALE=\$'C\\ntouch ${RAN}'" "TIMEZONE='\`touch ${RAN}\`'" "USERNAME='jan; touch ${RAN}'" "USERNAME='jan kowalski'" \
            "USERNAME='jan init=/bin/sh'" "USER_GROUPS='wheel\"; touch ${RAN}; \"'" \
            "USER_PASSWORD_HASH=\$'\$6\$a\$b\\nroot:\$6\$c\$d'" "ROOT_PASSWORD_HASH='a:b'" "ROOT_PASSWORD_HASH=\$'x\\'; touch ${RAN} #'" \
            "SHRINK_PARTITION='/dev/sda2; touch ${RAN}'" "SHRINK_PARTITION='/dev/sda2&touch'" "TARGET_DISK='/dev/sda|touch'" "ROOT_PARTITION='sda2'" \
            "ESP_PARTITION='/dev/sda1 /dev/sda2'" "SWAP_PARTITION='-a'" \
            "ISO_URL='-K/tmp/x'" "ISO_URL='https://e.pl/a b.iso'" "USERNAME='-r'" "TIMEZONE='../../../etc/shadow'" "TIMEZONE='/etc/shadow'" \
            "UMPC_PANEL_ORIENTATION='right_side_up init=/bin/sh'" "UMPC_FBCON_ROTATE='1 single'" "UMPC_VIDEO_CONNECTOR='x\";touch ${RAN};\"'"; do
    assert_eq "refused, though it is only text: $(printf '%q' "${line//${RAN}/F}")" "1 quiet before de" "$(_loads "${line}")"
done

echo "=== What has to load ==="
assert_eq "an unknown name is skipped" "0 quiet before pl" "$(_loads "NOBODY=\$(touch ${RAN})")"
assert_eq "a file from Windows, without the CR" "0 quiet nuc pl" "$(_loads "HOSTNAME='nuc'"$'\r')"
assert_eq "double quotes, spaces at the end, a comment" "0 quiet a b pl" "$(_loads 'HOSTNAME="a b"   # mine: $(no)')"
assert_eq "a plain word" "0 quiet nuc-1 pl" "$(_loads 'HOSTNAME=nuc-1')"
assert_eq "an empty value" "0 quiet  pl" "$(_loads 'HOSTNAME=')"
assert_eq "export in front" "0 quiet nuc pl" "$(_loads $'export \t HOSTNAME=\'nuc\'')"
assert_eq "the last line without its end" "0 last" "$(printf "KEYMAP='pl'\nHOSTNAME='last'" > "${TMPFILE}"; HOSTNAME=x; config_load "${TMPFILE}" >/dev/null 2>&1; echo "$? ${HOSTNAME}")"
assert_eq "a hash keeps its dollars" '$6$a.b/c$d' "$(_value ROOT_PASSWORD_HASH "ROOT_PASSWORD_HASH='\$6\$a.b/c\$d'")"
assert_eq "groups with spaces, as typed in the wizard" "wheel, audio" "$(_value USER_GROUPS "USER_GROUPS='wheel, audio'")"
assert_eq "a locale with a modifier" "sr_RS.UTF-8@latin" "$(_value LOCALE "LOCALE='sr_RS.UTF-8@latin'")"
assert_eq "a time zone with a sign" "Etc/GMT+1" "$(_value TIMEZONE "TIMEZONE='Etc/GMT+1'")"
assert_eq "an address with parameters" "https://e.pl/a.iso?x=1&y=%20" "$(_value ISO_URL "ISO_URL='https://e.pl/a.iso?x=1&y=%20'")"
assert_eq "a partition by its label" "/dev/disk/by-id/ata-X_1:2+3-part2" "$(_value ROOT_PARTITION "ROOT_PARTITION='/dev/disk/by-id/ata-X_1:2+3-part2'")"
assert_eq "a name of a device can be anything" "\$(touch x) \`y\`" "$(_value GPU_DEVICE_NAME "GPU_DEVICE_NAME='\$(touch x) \`y\`'")"
for f in "${SCRIPT_DIR}"/presets/*; do
    rc=0; ( config_load "${f}" ) >/dev/null 2>&1 || rc=$?
    assert_eq "the example $(basename "${f}")" 0 "${rc}"
done

if [[ ${EUID} -ne 0 ]]; then
    printf '%s\n' "KEYMAP='pl'" > "${T}/closed"; chmod 000 "${T}/closed"
    assert_eq "a file that cannot be read is not a success" 1 "$(rc=0; config_load "${T}/closed" >/dev/null 2>&1 || rc=$?; echo "${rc}")"
fi

if [[ -w /dev/full ]]; then
    printf '%s\n' "KEYMAP='pl'" > "${TMPFILE}"
    assert_eq "no room in /tmp is not a success" 1 "$(rc=0; { _config_plain_lines "${TMPFILE}" > /dev/full; } 2>/dev/null || rc=$?; echo "${rc}")"
fi

echo "=== Whatever config_save writes comes back ==="
for value in "it's" 'a"b' 'back\slash' $'two\nlines\ttab' $'\e[2J' 'żółć $HOME `x`' "'" "\\'" ' '; do
    for loc in "${LC_ALL:-}" C; do
        assert_eq "round trip${loc:+ (${loc})}: $(printf '%q' "${value}")" "0 $(printf '%q' "${value}")" "$(
            if [[ -n "${loc}" ]]; then export LC_ALL="${loc}"; fi
            GPU_DEVICE_NAME="${value}"; config_save "${TMPFILE}" >/dev/null 2>&1; GPU_DEVICE_NAME=""
            rc=0; config_load "${TMPFILE}" >/dev/null 2>&1 || rc=$?
            if [[ -n "${loc}" ]]; then unset LC_ALL; fi
            echo "${rc} $(printf '%q' "${GPU_DEVICE_NAME}")")"
    done
done

echo "=== What would not load back is said before the disk is touched ==="
# The login and the keymap are typed by hand. --resume could not read them again.
_said() { ( export "$1"; validate_config 2>/dev/null | grep -E "^- ${1%%=*} " || true ); }
assert_eq "a login with a space" "- USERNAME has to be one plain word" "$(_said "USERNAME=jan kowalski")"
assert_eq "a keymap with a command" "- KEYMAP has to be one plain word" "$(_said "KEYMAP=pl; reboot")"
assert_eq "a good login" "" "$(_said "USERNAME=jan_k-2")"

echo "=== No copy of the hashes is left behind ==="
assert_eq "after a load and after a refusal" "" "$(
    export TMPDIR="${T}/tmp"; mkdir -p "${TMPDIR}"
    printf '%s\n' "KEYMAP='pl'" > "${TMPFILE}"; config_load "${TMPFILE}" >/dev/null 2>&1
    printf '%s\n' "KEYMAP='pl; x'" > "${TMPFILE}"; config_load "${TMPFILE}" >/dev/null 2>&1 || true
    printf '%s\n' 'KEYMAP=$(x)' > "${TMPFILE}"; config_load "${TMPFILE}" >/dev/null 2>&1 || true
    validate_config >/dev/null 2>&1 || true
    ls -A "${TMPDIR}")"

echo "=== Whose file it is: the one of a fixed name in /tmp can be anybody's ==="
# ls that gives the file to another user, as only root could
mkdir -p "${T}/owner"
printf '#!/bin/sh\nPATH="${PATH#*:}" ls "$@" | awk -v o="${OWNER}" -v m="${MODE:-}" '\''{ if (o != "") $3 = o; if (m != "") $1 = m; print }'\''\n' > "${T}/owner/ls"; chmod +x "${T}/owner/ls"
# _ours <owner> <who runs it> [who has asked for sudo] — yes or no
_ours() {
    ( export PATH="${T}/owner:${PATH}" OWNER="$1" MODE="${MODE:-}"; unset SUDO_UID DOAS_USER
      if [[ -n "${3:-}" ]]; then SUDO_UID="$3"; fi; if [[ -n "${DOAS:-}" ]]; then DOAS_USER="${DOAS}"; fi
      declare -F config_is_ours >/dev/null || { echo "no function"; exit 0; }
      id() { echo 1234; }; eval "$(declare -f config_is_ours | sed "s/\${EUID}/$2/g")"
      if config_is_ours "${F}"; then echo yes; else echo no; fi )
}
F="${T}/own.conf"; echo "HOSTNAME='box'" > "${F}"; chmod 600 "${F}"
assert_eq "root's" "yes" "$(_ours 0 0)"
assert_eq "of the one who has asked for sudo" "yes" "$(_ours 1000 0 1000)"
assert_eq "…or for doas" "yes" "$(DOAS=jan _ours 1234 0)"
assert_eq "of somebody else" "no no" "$(_ours 1001 0 1000) $(DOAS=jan _ours 1001 0)"
assert_eq "root by su: nobody has said who asked" "no" "$(_ours 1000 0)"
assert_eq "without root: one's own, and no word of sudo counts" "yes no" "$(_ours 1000 1000) $(_ours 1001 1000 1001)"
assert_eq "others can write to it" "no no" "$(MODE=-rw-rw---- _ours 0 0) $(MODE=-rw-----w- _ours 0 0)"
assert_eq "a link leads anywhere" "no" "$(ln -s "${F}" "${T}/link"; F="${T}/link"; _ours 0 0)"
assert_eq "what the wizard has saved is one's own" "yes" "$( ( config_save "${F}" ) >/dev/null 2>&1; _ours "" "$(id -u)")"

echo "Passed: ${PASS}, failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]] || exit 1
echo "All config tests passed."
