#!/bin/sh
# Keep verified VPN exits available without exposing direct WAN.
set -eu

BASE=/etc/happvpn
LOCK=/tmp/happ-sing-failover.lock
FAILURES=/tmp/happ-sing-failures
STATE=/tmp/happ-sing-state

# routerctl.py is testing or switching servers: a restart from here would break its tests.
[ -z "$(find /tmp/happ-busy -mmin -4 2>/dev/null)" ] || exit 0

# router-event.sh keeps $STATE and drops repeats, so every caller shares one state.
record_state() {
    "$BASE/router-event.sh" "$1" "${2:-}"
}

if ! mkdir "$LOCK" 2>/dev/null; then
    old_pid=$(cat "$LOCK/pid" 2>/dev/null || true)
    case "$old_pid" in
        ''|*[!0-9]*) ;;
        *) kill -0 "$old_pid" 2>/dev/null && exit 0 ;;
    esac
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT HUP INT TERM

[ "$(cat "$BASE/mode" 2>/dev/null || true)" = vpn ] || exit 0
[ "$(cat "$BASE/selection-mode" 2>/dev/null || true)" = auto ] || exit 0
# While the boot script is still starting sing-box, a check here only logs a false vpn-unavailable.
[ -n "${HAPP_FROM_BOOT:-}" ] || ! ps | grep -q '[h]app-sing-delayed-start' || exit 0
if ! ifstatus wan 2>/dev/null | grep -q '"up": true'; then
    record_state wan-down
    exit 0
fi
case "$(cat "$STATE" 2>/dev/null || true)" in
    ''|wan-down) record_state wan-ready ;;
esac

healthy() {
    result=$(/usr/bin/lua5.3 "$BASE/node-helper.lua" check-ms 1080 2>/dev/null) || return 1
    measured_ms=$(printf '%s' "$result" | awk -F '\t' 'NF == 2 { print $2 }')
    case "$measured_ms" in ''|*[!0-9]*) return 1 ;; esac
    measured_tag=${1:-$(cat "$BASE/active-outbound" 2>/dev/null || true)}
    case "$measured_tag" in auto|hy2-[a-z0-9-]*|ss-[a-z0-9-]*) ;; *) return 1 ;; esac
    mkdir -p /tmp/happvpn
    grep -v "^${measured_tag}$(printf '\t')" /tmp/happvpn/hy2-latency.tsv 2>/dev/null > /tmp/happvpn/hy2-latency.tsv.new || true
    printf '%s\t%s\t%s\n' "$measured_tag" "$measured_ms" "$(date +%s)" >> /tmp/happvpn/hy2-latency.tsv.new
    mv /tmp/happvpn/hy2-latency.tsv.new /tmp/happvpn/hy2-latency.tsv
    return 0
}

wait_ready() {
    attempt=0
    while [ "$attempt" -lt 90 ]; do
        if netstat -lnt 2>/dev/null | grep -q ':1080 ' &&
           netstat -lnt 2>/dev/null | grep -q ':12345 '; then
            return 0
        fi
        sleep 2
        attempt=$((attempt + 1))
    done
    return 1
}

if ! netstat -lnt 2>/dev/null | grep -q ':1080 ' ||
   ! netstat -lnt 2>/dev/null | grep -q ':12345 '; then
    if ! ps | grep -q '[s]ing-box run -c'; then
        record_state vpn-start
        /etc/init.d/happ-sing start || record_state vpn-start-failed
    else
        record_state vpn-unavailable
    fi
    exit 0
fi

if healthy; then rm -f "$FAILURES"; record_state vpn-recovered; exit 0; fi
sleep 5
if healthy; then rm -f "$FAILURES"; record_state vpn-recovered; exit 0; fi
# The line itself is down: every server would fail, and trying them all costs ~12 min of restarts.
if ! /usr/bin/lua5.3 "$BASE/node-helper.lua" line 2>/dev/null; then
    record_state line-down
    exit 0
fi
record_state vpn-probe-failed

failures=$(cat "$FAILURES" 2>/dev/null || echo 0)
case "$failures" in ''|*[!0-9]*) failures=0 ;; esac
failures=$((failures + 1))
printf '%s\n' "$failures" > "$FAILURES"
current=$(cat "$BASE/active-outbound" 2>/dev/null || true)
# The urltest group moves off a dead server itself (30 s checks); give it 3 minutes first.
threshold=2
[ "$current" = auto ] && threshold=3
[ "$failures" -ge "$threshold" ] || exit 0
rm -f "$FAILURES"

priority=$(cat "$BASE/hy2-priority" 2>/dev/null || printf '%s\n' hy2-hey-0 hy2-hey-1)
# On a single server, try the whole group first; if the group itself failed, go one by one.
[ -s "$BASE/hy2-profiles/auto.json" ] && priority="auto $priority"
for next in $priority; do
    case "$next" in auto|hy2-[a-z0-9-]*|ss-[a-z0-9-]*) ;; *) continue ;; esac
    [ "$next" = "$current" ] && continue
    profile="$BASE/hy2-profiles/$next.json"
    [ -s "$profile" ] || continue
    /usr/bin/lua5.3 "$BASE/node-helper.lua" line 2>/dev/null || break
    cp "$profile" "$BASE/sing-box.json.new"
    chmod 600 "$BASE/sing-box.json.new"
    mv "$BASE/sing-box.json.new" "$BASE/sing-box.json"
    /etc/init.d/happ-sing restart
    if wait_ready && healthy "$next"; then
        printf '%s' "$next" > "$BASE/active-outbound"
        record_state vpn-switched "$next"
        logger -t happvpn "VPN profile $current failed; switched to $next"
        exit 0
    fi
done

if [ -n "$current" ] && [ -s "$BASE/hy2-profiles/$current.json" ]; then
    cp "$BASE/hy2-profiles/$current.json" "$BASE/sing-box.json"
    /etc/init.d/happ-sing restart
    wait_ready || true
fi
logger -t happvpn 'All saved VPN exits failed; VPN guard remains enabled'
record_state vpn-all-failed
exit 1
