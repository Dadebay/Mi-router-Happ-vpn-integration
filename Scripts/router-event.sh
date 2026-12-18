#!/bin/sh
# Small, credential-free event history that survives a power cycle.
event=${1:-unknown}
case "$event" in
    boot|profile-missing|wan-wait|wan-down|wan-ready|vpn-start|vpn-start-failed|vpn-ready|vpn-start-timeout|vpn-unavailable|vpn-recovered|vpn-probe-failed|vpn-switched|vpn-all-failed|lan-moved|line-down) ;;
    *) exit 2 ;;
esac
# Shared with happ-sing-failover.sh: drop a repeat of the last event (e.g. wan-ready from
# both the hotplug hook and the failover check).
state=/tmp/happ-sing-state
[ "$(cat "$state" 2>/dev/null)" = "$event" ] && exit 0
printf '%s' "$event" > "$state"
detail=$(printf '%s' "${2:-}" | tr -c 'A-Za-z0-9._:-' '_' | cut -c 1-64)
uptime=$(cut -d . -f 1 /proc/uptime 2>/dev/null)
line="$(date -u +%Y-%m-%dT%H:%M:%SZ) uptime=${uptime:-0}s event=$event ${detail}"
logger -t happvpn "$line"

log=/etc/happvpn/events.log
free_kb=$(df -k /overlay 2>/dev/null | awk 'NR == 2 { print $4 }')
case "$free_kb" in ''|*[!0-9]*) exit 0 ;; esac
[ "$free_kb" -ge 512 ] || exit 0
umask 077
if [ -f "$log" ] && [ "$(wc -c < "$log")" -gt 65536 ]; then
    tail -n 200 "$log" > "$log.new" && mv "$log.new" "$log"
fi
printf '%s\n' "$line" >> "$log"
