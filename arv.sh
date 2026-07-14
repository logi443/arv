#!/bin/bash
#
# set-ip.sh
# Renews DHCP on each interface, reads the live IP / gateway / subnet,
# and rebuilds policy-based routing so every source IP exits via its own
# interface. No hardcoded addresses — everything is read from live state.
#

set -uo pipefail

# interface:table  (add more pairs here if you add interfaces)
INTERFACES=("eth0:100" "eth1:101")
MAX_WAIT=20

log() { echo "[set-ip] $*"; }

get_ip()     { ip -4 addr show "$1" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1; }
get_subnet() { ip -4 addr show "$1" 2>/dev/null | grep -oP 'inet \K[\d.]+/\d+' | head -1; }

get_gw() {
    local iface="$1" ip="$2" gw
    gw=$(ip route show default dev "$iface" 2>/dev/null | grep -oP 'via \K[\d.]+' | head -1)
    if [ -z "$gw" ] && [ -n "$ip" ]; then
        gw=$(journalctl -u systemd-networkd --no-pager 2>/dev/null \
             | grep "$iface: DHCPv4 address $ip" | tail -1 \
             | grep -oP 'gateway \K[\d.]+')
    fi
    echo "$gw"
}

renew_dhcp() {
    local iface="$1"
    if command -v networkctl >/dev/null 2>&1; then
        networkctl renew "$iface" 2>/dev/null || true
    fi
    # bounce the link to force a fresh request if needed
    ip link set "$iface" down 2>/dev/null || true
    sleep 1
    ip link set "$iface" up 2>/dev/null || true
}

# --- main ---
for pair in "${INTERFACES[@]}"; do
    iface="${pair%%:*}"
    table="${pair##*:}"

    if ! ip link show "$iface" >/dev/null 2>&1; then
        log "$iface not present, skipping"
        continue
    fi

    log "renewing DHCP on $iface ..."
    renew_dhcp "$iface"

    # wait for an IP to appear
    ip=""
    for _ in $(seq 1 "$MAX_WAIT"); do
        ip=$(get_ip "$iface")
        [ -n "$ip" ] && break
        sleep 1
    done

    if [ -z "$ip" ]; then
        log "ERROR: $iface got no IP (Arvan may only lease to the original MAC)"
        continue
    fi

    subnet=$(get_subnet "$iface")
    gw=$(get_gw "$iface" "$ip")

    if [ -z "$gw" ]; then
        log "ERROR: $iface ($ip) has no gateway yet, skipping routing"
        continue
    fi

    # clear any stale rules/routes for this table and source
    while ip rule del table "$table" 2>/dev/null; do :; done
    ip route flush table "$table" 2>/dev/null || true

    # rebuild from live values
    ip route add "$subnet" dev "$iface" scope link table "$table" 2>/dev/null || true
    ip route add default via "$gw" dev "$iface" table "$table" 2>/dev/null || true
    ip rule add from "$ip" table "$table" 2>/dev/null || true

    log "$iface -> IP=$ip GW=$gw subnet=$subnet table=$table"
done

ip route flush cache
log "done. test with: ping -I <IP> 8.8.8.8 -c2"
