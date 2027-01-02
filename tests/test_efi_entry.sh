#!/usr/bin/env bash
# tests/test_efi_entry.sh — PorteuX gets an entry of its own in the firmware (porteux#11)
#
# The medium of PorteuX 3.0 has no efibootmgr. Without an entry the firmware goes on starting the
# system that was there before, and PorteuX next to it looks as if it had not been installed.
# The one in data/ is only asked for its version here; the rest runs a stand-in, packed the same way.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# It refuses to run without its libraries, as the real one does
mkdir -p "${T}/data" "${T}/src/efibootmgr"
cat > "${T}/src/efibootmgr/efibootmgr" << 'EOF'
#!/bin/bash
for lib in libefiboot.so.1 libefivar.so.1; do
    if [[ ! -e "${LD_LIBRARY_PATH:-/nowhere}/${lib}" ]]; then echo "${lib}: cannot open shared object file" >&2; exit 127; fi
done
if [[ "$1" == --version ]]; then echo "version 18"; exit 0; fi
printf '%s ' "$@" >> "${CALLS}"; exit "${EFI_RC:-0}"
EOF
chmod +x "${T}/src/efibootmgr/efibootmgr"; touch "${T}/src/efibootmgr/libefiboot.so.1"
tar -czf "${T}/data/incomplete.tar.gz" -C "${T}/src" efibootmgr
touch "${T}/src/efibootmgr/libefivar.so.1"; tar -czf "${T}/data/efibootmgr.tar.gz" -C "${T}/src" efibootmgr

# _entry [shell code to run first] — the entry as the installer makes it: what efibootmgr was told,
# then what is said to have been left out
_entry() {
    rm -rf "${T:?}"/{calls,skipped,tmp}; mkdir -p "${T}/tmp"; : > "${T}/calls"
    set +e
    ( set -euo pipefail; shopt -s inherit_errexit
      export _PORTEUX_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${T}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" \
          DRY_RUN=0 NON_INTERACTIVE=1 MOUNTPOINT="${T}/mnt" TMPDIR="${T}/tmp" ESP_PARTITION=/dev/zz1 TARGET_DISK=/dev/zz CALLS="${T}/calls"
      for m in constants logging utils bootloader; do source "${LIB_DIR}/${m}.sh"; done
      _partition_to_disk() { echo /dev/zz; }
      command() { if [[ "$*" == *efibootmgr* ]]; then return 1; fi; builtin command "$@"; }
      eval "${1:-}"
      _configure_efi_boot_entry
    ) > "${T}/screen" 2>&1
    local rc=$?
    set -e
    if [[ ${rc} -ne 0 ]]; then printf 'stops with %s ' "${rc}"; fi
    cat "${T}/calls"
    if [[ -s "${T}/skipped" ]]; then printf 'left out: %s' "$(grep -oE 'no entry of its own|choose the disk|/dev/zz' "${T}/skipped" | LC_ALL=C sort -u | paste -sd' ' -)"; fi
    echo
}
MADE='--create --disk /dev/zz --part 1 --loader \EFI\BOOT\bootx64.efi --label PorteuX --quiet '
NONE="left out: /dev/zz choose the disk no entry of its own"

echo "=== The live medium has no efibootmgr ==="
assert_eq "the one that came with the installer makes the entry" "${MADE}" "$(_entry)"
assert_eq "…and nothing stays in the temporary directory" "" "$(find "${T}/tmp" -mindepth 1)"

echo "=== It has one ==="
OWN='command() { builtin command "$@"; }; efibootmgr() { printf "%s " "$@" >> "${CALLS}"; }; tar() { echo "UNPACKS" >> "${CALLS}"; }'
assert_eq "its own is used" "${MADE}" "$(_entry "${OWN}")"

echo "=== No entry can be made: said at the end, not only in passing ==="
assert_eq "the archive is not there" "${NONE}" "$(_entry 'DATA_DIR=/nowhere')"
assert_eq "…and nothing stays in the temporary directory" "" "$(find "${T}/tmp" -mindepth 1)"
assert_eq "it does not run here" "${NONE}" "$(_entry 'tar() { command tar -xzf "${T}/data/incomplete.tar.gz" -C "${*: -1}"; }')"
assert_eq "the partition is not known" "left out: choose the disk no entry of its own" "$(_entry 'ESP_PARTITION=""; TARGET_DISK=""')"
assert_eq "the firmware refuses it" "${MADE}${NONE}" "$(_entry 'export EFI_RC=5')"
assert_eq "…and it is not said to be there" "0" "$(grep -c 'entry created' "${T}/screen" || true)"

echo "=== The partition and the disk it names ==="
# A file written by hand can name the partition by a link, whose name ends in digits of its own
assert_eq "an EFI partition given as a link" "${MADE}" "$(_entry 'ln -sfn /dev/zz1 "${T}/1234-5678"; ESP_PARTITION="${T}/1234-5678"')"
assert_eq "the EFI partition is on another disk: that one is to be chosen" "${NONE}" "$(_entry 'DATA_DIR=/nowhere TARGET_DISK=/dev/yy')"
assert_eq "it fails, then --resume makes it: nothing is left to say" "${MADE}" "$(_entry 'D="${DATA_DIR}"; DATA_DIR=/nowhere; _configure_efi_boot_entry; DATA_DIR="${D}"')"

echo "=== The real one in data/ ==="
tar -xzf "${SCRIPT_DIR}/data/efibootmgr.tar.gz" -C "${T}"
assert_eq "nothing but the program, its libraries and their licences" "COPYING.efibootmgr COPYING.efivar efibootmgr libefiboot.so.1 libefivar.so.1" \
    "$(find "${T}/efibootmgr" -mindepth 1 -printf '%f\n' | LC_ALL=C sort | paste -sd' ' -)"
assert_eq "its libraries come from there, not from this system" "2" "$(LD_LIBRARY_PATH="${T}/efibootmgr" ldd "${T}/efibootmgr/efibootmgr" | grep -c "=> ${T}/efibootmgr/" || true)"
assert_eq "it runs" "version 18" "$(LD_LIBRARY_PATH="${T}/efibootmgr" "${T}/efibootmgr/efibootmgr" --version 2>&1)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
