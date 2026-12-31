#!/usr/bin/env bash
# tests/e2e/accounts.sh — the accounts phase after a power cut, with the real useradd and
# chpasswd, in a Docker container: no disk, no root on the host, less than a minute (void#57)
set -Eeuo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [[ "${1:-}" != inside ]]; then
    # strace kills chpasswd at the moment the new file is to take the place of the old one
    exec docker run --rm --cap-add SYS_PTRACE --cpus 2 --memory 1g -v "${REPO}:/repo:ro" aclemons/slackware:current-full \
        /bin/sh -c 'true >/dev/null 2>&1; exec bash /repo/tests/e2e/accounts.sh inside'
fi
export _PORTEUX_INSTALLER=1 LIB_DIR=/repo/lib DATA_DIR=/repo/data MOUNTPOINT=/tmp/target DRY_RUN=0 NON_INTERACTIVE=1 LOG_FILE=/tmp/log SKIPPED_LOG=/tmp/skipped
: > "${LOG_FILE}"
for m in constants logging utils system; do source "${LIB_DIR}/${m}.sh"; done
trap 'echo "=== stopped at line ${LINENO}"; tail -15 "${LOG_FILE}"; exit 1' ERR
BAD=0
check() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; else echo "  FAIL: $1 — expected '$2', got '$3'"; BAD=1; fi; }
_configure_autologin() { :; }
# Of the passwords test-root, test-jan and test-left. Newer tools refuse what is no hash
ROOT_PASSWORD_HASH='$6$testroot$NmcCK8iTgtInXYbTCBmkWv5xP4UsgoyBPwgJQ/0oL6t2JO/jMGbE5J00zQ89RPzUjPR2AMyGQkzTSRTwjHQlF0'
USER_PASSWORD_HASH='$6$testjan$ELty6NY.nQpB15IlH9bGzTgk1PMA7eYnsTzJC6yBMKMdGNVB5AmNjgo2pSceKPI2hKxOdAMS2D2YrokIxxGUd0'
LEFT='$6$testleft$9JZ5C.bsxte8MRln4em5rjVt0X8509vWy6p0KeU3.xDFDvGKH0nHlsn5EMzklcYLNXu8/63OlfSe7WG7wp2n1.'
USERNAME=jan USER_GROUPS="audio,video" ENABLE_SSH=no
# What runs at the first start of the installed system
system_create_users >/dev/null 2>&1
phase() {
    rm -f /etc/.porteux-installer-firstboot-done; cp -p "$(find /tmp/target -name .porteux-installer-accounts)" /etc/
    sh "$(find /tmp/target -name rc.porteux-setup)"
}
extra() { find /etc -maxdepth 1 \( -name 'shadow*' -o -name 'passwd*' -o -name 'group*' -o -name 'gshadow*' -o -name 'subuid*' -o -name 'subgid*' \) | sed 's|/etc/||' | grep -vxE '(shadow|passwd|group|gshadow|subuid|subgid)-?' | LC_ALL=C sort | paste -sd' ' - || true; }
mkdir -p /etc/skel/.config; echo setting > /etc/skel/.config/file

echo "=== The power goes out in chpasswd ==="
echo "root:${LEFT}" > /tmp/pw
if command -v strace >/dev/null; then
    strace -f -o /dev/null -e trace=rename,renameat,renameat2 -e inject=rename,renameat,renameat2:error=EIO:signal=SIGKILL chpasswd -e < /tmp/pw >/dev/null 2>&1 || true
else
    printf '#include <signal.h>\n#include <unistd.h>\nint rename(const char *a, const char *b) { kill(getpid(), SIGKILL); return -1; }\n' > /tmp/cut.c
    gcc -shared -fPIC -o /tmp/cut.so /tmp/cut.c
    LD_PRELOAD=/tmp/cut.so chpasswd -e < /tmp/pw >/dev/null 2>&1 || true
fi
echo "  left behind: $(extra)"
# Newer ones make shadow- the same way first, so what is left can be the old file
check "a copy of the file with the hashes is left, so this can tell" yes "$(for f in $(extra); do if grep -q '^root:' "/etc/${f}" 2>/dev/null; then echo yes; fi; done | head -1)"
# A lock with the number of a process that lives after the restart as well
echo 1 > /etc/passwd.lock; ln -f /etc/passwd.lock /etc/passwd.1
check "with the lock useradd refuses to work" no "$(useradd nobody2 >/dev/null 2>&1 && echo yes || echo no)"
phase
check "the account is made" "jan ok" "$(id -un "$(id -u jan)") $([[ -d /home/jan ]] && echo ok)"
check "the copy and the lock are gone" "" "$(extra)"
echo "=== …and between /etc/passwd and the rest of useradd ==="
gid=$(id -g jan)
for f in group gshadow; do if [[ -f /etc/${f} ]]; then sed '/^jan:/d; s/,jan$//; s/:jan$/:/' "/etc/${f}" > /tmp/x; cat /tmp/x > "/etc/${f}"; fi; done
sed '/^jan:/d' /etc/shadow > /tmp/x; cat /tmp/x > /etc/shadow; rm -rf /home/jan
phase
check "the group is there" "jan:${gid}" "$(getent group "${gid}" | cut -d: -f1,3)"
check "the other groups, too" "audio video" "$(id -nG jan | tr ' ' '\n' | grep -E '^(audio|video)$' | sort | paste -sd' ' -)"
check "the home directory, his own, with the settings" "jan:jan setting jan" "$(stat -c '%U:%G' /home/jan) $(cat /home/jan/.config/file) $(stat -c %U /home/jan/.config/file)"
check "the password" "${USER_PASSWORD_HASH}" "$(sed -n 's/^jan:\([^:]*\):.*/\1/p' /etc/shadow)"
check "nothing else is left" "" "$(extra)"
check "the password of root" "${ROOT_PASSWORD_HASH}" "$(sed -n 's/^root:\([^:]*\):.*/\1/p' /etc/shadow)"
check "the hashes are nowhere but in shadow (porteux#4)" "/etc/shadow /etc/shadow-" "$(grep -rlF -e '$6$testjan' -e '$6$testroot' /etc /var/log 2>/dev/null | LC_ALL=C sort | paste -sd' ' -)"
if [[ ${BAD} -eq 0 ]]; then echo "ALL PASSED"; else tail -15 "${LOG_FILE}"; echo "FAILED"; exit 1; fi
