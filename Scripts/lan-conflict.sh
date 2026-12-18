#!/bin/sh
# The customer's modem may use this router's own range (192.168.1.x); then nothing is routed.
# Move the LAN to the other address. Clients reconnect by themselves and get a new lease.
# Usage: lan-conflict.sh [WAN_IP/PREFIX]   (default: the live WAN address)
set -e  # no -u: network.sh reads unset variables

. /lib/functions/network.sh
network_flush_cache
wan=${1:-}
lan=
[ -n "$wan" ] || network_get_subnet wan wan || exit 0
network_get_subnet lan lan || exit 0

# Two ranges overlap when they are equal under the shorter prefix.
prefix=${wan#*/}
[ "${lan#*/}" -ge "$prefix" ] || prefix=${lan#*/}
range() { /bin/ipcalc.sh "${1%/*}/$prefix" | sed -n 's/^NETWORK=//p'; }
[ "$(range "$wan")" = "$(range "$lan")" ] || exit 0

# A modem cannot be in both ranges at once, so swapping always ends the conflict.
new=10.77.77.1
[ "${lan%/*}" = "$new" ] && new=192.168.1.1
uci set network.lan.ipaddr="$new"
uci commit network
/etc/happvpn/router-event.sh lan-moved "$new"
/etc/init.d/network restart
sleep 5
/etc/init.d/dnsmasq restart
