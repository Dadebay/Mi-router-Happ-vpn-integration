#!/bin/sh
# Keep the router on a working VLESS profile without allowing direct client traffic.
set -u

BASE=/etc/happvpn
LOCK=/tmp/happ-sing-failover.lock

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

[ "$(cat "$BASE/mode" 2>/dev/null)" = vpn ] || exit 0
read -r uptime _ < /proc/uptime
[ "${uptime%%.*}" -ge 240 ] || exit 0
ifstatus wan 2>/dev/null | grep -q '"up": true' || exit 0

healthy() {
    /usr/bin/lua5.3 "$BASE/node-helper.lua" check 1080 >/dev/null 2>&1
}

healthy && exit 0
sleep 5
healthy && exit 0

current=$(cat "$BASE/active-vless" 2>/dev/null || true)
for next in 2 4 3 5 1; do
    [ "$next" = "$current" ] && continue
    profile="$BASE/vless-profiles/vless-$next.json"
    [ -s "$profile" ] || continue
    cp "$profile" "$BASE/sing-box.json.new" || continue
    chmod 600 "$BASE/sing-box.json.new"
    mv "$BASE/sing-box.json.new" "$BASE/sing-box.json" || continue
    /etc/init.d/happ-sing restart
    sleep 10
    if healthy; then
        printf '%s\n' "$next" > "$BASE/active-vless"
        logger -t happvpn "VLESS profile $current failed; switched to $next"
        exit 0
    fi
done

logger -t happvpn 'All saved VLESS profiles failed; VPN guard remains enabled'
exit 1
