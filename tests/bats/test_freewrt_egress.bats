#!/usr/bin/env bats
# freewrt-egress: main tunnel egress modes.
#   ovpn (default): LAN traffic meant for the tunnel goes via tun0 (OpenVPN);
#   mesh: the same traffic goes via et-mesh, out through an EasyTier exit node (--exit-nodes) — used when the
#         fastest exit is a home connection, or as fallback when OpenVPN is down. Egress only; split verdicts unchanged: the direct mark (0x200 -> table 100, priority 100) still wins.
# ip / nft are fakes on PATH recording calls; the real system is never touched.

setup() {
    export FREEWRT_EGRESS_RUN="$BATS_TEST_TMPDIR/run"
    export FREEWRT_EGRESS_NETDIR="$BATS_TEST_TMPDIR/net"
    mkdir -p "$FREEWRT_EGRESS_RUN" "$FREEWRT_EGRESS_NETDIR/et-mesh" "$BATS_TEST_TMPDIR/bin"
    export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
    for c in nft logger; do
        printf '#!/bin/sh\necho "%s $*" >> "%s"\n' "$c" "$CALLS" > "$BATS_TEST_TMPDIR/bin/$c"
        chmod +x "$BATS_TEST_TMPDIR/bin/$c"
    done
    # The fake ip must be a little smarter than the others: after routes_on installs the two main-table
    # fallbacks it verifies them with `ip route show` — a fake that only records calls would read empty
    # forever and drag every mesh test through 10 one-second retries into failure. So it maintains a
    # minimal "current main table" ($BATS_TEST_TMPDIR/maintable): `route replace` appends, `route show`
    # prints it, `route del` removes matching lines — enough, not a real routing table.
    : > "$BATS_TEST_TMPDIR/maintable"
    cat > "$BATS_TEST_TMPDIR/bin/ip" <<IPEOF
#!/bin/sh
echo "ip \$*" >> "$CALLS"
case "\$1 \$2" in
    "route replace")
        shift 2
        printf '%s\n' "\$*" >> "$BATS_TEST_TMPDIR/maintable"
        exit 0 ;;
    "route show")
        cat "$BATS_TEST_TMPDIR/maintable" 2>/dev/null
        exit 0 ;;
    "route del")
        shift 2
        grep -vxF "\$*" "$BATS_TEST_TMPDIR/maintable" > "$BATS_TEST_TMPDIR/maintable.new" 2>/dev/null
        mv -f "$BATS_TEST_TMPDIR/maintable.new" "$BATS_TEST_TMPDIR/maintable"
        exit 0 ;;
    "route flush") exit 0 ;;     # only reached when clearing the legacy table 101
    "rule del") exit 0 ;;        # same as above
esac
exit 0
IPEOF
    chmod +x "$BATS_TEST_TMPDIR/bin/ip"
    # uci: drive_split_tunnel reads split_mode / country; a controllable fake (outbound by default).
    cat > "$BATS_TEST_TMPDIR/bin/uci" <<UCIEOF
#!/bin/sh
echo "uci \$*" >> "$CALLS"
case "\$*" in
    *"freewrt.vpn.split_tunnel"*) printf '%s\n' "\${FREEWRT_TEST_SPLIT_TUNNEL:-1}" ;;
    *"freewrt.vpn.split_mode"*) printf '%s\n' "\${FREEWRT_TEST_SPLIT_MODE:-forward}" ;;
    *"freewrt.vpn.country"*)    printf '%s\n' "\${FREEWRT_TEST_UCI_COUNTRY:-cn}" ;;
    *"freewrt.vpn.region"*)     printf '%s\n' "\${FREEWRT_TEST_UCI_REGION-jp}" ;;
esac
exit 0
UCIEOF
    chmod +x "$BATS_TEST_TMPDIR/bin/uci"
    # Split script: records how it was called (enable/disable).
    printf '#!/bin/sh\necho "routing $*" >> "%s"\n' "$CALLS" > "$BATS_TEST_TMPDIR/bin/freewrt-vpn-routing"
    chmod +x "$BATS_TEST_TMPDIR/bin/freewrt-vpn-routing"
    export FREEWRT_ROUTING_BIN="$BATS_TEST_TMPDIR/bin/freewrt-vpn-routing"
    printf '#!/bin/sh\necho cn\n' > "$BATS_TEST_TMPDIR/bin/freewrt-country-ips"; chmod +x "$BATS_TEST_TMPDIR/bin/freewrt-country-ips"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

E=files/usr/sbin/freewrt-egress

# Design correction: this is not a new feature set, just OpenVPN swapped for mesh — tunnel fallback routes
# live in the **main table** (the same /1 pair as tun0), split routing stays with freewrt-vpn-routing's
# existing logic, and the old table 101 + iif br-lan scheme is gone (it bypassed mark 0x200 -> table 100 and sent domestic sites into the mesh too).
@test "egress mesh: tunnel fallback routes go into the main table pointing at et-mesh (same /1 pair as tun0); no table 101 / ip rule" {
    run sh "$E" mesh
    [ "$status" -eq 0 ]
    [ "$(cat "$FREEWRT_EGRESS_RUN/exit-mode")" = mesh ]
    grep -qx 'ip route replace 0.0.0.0/1 dev et-mesh' "$CALLS"
    grep -qx 'ip route replace 128.0.0.0/1 dev et-mesh' "$CALLS"
    # Table 101 / ip rule may appear only in the two legacy-cleanup commands; nothing may be installed into them.
    ! grep -q 'ip route replace .* table 101' "$CALLS" || false
    ! grep -q 'ip rule add' "$CALLS" || false
}

@test "egress mesh: after routes verify, split routing is driven exactly as on the OpenVPN path (outbound uses the locally detected country)" {
    run sh "$E" mesh
    [ "$status" -eq 0 ]
    body=$(awk '/^drive_split_tunnel\(\)/{f=1} f{print} f&&/^}/{exit}' "$E")
    grep -q '"\$ROUTING" enable "\$country" forward' <<<"$body"
    grep -q '"\$ROUTING" enable "\$country" reverse' <<<"$body"
    grep -q '/usr/sbin/freewrt-country-ips get-country' <<<"$body"
    # Order: routes installed and verified first, then split routing (matching freewrt-vpn's route-up sequence).
    mesh_body=$(awk '/^    mesh\)/{f=1} f{print} f&&/;;/{exit}' "$E")
    routes_line=$(grep -n 'if ! routes_on; then' <<<"$mesh_body" | cut -d: -f1)
    split_line=$(grep -n 'drive_split_tunnel' <<<"$mesh_body" | cut -d: -f1)
    [ "$routes_line" -lt "$split_line" ]
}

@test "egress: both paths clear the legacy ip rule 150 and table 101 once (left on every upgraded router)" {
    run sh "$E" mesh
    grep -qx 'ip rule del iif br-lan lookup 101 pri 150' "$CALLS"
    grep -qx 'ip route flush table 101' "$CALLS"
    : > "$CALLS"
    run sh "$E" ovpn
    grep -qx 'ip rule del iif br-lan lookup 101 pri 150' "$CALLS"
    grep -qx 'ip route flush table 101' "$CALLS"
}

@test "egress: never touches freewrt-vpn-routing's own split implementation (calls its enable only; never rewrites marking / table 100)" {
    body=$(cat "$E")
    ! grep -q 'fwmark 0x200' <<<"$body" || false
    ! grep -q 'table 100' <<<"$body" || false
    ! grep -q 'freewrt_domestic' <<<"$body" || false
}

@test "egress mesh: firewall allows LAN->mesh and return traffic, mesh egress NAT, MSS clamped to route MTU, all with marker comments" {
    run sh "$E" mesh
    grep -q 'nft insert rule inet fw4 forward iifname br-lan oifname et-mesh accept comment "freewrt-mesh-egress"' "$CALLS"
    grep -q 'nft insert rule inet fw4 forward iifname et-mesh oifname br-lan ct state established,related accept comment "freewrt-mesh-egress"' "$CALLS"
    grep -q 'nft insert rule inet fw4 srcnat oifname et-mesh masquerade comment "freewrt-mesh-egress"' "$CALLS"
    grep -q 'nft insert rule inet fw4 forward oifname et-mesh tcp flags syn tcp option maxseg size set rt mtu comment "freewrt-mesh-egress"' "$CALLS"
}

@test "egress mesh: without an et-mesh interface it refuses (exit 1, mode unchanged)" {
    rmdir "$FREEWRT_EGRESS_NETDIR/et-mesh"
    echo ovpn > "$FREEWRT_EGRESS_RUN/exit-mode"
    run sh "$E" mesh
    [ "$status" -eq 1 ]
    [ "$(cat "$FREEWRT_EGRESS_RUN/exit-mode")" = ovpn ]
    ! grep -q 'ip route replace' "$CALLS" || false
}

@test "egress ovpn: withdraws the et-mesh fallback routes (letting tun0's own pair take over), records mode ovpn, inserts no firewall rules" {
    run sh "$E" ovpn
    [ "$status" -eq 0 ]
    [ "$(cat "$FREEWRT_EGRESS_RUN/exit-mode")" = ovpn ]
    grep -qx 'ip route del 0.0.0.0/1 dev et-mesh' "$CALLS"
    grep -qx 'ip route del 128.0.0.0/1 dev et-mesh' "$CALLS"
    ! grep -q 'nft insert' "$CALLS" || false
}

@test "apply-fw: inserts nothing when mode is ovpn or unset; inserts in mesh mode" {
    run sh "$E" apply-fw
    ! grep -q 'nft insert' "$CALLS" || false
    echo mesh > "$FREEWRT_EGRESS_RUN/exit-mode"; : > "$CALLS"
    run sh "$E" apply-fw
    grep -q 'nft insert rule inet fw4 srcnat oifname et-mesh masquerade comment "freewrt-mesh-egress"' "$CALLS"
}

@test "both firewall-includes call freewrt-egress apply-fw after a firewall reload" {
    body=$(awk '/<< *.FWEOF/{f=1;next} /^FWEOF$/{f=0} f' files/usr/sbin/freewrt-vpn-routing)
    [ "$(grep -c '/usr/sbin/freewrt-egress apply-fw' <<<"$body")" -eq 2 ]
}

# ── routes_on must verify after installing; unverified means no split drive (never the "split installed, tunnel down" exposed state) ──
@test "egress mesh: when main-table fallback routes cannot be installed, split routing is not driven, mode unchanged, non-zero return" {
    # Make the fake ip's route replace pretend success without persisting, simulating the window routes_on
    # hits: interface directory present, kernel not yet able to route via it.
    cat > "$BATS_TEST_TMPDIR/bin/ip" <<'IPEOF'
#!/bin/sh
case "$1 $2" in
    "route replace") exit 0 ;;   # pretend success, persist nothing: simulates install failure
    "route show") exit 0 ;;      # verification always reads empty
esac
exit 0
IPEOF
    chmod +x "$BATS_TEST_TMPDIR/bin/ip"
    export FREEWRT_EGRESS_ROUTE_RETRIES=2  # do not really retry 10 times in tests
    export FREEWRT_EGRESS_ROUTE_SLEEP=0    # do not really wait in tests
    run sh "$E" mesh
    [ "$status" -eq 1 ]
    [ "$(cat "$FREEWRT_EGRESS_RUN/exit-mode" 2>/dev/null)" != "mesh" ]
    ! grep -q 'freewrt-vpn-routing' "$CALLS" || false
}

@test "routes_on: source-level check — set_mode comes after the routes_on verdict, not before" {
    body=$(awk '/^    mesh\)/{f=1} f{print} f&&/;;/{exit}' files/usr/sbin/freewrt-egress)
    grep -q 'if ! routes_on; then' <<<"$body"
    set_line=$(grep -n 'set_mode mesh' <<<"$body" | cut -d: -f1)
    check_line=$(grep -n 'if ! routes_on; then' <<<"$body" | cut -d: -f1)
    [ "$check_line" -lt "$set_line" ]
}

# Field case: in mesh mode, turning split off in the UI lasted two minutes before exitsel's fallback-route
# self-healing called freewrt-egress mesh, which enabled unconditionally and reinstalled split routing — split_tunnel=0 ignored.
@test "egress mesh: split_tunnel=0 (split off) -> calls disable, not enable; fallback routes still installed (everything via mesh)" {
    FREEWRT_TEST_SPLIT_TUNNEL=0 run sh "$E" mesh
    [ "$status" -eq 0 ]
    grep -qx 'routing disable' "$CALLS"
    ! grep -q 'routing enable' "$CALLS" || false
    grep -qx 'ip route replace 0.0.0.0/1 dev et-mesh' "$CALLS"
}
@test "egress mesh: split_tunnel=1 -> enable as before (inbound reverse / outbound forward)" {
    FREEWRT_TEST_SPLIT_TUNNEL=1 FREEWRT_TEST_SPLIT_MODE=reverse run sh "$E" mesh
    grep -qx 'routing enable jp reverse' "$CALLS"
    : > "$CALLS"
    FREEWRT_TEST_SPLIT_TUNNEL=1 FREEWRT_TEST_SPLIT_MODE=forward run sh "$E" mesh
    grep -qx 'routing enable cn forward' "$CALLS"
    ! grep -q 'routing disable' "$CALLS" || false
}

# ── Field incident: mesh default route carried the ISP resolver abroad ──
# Outbound direction, OpenVPN down, egress switched to mesh: dnsmasq's default upstream (the ISP resolver
# from resolv.conf.auto) was carried by 0/1+128/1 dev et-mesh to a foreign exit; ISP resolvers answer only
# their own customers, so everything timed out, dnsmasq stopped answering at its concurrency cap, auth
# hostnames stopped resolving, and OpenVPN could not return. While the default route is off the WAN, every nameserver needs a via-WAN /32 host route, installed before the default route moves.
seed_wan_default_and_resolv() {
    printf 'default via 192.168.1.1 dev eth0 proto dhcp metric 100\n' > "$BATS_TEST_TMPDIR/maintable"
    printf 'nameserver 203.0.113.53\nnameserver 203.0.113.54\n' > "$BATS_TEST_TMPDIR/resolv.conf.auto"
    export FREEWRT_EGRESS_RESOLV="$BATS_TEST_TMPDIR/resolv.conf.auto"
    export FREEWRT_EGRESS_RESOLV_LEGACY="$BATS_TEST_TMPDIR/no-such-resolv.conf.auto"
}

@test "egress mesh: adds a via-WAN host route for every resolv.conf.auto nameserver, before moving the default route" {
    seed_wan_default_and_resolv
    run sh "$E" mesh
    [ "$status" -eq 0 ]
    grep -qx 'ip route replace 203.0.113.53/32 via 192.168.1.1 dev eth0' "$CALLS"
    grep -qx 'ip route replace 203.0.113.54/32 via 192.168.1.1 dev eth0' "$CALLS"
    # Order: host routes must precede the mesh fallback routes; no window where the ISP resolver rides into the mesh.
    host_line=$(grep -n 'ip route replace 203.0.113.53/32' "$CALLS" | head -1 | cut -d: -f1)
    mesh_line=$(grep -n 'ip route replace 0.0.0.0/1 dev et-mesh' "$CALLS" | head -1 | cut -d: -f1)
    [ "$host_line" -lt "$mesh_line" ]
    # Record what was installed, so switch-back withdraws exactly that.
    grep -qx '203.0.113.53 192.168.1.1 eth0' "$FREEWRT_EGRESS_RUN/wan-dns-host-routes"
    grep -qx '203.0.113.54 192.168.1.1 eth0' "$FREEWRT_EGRESS_RUN/wan-dns-host-routes"
}

@test "egress ovpn: withdraws the ISP DNS host routes and clears the state file" {
    seed_wan_default_and_resolv
    run sh "$E" mesh
    [ "$status" -eq 0 ]
    : > "$CALLS"
    run sh "$E" ovpn
    [ "$status" -eq 0 ]
    grep -qx 'ip route del 203.0.113.53/32 via 192.168.1.1 dev eth0' "$CALLS"
    grep -qx 'ip route del 203.0.113.54/32 via 192.168.1.1 dev eth0' "$CALLS"
    [ ! -f "$FREEWRT_EGRESS_RUN/wan-dns-host-routes" ]
}

@test "egress mesh: without resolv.conf.auto or without a WAN default route, installs no host routes and mesh still succeeds" {
    # Default route present, no resolv.conf.auto.
    printf 'default via 192.168.1.1 dev eth0\n' > "$BATS_TEST_TMPDIR/maintable"
    export FREEWRT_EGRESS_RESOLV="$BATS_TEST_TMPDIR/nope1"
    export FREEWRT_EGRESS_RESOLV_LEGACY="$BATS_TEST_TMPDIR/nope2"
    run sh "$E" mesh
    [ "$status" -eq 0 ]
    ! grep -q 'ip route replace .*\/32 via' "$CALLS" || false
    # resolv.conf.auto present, no WAN default route (no default line in maintable).
    : > "$BATS_TEST_TMPDIR/maintable"; : > "$CALLS"
    printf 'nameserver 203.0.113.53\n' > "$BATS_TEST_TMPDIR/resolv.conf.auto"
    export FREEWRT_EGRESS_RESOLV="$BATS_TEST_TMPDIR/resolv.conf.auto"
    run sh "$E" mesh
    [ "$status" -eq 0 ]
    ! grep -q 'ip route replace .*\/32 via' "$CALLS" || false
    grep -q '找不到 WAN 默认路由' "$CALLS"
}

@test "egress mesh: when fallback routes cannot be installed, the just-installed ISP DNS host routes are withdrawn too" {
    seed_wan_default_and_resolv
    # Fake ip: host routes persist normally; mesh fallback routes pretend success without persisting (verification reads nothing -> routes_on fails).
    cat > "$BATS_TEST_TMPDIR/bin/ip" <<IPEOF
#!/bin/sh
echo "ip \$*" >> "$CALLS"
case "\$1 \$2" in
    "route replace")
        shift 2
        case "\$1" in
            0.0.0.0/1|128.0.0.0/1) exit 0 ;;   # do not persist
            *) printf '%s\n' "\$*" >> "$BATS_TEST_TMPDIR/maintable" ;;
        esac
        exit 0 ;;
    "route show") cat "$BATS_TEST_TMPDIR/maintable" 2>/dev/null; exit 0 ;;
    "route del")
        shift 2
        grep -vxF "\$*" "$BATS_TEST_TMPDIR/maintable" > "$BATS_TEST_TMPDIR/maintable.new" 2>/dev/null
        mv -f "$BATS_TEST_TMPDIR/maintable.new" "$BATS_TEST_TMPDIR/maintable"
        exit 0 ;;
esac
exit 0
IPEOF
    chmod +x "$BATS_TEST_TMPDIR/bin/ip"
    export FREEWRT_EGRESS_ROUTE_RETRIES=2 FREEWRT_EGRESS_ROUTE_SLEEP=0
    run sh "$E" mesh
    [ "$status" -eq 1 ]
    grep -qx 'ip route replace 203.0.113.53/32 via 192.168.1.1 dev eth0' "$CALLS"
    grep -qx 'ip route del 203.0.113.53/32 via 192.168.1.1 dev eth0' "$CALLS"
    grep -qx 'ip route del 203.0.113.54/32 via 192.168.1.1 dev eth0' "$CALLS"
    [ ! -f "$FREEWRT_EGRESS_RUN/wan-dns-host-routes" ]
}

@test "egress mesh: reverse split without a region code -> neither enable nor disable; rules untouched" {
    FREEWRT_TEST_SPLIT_TUNNEL=1 FREEWRT_TEST_SPLIT_MODE=reverse FREEWRT_TEST_UCI_REGION= run sh "$E" mesh
    [ "$status" -eq 0 ]
    ! grep -q 'routing enable' "$CALLS" || false
    ! grep -q 'routing disable' "$CALLS" || false
}
