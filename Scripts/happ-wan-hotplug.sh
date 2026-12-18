#!/bin/sh
# Installed as /etc/hotplug.d/iface/95-happvpn. When WAN comes up (cable re-plugged or a
# different modem), check the VPN at once and fail over without waiting for cron.
[ "$ACTION" = ifup ] && [ "$INTERFACE" = wan ] || exit 0
/etc/happvpn/lan-conflict.sh >/dev/null 2>&1 &
[ "$(cat /etc/happvpn/mode 2>/dev/null)" = vpn ] || exit 0
[ -s /etc/happvpn/sing-box.json ] || exit 0
(
    sleep 5
    /etc/happvpn/router-event.sh wan-ready
    # No restart: sing-box redials over the new link by itself, and a restart costs ~2 min of
    # paging its binary from flash. Only check now; one failed check switches to a backup.
    printf '1\n' > /tmp/happ-sing-failures
    /etc/happvpn/happ-sing-failover.sh
) >/dev/null 2>&1 &
exit 0
