#!/bin/sh
# Let OpenWrt finish Wi-Fi, DHCP and SSH startup before starting the VPN.
sleep 45
[ "$(cat /etc/happvpn/mode 2>/dev/null)" = vpn ] || exit 0
/etc/happvpn/router-event.sh boot
if [ ! -s /etc/happvpn/sing-box.json ]; then
    /etc/happvpn/router-event.sh profile-missing
    exit 1
fi

waiting=0
until ifstatus wan 2>/dev/null | grep -q '"up": true'; do
    if [ "$waiting" -eq 0 ]; then
        /etc/happvpn/router-event.sh wan-wait
        waiting=1
    fi
    [ "$(cat /etc/happvpn/mode 2>/dev/null)" = vpn ] || exit 0
    sleep 10
done

/etc/happvpn/router-event.sh wan-ready
/etc/happvpn/router-event.sh vpn-start
if ! /etc/init.d/happ-sing start; then
    /etc/happvpn/router-event.sh vpn-start-failed
    exit 1
fi

attempt=0
while [ "$attempt" -lt 90 ]; do
    if netstat -lnt 2>/dev/null | grep -q ':1080 ' &&
       netstat -lnt 2>/dev/null | grep -q ':12345 '; then
        probe=0
        while [ "$probe" -lt 3 ]; do
            if /usr/bin/lua5.3 /etc/happvpn/node-helper.lua check 1080 >/dev/null 2>&1; then
                /etc/happvpn/router-event.sh vpn-ready
                exit 0
            fi
            sleep 5
            probe=$((probe + 1))
        done
        /etc/happvpn/router-event.sh vpn-probe-failed
        # Three failed boot probes already establish a failed active exit.
        # Let the shared failover script try saved alternatives immediately.
        printf '1\n' > /tmp/happ-sing-failures
        HAPP_FROM_BOOT=1 /etc/happvpn/happ-sing-failover.sh || true
        exit 1
    fi
    sleep 2
    attempt=$((attempt + 1))
done
/etc/happvpn/router-event.sh vpn-start-timeout
exit 1
