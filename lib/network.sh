#!/usr/bin/env bash
# network.sh — Network checks
source "${LIB_DIR}/protection.sh"

# check_network — Verify network connectivity
check_network() {
    einfo "Checking network connectivity..."

    if has_network; then
        einfo "Network connectivity OK"
        return 0
    else
        eerror "No network connectivity"
        return 1
    fi
}

# sync_clock — Set the clock from the network, if that works at all
#
# Not through try: many networks let no NTP through, and a clock that is right anyway is no
# reason to ask, or to stop with --non-interactive. A wrong one shows at the download, where
# the certificates do not fit.
sync_clock() {
    local -a cmd limit=()
    if pgrep -x chronyd &>/dev/null || pgrep -x ntpd &>/dev/null; then
        einfo "NTP daemon already running, clock should be synced"
        return 0
    elif command -v ntpdate &>/dev/null; then
        cmd=(ntpdate -u pool.ntp.org)    # -u: not from port 123, that is blocked more often
    elif command -v sntp &>/dev/null; then
        cmd=(sntp -sS pool.ntp.org)
    elif command -v chronyd &>/dev/null; then
        cmd=(chronyd -q 'pool pool.ntp.org iburst')
    elif command -v ntpd &>/dev/null; then
        cmd=(ntpd -gq)
    else
        ewarn "No time-sync tool found. The clock says $(date). If that is wrong, set it (date -s ...): HTTPS does not work with a wrong clock"
        return 0
    fi
    einfo "Setting the clock from the network..."
    # chronyd and ntpd wait for a server as long as it takes
    if command -v timeout &>/dev/null; then limit=(timeout "${CLOCK_TIMEOUT:-30}"); fi
    if "${limit[@]}" "${cmd[@]}" >> "${LOG_FILE}" 2>&1; then
        einfo "Clock set: $(date)"
    else
        ewarn "The clock could not be set from the network. It says $(date). If that is wrong, set it (date -s ...): HTTPS does not work with a wrong clock"
    fi
}
