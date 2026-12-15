#!/usr/bin/env bats
# Field case: after OpenVPN reconnected by itself (ping-restart), the 0.0.0.0/1 and 128.0.0.0/1 dev tun0 routes
# freewrt-vpn installed were gone and nobody restored them — the LAN silently went direct. Watchdog machines recovered via the watchdog; with it off, the breakage was permanent.
# Fix: OpenVPN calls the route-up hook on every (re)connect, and the hook ip-route-replaces both routes (dev routes need no gateway; idempotent).

@test "client config: script-security 2 + route-up pointing at freewrt-ovpn-route-up" {
    grep -q '^script-security 2$' files/etc/init.d/freewrt-vpn
    grep -q '^route-up /usr/sbin/freewrt-ovpn-route-up$' files/etc/init.d/freewrt-vpn
}

@test "freewrt-ovpn-route-up: installs both /1 routes with ip route replace on the \$dev OpenVPN passes" {
    B="$BATS_TEST_TMPDIR/bin"; mkdir -p "$B"
    printf '#!/bin/sh\necho "ip $*" >> "%s/calls"\n' "$BATS_TEST_TMPDIR" > "$B/ip"
    printf '#!/bin/sh\n:\n' > "$B/logger"
    chmod +x "$B/ip" "$B/logger"
    run env PATH="$B:$PATH" dev=tun0 sh files/usr/sbin/freewrt-ovpn-route-up
    [ "$status" -eq 0 ]
    grep -qx 'ip route replace 0.0.0.0/1 dev tun0' "$BATS_TEST_TMPDIR/calls"
    grep -qx 'ip route replace 128.0.0.0/1 dev tun0' "$BATS_TEST_TMPDIR/calls"
}

@test "freewrt-ovpn-route-up: without \$dev, touches no routes and returns 0 (a hook failure must not disconnect OpenVPN)" {
    B="$BATS_TEST_TMPDIR/bin"; mkdir -p "$B"
    printf '#!/bin/sh\necho "ip $*" >> "%s/calls"\n' "$BATS_TEST_TMPDIR" > "$B/ip"
    printf '#!/bin/sh\n:\n' > "$B/logger"
    chmod +x "$B/ip" "$B/logger"
    run env -u dev PATH="$B:$PATH" sh files/usr/sbin/freewrt-ovpn-route-up
    [ "$status" -eq 0 ]
    [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

# Field case: after an OpenVPN restart, "Could not determine IPv4/IPv6 protocol" looped forever — dnsmasq's
# upstream was tunnel DNS only, so with the tunnel down the server hostname never resolved (deadlock). Remote
# hostnames in the config must always resolve via WAN-side DNS; literal IPs need no resolution and get no entry.
@test "dns_bypass_servers: builds WAN-DNS bypass entries from the generated config's remote hostnames; literal IPs skipped" {
    c="$BATS_TEST_TMPDIR/cfg"; mkdir -p "$c"
    cat > "$c/freewrt.ovpn" <<'EOF'
remote vpn1.example.com 1194 udp
remote 203.0.113.7 1194 tcp
remote vpn2.example.com 1194 udp
EOF
    run env FREEWRT_CONFIG_DIR="$c" /bin/sh -c '. files/etc/init.d/freewrt-vpn; dns_bypass_servers 192.0.2.53'
    [ "$output" = "/vpn1.example.com/192.0.2.53 /vpn2.example.com/192.0.2.53" ]
}
@test "freewrt-ovpn-route-up: no longer installs account rate limiting (provider business, via tick.d)" {
    ! grep -q 'freewrt-ratelimit' files/usr/sbin/freewrt-ovpn-route-up || false
}
@test "configure_dns: in tunnel mode, bypass exceptions are written into the dnsmasq server list (and join the change comparison)" {
    body=$(awk '/^configure_dns\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    grep -q 'servers="$upstream"' <<<"$body"
    grep -q '\[ "$upstream" != "$wan_dns" \] && servers="$(dns_bypass_servers "$wan_dns") $upstream"' <<<"$body"
    grep -q 'if \[ "$cur" != "$servers" \]' <<<"$body"
    grep -q 'for u in $servers; do' <<<"$body"
    grep -q 'echo "$upstream"' <<<"$body"
}
