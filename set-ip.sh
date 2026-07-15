#!/bin/bash
#
# set-ip.sh — dual-IP policy routing, self-healing
#
# Run it once (bash set-ip.sh). It will:
#   1. Read live IP/gateway/subnet from each interface (renews DHCP if
#      there's no lease) and build policy routing — same as before.
#   2. Install itself to /usr/local/bin and set up a systemd watchdog
#      timer that re-checks every 15s and silently re-applies ONLY if
#      the rules/routes were wiped (lease renew, link flap, networkd
#      reload) or the IP changed. New IP replaces the old one
#      automatically.
#   3. Set the sysctls that stop ARP-flux / rp_filter drops when both
#      IPs are on the same subnet.
#
# So after the first run you never have to run it manually again —
# but running it manually is always safe and forces a fresh re-apply.
#
set -uo pipefail

# interface:table  (add more pairs if you add interfaces)
INTERFACES=("eth0:100" "eth1:101")
MAX_WAIT=20
SCRIPT_PATH="/usr/local/bin/set-ip.sh"
MODE="${1:-apply}"

log() { echo "[set-ip] $*"; }

get_ip()     { ip -4 addr show "$1" 2>/dev/null | grep -oP 'inet \K[\d.]+' | head -1; }
get_subnet() { ip -4 addr show "$1" 2>/dev/null | grep -oP 'inet \K[\d.]+/\d+' | head -1; }

get_gw() {
    local iface="$1" ip="$2" gw
    gw=$(ip route show default dev "$iface" 2>/dev/null | grep -oP 'via \K[\d.]+' | head -1)
    # fallback: our own table from a previous run
    [ -z "$gw" ] && gw=$(ip route show table all 2>/dev/null \
                         | grep "dev $iface" | grep -oP 'default via \K[\d.]+' | head -1)
    # fallback: networkd journal
    if [ -z "$gw" ] && [ -n "$ip" ]; then
        gw=$(journalctl -u systemd-networkd --no-pager 2>/dev/null \
             | grep "$iface: DHCPv4 address $ip" | tail -1 \
             | grep -oP 'gateway \K[\d.]+')
    fi
    echo "$gw"
}

# Apply routing for one interface. Idempotent: in check mode it touches
# nothing unless the rule/route actually drifted (so no micro-outages).
apply_iface() {
    local iface="$1" table="$2" force="${3:-0}"

    ip link show "$iface" >/dev/null 2>&1 || { log "$iface not present, skipping"; return 1; }

    local ip_addr
    ip_addr=$(get_ip "$iface")

    # No lease -> renew via networkctl. NO link down/up: bouncing the
    # link is what wipes routes and drops sessions.
    if [ -z "$ip_addr" ]; then
        command -v networkctl >/dev/null 2>&1 && networkctl renew "$iface" 2>/dev/null || true
        for _ in $(seq 1 "$MAX_WAIT"); do
            ip_addr=$(get_ip "$iface")
            [ -n "$ip_addr" ] && break
            sleep 1
        done
        [ -z "$ip_addr" ] && { log "ERROR: $iface got no IP"; return 1; }
    fi

    local subnet gw
    subnet=$(get_subnet "$iface")
    gw=$(get_gw "$iface" "$ip_addr")
    [ -z "$gw" ] && { log "ERROR: $iface ($ip_addr) has no gateway yet"; return 1; }

    # Drift check: correct rule for the CURRENT ip + correct default route?
    local have_rule have_def
    have_rule=$(ip rule show | grep -c "from $ip_addr lookup $table" || true)
    have_def=$(ip route show table "$table" 2>/dev/null | grep -c "default via $gw dev $iface" || true)
    if [ "$force" = "0" ] && [ "$have_rule" -ge 1 ] && [ "$have_def" -ge 1 ]; then
        return 0   # everything already in place — do nothing
    fi

    # Rebuild: clearing ALL rules pointing at this table also removes
    # rules for any OLD ip, so a new ip cleanly replaces the previous one.
    while ip rule del table "$table" 2>/dev/null; do :; done
    ip route flush table "$table" 2>/dev/null || true

    ip route replace "$subnet" dev "$iface" src "$ip_addr" scope link table "$table"
    ip route replace default via "$gw" dev "$iface" src "$ip_addr" table "$table"
    ip rule add from "$ip_addr" table "$table" priority "$((10000 + table))"
    ip route flush cache

    log "$iface -> IP=$ip_addr GW=$gw subnet=$subnet table=$table (re)applied"
}

apply_all() {
    local force="${1:-0}"
    for pair in "${INTERFACES[@]}"; do
        apply_iface "${pair%%:*}" "${pair##*:}" "$force"
    done
}

install_persistence() {
    # --- sysctls: stop ARP flux + strict-rp_filter drops on multihomed box
    cat > /etc/sysctl.d/99-multihome.conf <<'EOF'
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
EOF
    sysctl -p /etc/sysctl.d/99-multihome.conf >/dev/null 2>&1

    # --- put the script at a fixed path
    if [ "$(readlink -f "$0")" != "$SCRIPT_PATH" ]; then
        cp -f "$0" "$SCRIPT_PATH"
        chmod +x "$SCRIPT_PATH"
    fi

    # --- watchdog: every 15s, fix only if something got wiped
    cat > /etc/systemd/system/set-ip.service <<EOF
[Unit]
Description=Re-apply dual-IP policy routing if drifted
After=network.target

[Service]
Type=oneshot
ExecStart=$SCRIPT_PATH check
EOF

    cat > /etc/systemd/system/set-ip.timer <<'EOF'
[Unit]
Description=Watchdog timer for dual-IP policy routing

[Timer]
OnBootSec=20
OnUnitActiveSec=15
AccuracySec=5

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now set-ip.timer >/dev/null 2>&1

    # --- bonus: instant reaction to DHCP renew if networkd-dispatcher exists
    if [ -d /etc/networkd-dispatcher/routable.d ]; then
        cat > /etc/networkd-dispatcher/routable.d/50-set-ip <<EOF
#!/bin/bash
$SCRIPT_PATH check
EOF
        chmod +x /etc/networkd-dispatcher/routable.d/50-set-ip
    fi

    log "persistence installed: watchdog timer (15s) + sysctls"
}

case "$MODE" in
    check)      # called by the timer — silent unless it fixes something
        apply_all 0
        ;;
    apply|"")   # manual run — force fresh re-apply + (re)install watchdog
        apply_all 1
        install_persistence
        log "done. test with: ping -I <IP> 8.8.8.8 -c2"
        ;;
    *)
        echo "usage: $0 [apply|check]"
        exit 1
        ;;
esac
