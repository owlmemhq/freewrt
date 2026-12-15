#!/usr/bin/env bats
# OpenVPN multi-server: the server list belongs to the provider (provider_ovpn returns the full config,
# multiple remotes and timeouts included); the core only strips shape-changing/script directives, adds its own, and installs WAN bypass routes per server.
# The exitsel backups cases belong to work package C (updated by C after the move to provider_regions).

V=files/etc/init.d/freewrt-vpn
S=files/usr/sbin/freewrt-exitsel

rows() {
    printf '%s\n' \
        'node CN 10.99.0.53 cn1 45 0' \
        'node CN 10.99.0.1 cn2 60 0' \
        'node CN 10.99.0.9 cn3 30 0' \
        'node CN 10.99.0.8 cn4 25 50' \
        'node JP 10.99.0.5 jp5 20 0' \
        'residential CN 10.99.1.5 - 10 0'
}

# ── freewrt-exitsel: same-region backup servers ─────────────────────

@test "backups: same-region nodes, top 2 by latency (excluding primary, home connections, high loss), cluster hostname appended last" {
    run sh -c "$(declare -f rows); rows | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_backups cn2.example.com'"
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'cn3.example.com\ncn1.example.com\ncn.example.com')" ]
}

@test "backups: when primary is the cluster hostname, it is not repeated" {
    run sh -c "$(declare -f rows); rows | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_backups cn.example.com'"
    [ "$output" = "$(printf 'cn3.example.com\ncn1.example.com')" ]
}

@test "backups: no candidates (mesh down / empty directory) -> cluster hostname only" {
    run sh -c "printf '' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_backups jp3.example.com'"
    [ "$output" = "jp.example.com" ]
}

@test "backups: UK nodes match on GB; the cluster hostname stays uk" {
    run sh -c "printf 'node GB 10.99.0.20 uk2 80 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_backups uk1.example.com'"
    [ "$output" = "$(printf 'uk2.example.com\nuk.example.com')" ]
}

@test "backups subcommand reads the candidate snapshot tick wrote; without a snapshot it still returns the cluster hostname" {
    r="$BATS_TEST_TMPDIR/run"; mkdir -p "$r"
    run env FREEWRT_EXITSEL_RUN="$r" sh $S backups cn2.example.com
    [ "$output" = "cn.example.com" ]
    rows > "$r/candidates"
    run env FREEWRT_EXITSEL_RUN="$r" sh $S backups cn2.example.com
    [ "$output" = "$(printf 'cn3.example.com\ncn1.example.com\ncn.example.com')" ]
}

@test "cmd_tick writes the filtered candidates to \$RUN/candidates every round (for backups)" {
    body=$(awk '/^cmd_tick\(\) \{/{f=1} f{print} f&&/^}/{exit}' $S | grep -v '^\s*#')
    grep -q 'printf .*"\$cands" > "\$RUN/candidates"' <<<"$body"
}

# ── freewrt-vpn: provider config rendering, remote extraction, bypass routes ──

stub_provider() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/provider" <<'STUB'
#!/bin/sh
case "$1" in
    provider_ready) exit 0 ;;
    provider_ovpn) [ "$PROVIDER_MODE" = fail ] && exit 1; cp "$PROVIDER_CONF" "$2" ;;
esac
exit 0
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/provider"
}

render() {  # $1 = config directory
    run env FREEWRT_VPN_MOCK=1 FREEWRT_CONFIG_DIR="$1" FREEWRT_PROVIDER_BIN="$BATS_TEST_TMPDIR/bin/provider" \
        PROVIDER_CONF="$1/provider.ovpn" PROVIDER_MODE="${PROVIDER_MODE:-ok}" \
        sh -c "logger() { :; }; . $V; render_ovpn_conf"
}

@test "render_ovpn_conf: strips provider directives that reshape the tunnel or run scripts, adds the core's own; remotes and ciphers kept" {
    c="$BATS_TEST_TMPDIR/cfg"; mkdir -p "$c"
    stub_provider
    cat > "$c/provider.ovpn" <<'EOF'
client
dev tun
route-noexec
script-security 1
up /bin/true
down /bin/true
route-up /bin/true
redirect-gateway def1
remote vpn1.example.com 1194 udp
remote 203.0.113.7 1194 tcp
remote vpn2.example.com 1194 udp
server-poll-timeout 10
data-ciphers AES-256-GCM:CHACHA20-POLY1305
auth-user-pass /etc/freewrt/manual.auth
<ca>
-----BEGIN CERTIFICATE-----
X
-----END CERTIFICATE-----
</ca>
EOF
    render "$c"
    [ "$status" -eq 0 ]
    f="$c/freewrt.ovpn"
    [ "$(grep -c '^dev ' "$f")" -eq 1 ]
    grep -qx 'dev tun0' "$f"
    grep -qx 'route-noexec' "$f"
    grep -qx 'route-nopull' "$f"
    grep -qx 'script-security 2' "$f"
    grep -qx 'route-up /usr/sbin/freewrt-ovpn-route-up' "$f"
    grep -qx 'pull-filter ignore "ifconfig-ipv6"' "$f"
    grep -qx 'pull-filter ignore "route-ipv6"' "$f"
    grep -qx 'pull-filter ignore "tun-ipv6"' "$f"
    ! grep -q '^up ' "$f" || false
    ! grep -q '^down ' "$f" || false
    ! grep -q '^redirect-gateway' "$f" || false
    ! grep -qx 'script-security 1' "$f" || false
    [ "$(grep '^remote ' "$f" | awk '{print $2}' | tr '\n' ' ')" = "vpn1.example.com 203.0.113.7 vpn2.example.com " ]
    grep -qx 'server-poll-timeout 10' "$f"
    grep -qx 'data-ciphers AES-256-GCM:CHACHA20-POLY1305' "$f"
    grep -q 'BEGIN CERTIFICATE' "$f"
}

@test "render_ovpn_conf: provider_ovpn fails -> returns 1, old config untouched" {
    c="$BATS_TEST_TMPDIR/cfg"; mkdir -p "$c"
    stub_provider
    echo sentinel > "$c/freewrt.ovpn"
    PROVIDER_MODE=fail render "$c"
    [ "$status" -eq 1 ]
    [ "$(cat "$c/freewrt.ovpn")" = sentinel ]
}

@test "render_ovpn_conf: provider config without remote -> returns 1" {
    c="$BATS_TEST_TMPDIR/cfg"; mkdir -p "$c"
    stub_provider
    printf 'client\ndev tun\n' > "$c/provider.ovpn"
    render "$c"
    [ "$status" -eq 1 ]
}

@test "ovpn_conf_remotes: lists the config's servers in order, deduplicated; IPv6 literals do not count" {
    c="$BATS_TEST_TMPDIR/cfg"; mkdir -p "$c"
    cat > "$c/freewrt.ovpn" <<'EOF'
remote vpn1.example.com 1194 udp
remote 2402:4e00:1::2 1194 udp6
remote vpn2.example.com 1194 udp
remote vpn1.example.com 1194 tcp
EOF
    run env FREEWRT_VPN_MOCK=1 FREEWRT_CONFIG_DIR="$c" sh -c ". $V; ovpn_conf_remotes"
    [ "$output" = "$(printf 'vpn1.example.com\nvpn2.example.com')" ]
}

@test "ovpn_bypass_routes: every server gets a /32 bypass via WAN; literal IPs skip nslookup" {
    b="$BATS_TEST_TMPDIR/bin"; mkdir -p "$b"
    cat > "$b/nslookup" <<'STUB'
#!/bin/sh
echo "$1" >> "$T/ns.calls"
echo "Server: 127.0.0.1"; echo "Address: 127.0.0.1:53"; echo
case "$1" in
    vpn1.example.com) echo "Name: $1"; echo "Address: 1.1.1.1" ;;
    vpn2.example.com) echo "Name: $1"; echo "Address: 1.1.1.2"; echo "Address: 2402::1" ;;
esac
STUB
    printf '#!/bin/sh\necho "$*" >> "$T/ip.calls"\n' > "$b/ip"
    chmod +x "$b"/*
    run env FREEWRT_VPN_MOCK=1 T="$BATS_TEST_TMPDIR" PATH="$b:$PATH" \
        sh -c "logger() { :; }; . $V; ovpn_bypass_routes 192.168.1.1 wan vpn1.example.com 203.0.113.7 vpn2.example.com"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/ns.calls" | tr '\n' ' ')" = "vpn1.example.com vpn2.example.com " ]
    [ "$(sort "$BATS_TEST_TMPDIR/ip.calls")" = "$(printf '%s\n' \
        'route replace 1.1.1.1/32 via 192.168.1.1 dev wan' \
        'route replace 1.1.1.2/32 via 192.168.1.1 dev wan' \
        'route replace 203.0.113.7/32 via 192.168.1.1 dev wan')" ]
}

@test "start_service takes bypass routes from every remote in the just-generated config (no recomputed list, so two runs cannot differ and miss one)" {
    body=$(awk '/^start_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' $V | grep -v '^\s*#')
    grep -q 'ovpn_bypass_routes "$wan_gw" "$wan_dev" $(ovpn_conf_remotes)' <<<"$body"
}

@test "IPv6 stays out of the tunnel: three pull-filters present, route-nopull present, nothing in the firmware installs v6 routes on tun0" {
    grep -qx 'route-nopull' $V
    grep -qx 'pull-filter ignore "ifconfig-ipv6"' $V
    grep -qx 'pull-filter ignore "route-ipv6"' $V
    grep -qx 'pull-filter ignore "tun-ipv6"' $V
    ! grep -rnE 'ip -6 route (add|replace)|ip -6 rule add|::/[01] dev' files/usr/sbin files/etc/init.d || false
}
