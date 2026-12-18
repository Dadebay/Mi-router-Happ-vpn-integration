#!/bin/sh
# Every 5 min: time each saved server through its own local SOCKS port in the live sing-box
# (inbound "probe:<tag>" -> that server only). The VPN route and exit IP are never touched.
set -u

BASE=/etc/happvpn
OUT=/tmp/happvpn/hy2-latency.tsv
# Own name: happ-sing-failover.sh writes $OUT.new every minute and would wipe this scan.
NEW=$OUT.scan
LOCK=/tmp/happ-probe-latency.lock

[ "$(cat "$BASE/mode" 2>/dev/null || true)" = vpn ] || exit 0
[ -z "$(find /tmp/happ-busy -mmin -4 2>/dev/null)" ] || exit 0
mkdir "$LOCK" 2>/dev/null || exit 0
trap 'rm -rf "$LOCK" "$NEW" /tmp/happ-latency.out /tmp/happ-latency.measured /tmp/happ-latency.line-down' EXIT HUP INT TERM
mkdir -p /tmp/happvpn

now=$(date +%s)
: > "$NEW"
: > /tmp/happ-latency.measured
tr '{' '\n' < "$BASE/sing-box.json" |
    sed -n 's/^"type":"socks","tag":"probe:\([a-z0-9-]*\)","listen":"127.0.0.1","listen_port":\([0-9]*\)}.*/\1 \2/p' |
    while read -r tag port; do
        netstat -lnt 2>/dev/null | grep -q ":$port " || continue
        # cap a dead server at 12 s (no `timeout` in this busybox)
        /usr/bin/lua5.3 "$BASE/node-helper.lua" check-ms "$port" > /tmp/happ-latency.out 2>/dev/null &
        pid=$!
        i=0
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 12 ]; do sleep 1; i=$((i + 1)); done
        kill "$pid" 2>/dev/null
        ms=$(awk -F '\t' 'NF == 2 { print $2 }' /tmp/happ-latency.out)
        case "$ms" in ''|*[!0-9]*)
            # No answer because the line itself is down: stop, the servers are not to blame.
            /usr/bin/lua5.3 "$BASE/node-helper.lua" line 2>/dev/null || { : > /tmp/happ-latency.line-down; break; }
            continue ;;
        esac
        printf '%s\n' "$tag" >> /tmp/happ-latency.measured
        printf '%s\t%s\t%s\n' "$tag" "$ms" "$now" >> "$NEW"
    done

# No probe ports yet (profiles from an older version): keep the old file as it is.
grep -q 'tag":"probe:' "$BASE/sing-box.json" 2>/dev/null || exit 0
# Keep the last good time of a server that failed this scan: one short line drop must not empty
# the app's list. routerctl.py status ignores entries older than 30 min, so a dead one still goes.
# A scan cut off by a line drop says nothing about the others: their age stands still (age > 0).
age=0
last=$(awk -F '\t' '$1 == "scan" { print $2 }' "$OUT" 2>/dev/null)
if [ -e /tmp/happ-latency.line-down ]; then age=$((now - ${last:-$now})); fi
# FILENAME, not NR == FNR: that breaks when the first file is empty (nothing answered).
awk -F '\t' -v OFS='\t' -v age="$age" 'FILENAME == ARGV[1] { measured[$1] = 1; next } !($1 in measured) && $1 != "scan" { $3 += age; print }' /tmp/happ-latency.measured "$OUT" 2>/dev/null >> "$NEW"
# After a boot, "scan" appears only once a whole scan ran; until then the app shows the saved list.
if [ ! -e /tmp/happ-latency.line-down ] || [ -n "$last" ]; then printf 'scan\t%s\n' "$now" >> "$NEW"; fi
mv "$NEW" "$OUT"
