#!/usr/bin/env bats
# IPv6 on the WAN port, IPv4-only on the LAN.
# freewrt-wan-ipv6: fresh flashes run config from zzz-defaults,
# installed devices run apply from freewrt-vpn boot() each boot
# (idempotent), the daemon runs tick each beat to repair runtime
# state. Switch: uci freewrt.vpn.wan_ipv6 (default on; 0 = back to the
# old system-wide v6 disable).

W=files/usr/sbin/freewrt-wan-ipv6
V=files/etc/init.d/freewrt-vpn
FX="$BATS_TEST_DIRNAME/../fixtures/wan-ipv6"

setup() {
    export T="$BATS_TEST_TMPDIR"
    mkdir -p "$T/bin" "$T/sysctl.d" "$T/run"
    cp "$FX/uci" "$T/bin/uci"
    printf '#!/bin/sh\n:\n' > "$T/bin/logger"
    # nft stub: -f loads a table (records content, table now exists),
    # list checks existence, delete removes; every call is logged
    cat > "$T/bin/nft" <<'STUB'
#!/bin/sh
case "$*" in
    "-f -") cat > "$T/nft.loaded"; : > "$T/table.freewrt_wan_v6"; echo "nft load" >> "$T/calls" ;;
    "list table inet "*) [ -e "$T/table.${4}" ] ;;
    "delete table inet "*) echo "nft delete ${4}" >> "$T/calls"; [ -e "$T/table.${4}" ] && rm -f "$T/table.${4}" ;;
    *) exit 1 ;;
esac
STUB
    printf '#!/bin/sh\ncase "$*" in "route show default") echo "default via 100.64.0.1 dev wan" ;; esac\n' > "$T/bin/ip"
    chmod +x "$T/bin"/*
    export PATH="$T/bin:$PATH" UCI_STORE="$T/uci.store" UCI_LOG="$T/calls"
    export FREEWRT_WAN6_SYSCTL_DIR="$T/sysctl.d" FREEWRT_WAN6_PROC="$T/proc" FREEWRT_WAN6_NETDIR="$T/net" \
        FREEWRT_WAN6_MARK="$T/run/wan6.on" FREEWRT_RMESH_BIN="$T/bin/freewrt-rmesh"
    # Devices: all/default/lo, LAN bridge br-lan (ports lan1 lan2),
    # WAN (wan), tunnel tun0
    for d in all default lo br-lan lan1 lan2 wan tun0; do
        mkdir -p "$T/proc/$d"; echo 1 > "$T/proc/$d/disable_ipv6"
    done
    mkdir -p "$T/net/br-lan/brif/lan1" "$T/net/br-lan/brif/lan2"
    printf '#!/bin/sh\necho "freewrt-rmesh $*" >> "$T/calls"\n' > "$T/bin/freewrt-rmesh"; chmod +x "$T/bin/freewrt-rmesh"
    old_state
}

# Installed device as old defaults left it (system-wide v6 off, no
# wan6, LAN v6 all off)
old_state() {
    cat > "$UCI_STORE" <<'EOF'
network.lan=interface
network.lan.ipv6=0
network.lan.delegate=0
network.@device[0].name=br-lan
network.@device[0].type=bridge
network.wan=interface
network.wan.proto=dhcp
network.wan.peerdns=1
firewall.@zone[0].name=lan
firewall.@zone[0].network=lan
firewall.@zone[1].name=wan
firewall.@zone[1].network=wan
dhcp.lan.ra=disabled
dhcp.lan.dhcpv6=disabled
dhcp.lan.ndp=disabled
dhcp.@dnsmasq[0].filter_aaaa=1
EOF
    printf 'net.ipv6.conf.all.disable_ipv6=1\nnet.ipv6.conf.default.disable_ipv6=1\nnet.ipv6.conf.lo.disable_ipv6=1\n' \
        > "$T/sysctl.d/99-disable-ipv6.conf"
}

# Run a subcommand by sourcing: reload actions become bookkeeping
# (order and uci set/commit recorded in one file)
w() {  # $1=subcommand function
    run sh -c '
        FREEWRT_WAN6_MOCK=1 . '"$W"'
        net_reload() { echo net_reload >> "$T/calls"; }
        fw_reload() { echo fw_reload >> "$T/calls"; }
        dns_reload() { echo dns_reload >> "$T/calls"; }
        wan6_down() { echo wan6_down >> "$T/calls"; }
        wan6_ensure_up() { echo wan6_ensure_up >> "$T/calls"; }
        iface_devs() { case "$1" in lan) echo br-lan ;; wan) echo wan ;; wan6) echo wan ;; esac; }
        wan_6_present() { [ -e "$T/wan_6" ]; }
        '"$1"
}
u() { "$T/bin/uci" -q get "$1"; }
pv() { cat "$T/proc/$1/disable_ipv6"; }
reloads() { grep -cE '^(net_reload|fw_reload|dns_reload)$' "$T/calls" 2>/dev/null || true; }

# -- on -----------------------------------------------------------------

@test "on (first migration): remove system-wide v6-off sysctl, create wan6 (dhcpv6/@wan/reqprefix no/reqaddress try/peerdns 0)" {
    w cmd_apply
    [ "$status" -eq 0 ]
    [ ! -e "$T/sysctl.d/99-disable-ipv6.conf" ]
    [ "$(u network.wan6)" = interface ]
    [ "$(u network.wan6.proto)" = dhcpv6 ]
    [ "$(u network.wan6.device)" = @wan ]
    [ "$(u network.wan6.reqprefix)" = no ]
    [ "$(u network.wan6.reqaddress)" = try ]
    [ "$(u network.wan6.peerdns)" = 0 ]
    [ "$(u network.wan6.freewrt_managed)" = 1 ]
    [ -e "$T/run/wan6.on" ]
}

@test "on: no LAN v6 at all - br-lan and ports disable_ipv6=1, WAN=0, lan.ipv6/delegate=0, no ula_prefix, ra/dhcpv6/ndp off, dnsmasq filter_aaaa stays" {
    echo 'network.globals.ula_prefix=fd00:1::/48' >> "$UCI_STORE"
    # LAN devices start with v6 on (after reboot the disable file is
    # gone and the kernel default is on); watch them get turned off
    for d in br-lan lan1 lan2; do echo 0 > "$T/proc/$d/disable_ipv6"; done
    w cmd_apply
    [ "$status" -eq 0 ]
    [ "$(pv br-lan)" = 1 ] && [ "$(pv lan1)" = 1 ] && [ "$(pv lan2)" = 1 ]
    [ "$(pv wan)" = 0 ] && [ "$(pv default)" = 0 ] && [ "$(pv lo)" = 0 ]
    [ "$(pv tun0)" = 1 ]          # tunnel device not in WAN list; untouched
    [ "$(u network.lan.ipv6)" = 0 ] && [ "$(u network.lan.delegate)" = 0 ]
    ! u network.globals.ula_prefix || false
    [ "$(u 'network.@device[0].ipv6')" = 0 ]
    [ "$(u dhcp.lan.ra)" = disabled ] && [ "$(u dhcp.lan.dhcpv6)" = disabled ] && [ "$(u dhcp.lan.ndp)" = disabled ]
    [ "$(u 'dhcp.@dnsmasq[0].filter_aaaa')" = 1 ]
}

@test "on: wan6 joins wan zone; fw4 rejects all v6 forwarding; separate nft table installed" {
    w cmd_apply
    [ "$status" -eq 0 ]
    [ "$(u 'firewall.@zone[1].network')" = "wan wan6" ]
    [ "$(u 'firewall.@zone[0].network')" = "lan" ]
    [ "$(u firewall.freewrt_v6_fwd)" = rule ]
    [ "$(u firewall.freewrt_v6_fwd.family)" = ipv6 ]
    [ "$(u firewall.freewrt_v6_fwd.src)" = '*' ] && [ "$(u firewall.freewrt_v6_fwd.dest)" = '*' ]
    [ "$(u firewall.freewrt_v6_fwd.target)" = REJECT ]
    grep -q 'meta nfproto ipv6 counter reject' "$T/nft.loaded"
}

@test "on: block before open - nft table before device v6 and reload; br-lan device option written after network reload" {
    w cmd_apply
    [ "$status" -eq 0 ]
    load=$(grep -n '^nft load$' "$T/calls" | head -1 | cut -d: -f1)
    nr=$(grep -n '^net_reload$' "$T/calls" | cut -d: -f1)
    dev=$(grep -n '^set network.@device\[0\].ipv6=0$' "$T/calls" | cut -d: -f1)
    [ -n "$load" ] && [ -n "$nr" ] && [ -n "$dev" ]
    [ "$load" -lt "$nr" ]
    [ "$nr" -lt "$dev" ]
    # A later commit network follows (next-boot items), no second reload
    tail -n +"$dev" "$T/calls" | grep -qx 'commit network'
    [ "$(grep -c '^net_reload$' "$T/calls")" -eq 1 ]
    [ "$(grep -c '^fw_reload$' "$T/calls")" -eq 1 ]
    # dhcp already right: no dnsmasq restart
    [ "$(grep -c '^dns_reload$' "$T/calls")" -eq 0 ]
}

@test "on: idempotent - second run writes no uci, reloads nothing" {
    w cmd_apply
    : > "$T/calls"
    w cmd_apply
    [ "$status" -eq 0 ]
    ! grep -qE '^(set|delete|add_list|commit) ' "$T/calls" || { cat "$T/calls"; false; }
    [ "$(reloads)" -eq 0 ]
}

@test "on: PPPoE wan.ipv6 becomes 1 (no peerdns wan_6), written after reload for next boot (no redial)" {
    "$T/bin/uci" set network.wan.proto=pppoe
    w cmd_apply
    [ "$status" -eq 0 ]
    [ "$(u network.wan.ipv6)" = 1 ]
    nr=$(grep -n '^net_reload$' "$T/calls" | cut -d: -f1)
    p=$(grep -n '^set network.wan.ipv6=1$' "$T/calls" | cut -d: -f1)
    [ "$nr" -lt "$p" ]
    [ "$(grep -c '^net_reload$' "$T/calls")" -eq 1 ]
}

@test "on: filter_aaaa turned off by hand -> set back to 1, reload dnsmasq" {
    "$T/bin/uci" set 'dhcp.@dnsmasq[0].filter_aaaa=0'
    w cmd_apply
    [ "$(u 'dhcp.@dnsmasq[0].filter_aaaa')" = 1 ]
    grep -qx dns_reload "$T/calls"
}

@test "on: also removes the mesh freewrt_rmesh_v6 (its reject-rest would block OpenVPN v6)" {
    : > "$T/table.freewrt_rmesh_v6"
    w cmd_apply
    [ ! -e "$T/table.freewrt_rmesh_v6" ]
}

# -- nft table content --------------------------------------------------

@test "nft: v6 egress only ICMPv6 / DHCPv6 / 50000-65499 / 21480 replies / STUN, rest reject; web ports not allowed" {
    run sh $W nft
    [ "$status" -eq 0 ]
    out=$(awk '/chain output/{f=1} f{print} f&&/^\t}/{exit}' <<<"$output")
    grep -q 'meta nfproto ipv4 accept' <<<"$out"
    grep -q 'meta l4proto ipv6-icmp accept' <<<"$out"
    grep -q 'udp sport 546 udp dport 547 accept' <<<"$out"
    grep -q 'th dport 50000-65499 accept' <<<"$out"
    grep -q 'th sport 21480 accept' <<<"$out"
    a=$(grep -n 'th dport 50000-65499 accept' <<<"$out" | cut -d: -f1)
    d=$(grep -n 'udp sport 546 udp dport 547 accept' <<<"$out" | cut -d: -f1)
    r=$(grep -n 'counter reject' <<<"$out" | cut -d: -f1)
    [ "$a" -lt "$r" ] && [ "$d" -lt "$r" ]
    ! grep -qE 'dport (443|18443|53|80)\b' <<<"$output" || false
    fwd=$(awk '/chain forward/{f=1} f{print} f&&/^\t}/{exit}' <<<"$output")
    grep -q 'meta nfproto ipv6 counter reject' <<<"$fwd"
}

@test "nft: no rule-and-brace on one line (nft needs newline/semicolon before })" {
    run sh $W nft
    run grep -nE '[^{[:space:];][[:space:]]*\}[[:space:]]*$' <<<"$output"
    [ "$status" -ne 0 ]
}

@test "nft: declare-then-delete header, whole-table atomic replace, re-entrant" {
    run sh $W nft
    [ "$(sed -n 1,3p <<<"$output")" = "$(printf 'table inet freewrt_wan_v6\ndelete table inet freewrt_wan_v6\ntable inet freewrt_wan_v6 {')" ]
}

# -- off ----------------------------------------------------------------

@test "off (switch=0): back to old state - disable file restored+applied, wan6/rules/table removed, filter_aaaa stays 1" {
    w cmd_apply
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    : > "$T/calls"
    w cmd_apply
    [ "$status" -eq 0 ]
    [ "$(cat "$T/sysctl.d/99-disable-ipv6.conf")" = "$(printf 'net.ipv6.conf.all.disable_ipv6=1\nnet.ipv6.conf.default.disable_ipv6=1\nnet.ipv6.conf.lo.disable_ipv6=1')" ]
    [ "$(pv all)" = 1 ] && [ "$(pv default)" = 1 ] && [ "$(pv lo)" = 1 ]
    ! u network.wan6 || false
    grep -qx wan6_down "$T/calls"
    ! u firewall.freewrt_v6_fwd || false
    [ ! -e "$T/table.freewrt_wan_v6" ]
    [ "$(u 'dhcp.@dnsmasq[0].filter_aaaa')" = 1 ]
    [ ! -e "$T/run/wan6.on" ]
    # LAN items are invariants, unchanged when off
    [ "$(u network.lan.ipv6)" = 0 ] && [ "$(u 'network.@device[0].ipv6')" = 0 ]
    # Mesh not running: do not call freewrt-rmesh
    ! grep -q '^freewrt-rmesh' "$T/calls" || false
}

@test "off: idempotent - second run writes and reloads nothing" {
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    w cmd_apply
    : > "$T/calls"
    w cmd_apply
    ! grep -qE '^(set|delete|add_list|commit) ' "$T/calls" || { cat "$T/calls"; false; }
    [ "$(reloads)" -eq 0 ]
}

@test "off: does not delete a wan6 it did not create (mesh v6 on), no boot-to-boot fight" {
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    printf 'network.wan6=interface\nnetwork.wan6.proto=dhcpv6\nnetwork.wan6.device=@wan\n' >> "$UCI_STORE"
    w cmd_apply
    [ "$(u network.wan6)" = interface ]
    ! grep -qx wan6_down "$T/calls" || false
}

@test "off + mesh running: calls freewrt-rmesh v6 on, restoring its WAN-v6-for-mesh setup" {
    w cmd_apply
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    : > "$T/table.freewrt_rmesh_hop"
    w cmd_apply
    grep -qx 'freewrt-rmesh v6 on' "$T/calls"
}

@test "off: PPPoE wan.ipv6 back to default (also written after reload)" {
    "$T/bin/uci" set network.wan.proto=pppoe
    w cmd_apply
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    : > "$T/calls"
    w cmd_apply
    ! u network.wan.ipv6 || false
    nr=$(grep -n '^net_reload$' "$T/calls" | cut -d: -f1)
    p=$(grep -n '^delete network.wan.ipv6$' "$T/calls" | cut -d: -f1)
    [ -n "$nr" ] && [ "$nr" -lt "$p" ]
}

@test "switch defaults on, 0 turns off; enabled subcommand follows it" {
    run sh $W enabled
    [ "$status" -eq 0 ]
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=1
    run sh $W enabled
    [ "$status" -eq 0 ]
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    run sh $W enabled
    [ "$status" -ne 0 ]
}

# -- tick (every daemon beat) -------------------------------------------

@test "tick: apply never ran on this boot (script just updated) -> touch nothing" {
    w cmd_tick
    [ "$status" -eq 0 ]
    [ "$(pv wan)" = 1 ] && [ "$(pv br-lan)" = 1 ]
    [ ! -e "$T/nft.loaded" ]
    [ -e "$T/sysctl.d/99-disable-ipv6.conf" ]
}

@test "tick: on and applied -> LAN v6 turned back off, missing table restored; no uci, no reload" {
    w cmd_apply
    echo 0 > "$T/proc/br-lan/disable_ipv6"
    rm -f "$T/table.freewrt_wan_v6"
    echo 0 > "$T/run/wan6.on"      # last run over 60 s ago
    : > "$T/calls"
    w cmd_tick
    [ "$status" -eq 0 ]
    [ "$(pv br-lan)" = 1 ]
    [ -e "$T/table.freewrt_wan_v6" ]
    ! grep -qE '^(set|delete|add_list|commit) ' "$T/calls" || false
    [ "$(reloads)" -eq 0 ]
}

@test "tick: once per 60 s; switch off does nothing" {
    w cmd_apply
    echo 0 > "$T/proc/br-lan/disable_ipv6"
    w cmd_tick
    [ "$(pv br-lan)" = 0 ]          # apply just ran, under 60 s
    echo 0 > "$T/run/wan6.on"
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    w cmd_tick
    [ "$(pv br-lan)" = 0 ]
}

@test "tick: PPP dial-up with dynamic wan_6 (UI wrote auto, loop with wan6) -> wan.ipv6=1, one reload" {
    w cmd_apply
    "$T/bin/uci" set network.wan.proto=pppoe
    "$T/bin/uci" set network.wan.ipv6=auto
    : > "$T/wan_6"
    echo 0 > "$T/run/wan6.on"
    : > "$T/calls"
    w cmd_tick
    [ "$status" -eq 0 ]
    [ "$(u network.wan.ipv6)" = 1 ]
    grep -q '^commit network$' "$T/calls"
    [ "$(grep -c '^net_reload$' "$T/calls")" -eq 1 ]
}

@test "tick: wan_6 loop reloads once per boot (no repeated redials)" {
    w cmd_apply
    "$T/bin/uci" set network.wan.proto=pppoe
    : > "$T/wan_6"
    echo 0 > "$T/run/wan6.on"; w cmd_tick
    echo 0 > "$T/run/wan6.on"; : > "$T/calls"; w cmd_tick
    [ "$(grep -c '^net_reload$' "$T/calls")" -eq 0 ]
}

@test "tick: wan.ipv6 already 1 but not yet effective (wan_6 present) -> no uci write, reload only" {
    w cmd_apply
    "$T/bin/uci" set network.wan.proto=pppoe
    "$T/bin/uci" set network.wan.ipv6=1
    : > "$T/wan_6"
    echo 0 > "$T/run/wan6.on"
    : > "$T/calls"
    w cmd_tick
    ! grep -qE '^(set|commit) ' "$T/calls" || false
    [ "$(grep -c '^net_reload$' "$T/calls")" -eq 1 ]
}

@test "tick: not PPP, or no wan_6 -> leave wan.ipv6, no reload" {
    w cmd_apply
    : > "$T/wan_6"
    echo 0 > "$T/run/wan6.on"; : > "$T/calls"; w cmd_tick
    [ "$(reloads)" -eq 0 ]
    rm -f "$T/wan_6"
    "$T/bin/uci" set network.wan.proto=pppoe
    "$T/bin/uci" set network.wan.ipv6=auto
    echo 0 > "$T/run/wan6.on"; : > "$T/calls"; w cmd_tick
    [ "$(reloads)" -eq 0 ]
    [ "$(u network.wan.ipv6)" = auto ]
}

# -- config (first boot defaults) ---------------------------------------

@test "config: writes config only (incl. br-lan device option), no reload/sysctl/nft" {
    w cmd_config
    [ "$status" -eq 0 ]
    [ "$(u network.wan6.proto)" = dhcpv6 ]
    [ "$(u 'network.@device[0].ipv6')" = 0 ]
    [ "$(u firewall.freewrt_v6_fwd.family)" = ipv6 ]
    [ ! -e "$T/sysctl.d/99-disable-ipv6.conf" ]
    [ "$(reloads)" -eq 0 ]
    [ ! -e "$T/nft.loaded" ]
    [ "$(pv wan)" = 1 ]
    grep -qx 'commit network' "$T/calls" && grep -qx 'commit firewall' "$T/calls"
    # Later same boot, freewrt-vpn boot() apply: config already
    # matches, triggers no reload
    : > "$T/calls"
    w cmd_apply
    [ "$(reloads)" -eq 0 ]
    [ "$(pv wan)" = 0 ] && [ -e "$T/table.freewrt_wan_v6" ]
}

@test "config: switch off -> still writes system-wide v6-off sysctl, no wan6" {
    rm -f "$T/sysctl.d/99-disable-ipv6.conf"
    "$T/bin/uci" set freewrt.vpn.wan_ipv6=0
    w cmd_config
    grep -qx 'net.ipv6.conf.all.disable_ipv6=1' "$T/sysctl.d/99-disable-ipv6.conf"
    ! u network.wan6 || false
}

# -- wiring: who calls it when ------------------------------------------

@test "wiring: defaults no longer write v6-off/delete wan6, call freewrt-wan-ipv6 config; LAN items unchanged" {
    z=files/etc/uci-defaults/zzz-defaults
    ! grep -q 'disable_ipv6=1' "$z" || false
    ! grep -q 'delete network.wan6' "$z" || false
    grep -qx '\[ -f /usr/sbin/freewrt-wan-ipv6 \] && /bin/sh /usr/sbin/freewrt-wan-ipv6 config' "$z"
    grep -q "uci set network.lan.ipv6='0'" "$z"
    grep -q "uci set dhcp.lan.ra='disabled'" "$z"
    grep -q "uci set dhcp.lan.dhcpv6='disabled'" "$z"
    grep -q "uci set dhcp.@dnsmasq\[0\].filter_aaaa='1'" "$z"
    grep -q 'ula_prefix' "$z"
}

@test "wiring: freewrt-vpn boot() calls apply synchronously before tunnel ensure and auto-login exit" {
    body=$(awk '/^boot\(\) \{/{f=1} f{print} f&&/^}/{exit}' $V | grep -vE '^\s*#')
    a=$(grep -n 'freewrt-wan-ipv6 apply' <<<"$body" | cut -d: -f1)
    l=$(grep -n 'auto-login' <<<"$body" | head -1 | cut -d: -f1)
    e=$(grep -n 'freewrt-vpn ensure' <<<"$body" | cut -d: -f1)
    [ -n "$a" ] && [ "$a" -lt "$l" ] && [ "$a" -lt "$e" ]
    ! grep -n 'freewrt-wan-ipv6 apply' <<<"$body" | grep -q '&$' || false
}

@test "wiring: daemon calls tick every beat (via /bin/sh, no exec bit needed)" {
    grep -q 'run_to "$TO_WAN6" /bin/sh "$SBIN/freewrt-wan-ipv6" tick' files/usr/sbin/freewrt-daemon
}

@test "wiring: one daemon beat really reaches tick" {
    s="$T/sbin"; mkdir -p "$s"
    printf '#!/bin/sh\necho "wan6 $*" >> "$T/daemon.calls"\n' > "$s/freewrt-wan-ipv6"
    run env FREEWRT_DAEMON_RUN="$T/drun" FREEWRT_DAEMON_SBIN="$s" FREEWRT_DAEMON_INITD="$T/initd" FREEWRT_DAEMON_ET=/nonexistent \
        sh files/usr/sbin/freewrt-daemon once
    [ "$status" -eq 0 ]
    grep -qx 'wan6 tick' "$T/daemon.calls"
}

@test "default config states wan_ipv6=1" {
    grep -q "option wan_ipv6 '1'" files/etc/config/freewrt
}

# -- freewrt-rmesh: v6 on/off yields while the switch is on -------------

rmesh_v6() {  # $1=on|off; wan-ipv6 stub answers from $T/wan6.enabled
    printf '#!/bin/sh\n[ "$1" = enabled ] && [ -e "$T/wan6.enabled" ]\n' > "$T/wan6bin"
    printf '#!/bin/sh\necho "ifdown $*" >> "$T/calls"\n' > "$T/bin/ifdown"
    printf '#!/bin/sh\necho "ifup $*" >> "$T/calls"\n' > "$T/bin/ifup"
    printf '#!/bin/sh\necho "sysctl $*" >> "$T/calls"\n' > "$T/bin/sysctl"
    chmod +x "$T/bin"/*
    run env FREEWRT_RMESH_MOCK=1 FREEWRT_WAN_V6_BIN="$T/wan6bin" sh -c ". files/usr/sbin/freewrt-rmesh; cmd_v6 $1"
}

@test "rmesh: WAN IPv6 on -> v6 on only removes its own table, no wan6, no device changes" {
    : > "$T/wan6.enabled"; : > "$T/table.freewrt_rmesh_v6"
    rmesh_v6 on
    [ "$status" -eq 0 ]
    [ ! -e "$T/table.freewrt_rmesh_v6" ]
    ! grep -qE '^(set|ifup|sysctl|nft load)' "$T/calls" || { cat "$T/calls"; false; }
}

@test "rmesh: WAN IPv6 on -> v6 off (mesh stop/resolve fail) keeps wan6 and WAN v6" {
    : > "$T/wan6.enabled"
    printf 'network.wan6=interface\n' >> "$UCI_STORE"
    rmesh_v6 off
    [ "$status" -eq 0 ]
    [ "$(u network.wan6)" = interface ]
    ! grep -qE '^(delete network.wan6|ifdown|sysctl)' "$T/calls" || { cat "$T/calls"; false; }
}

@test "rmesh: switch off -> v6 on is the old setup (wan6, WAN device, own allowlist table)" {
    rmesh_v6 on
    [ "$status" -eq 0 ]
    grep -q '^sysctl -qw net.ipv6.conf.wan.disable_ipv6=0' "$T/calls"
    [ "$(u network.wan6.proto)" = dhcpv6 ]
    grep -qx 'nft load' "$T/calls"
}

# -- detection always IPv4 ----------------------------------------------

@test "-4: freewrt-detect forces IPv4" {
    grep -q 'ip=$(wget -4 -q -O- --timeout=5 "$url"' files/usr/sbin/freewrt-detect
    grep -q 'wget -4 -q -O- --timeout=5 "$url" 2>/dev/null || curl -4 -s' files/usr/sbin/freewrt-detect
}

# Measured: an ifdown'ed wan6 does not come back on reload alone.
# Both on and tick must call wan6_ensure_up.
@test "on ensures wan6 up after reload (ifdowned interface does not self-start)" {
    w cmd_on
    [ "$status" -eq 0 ]
    grep -qx wan6_ensure_up "$T/calls"
}

@test "wan6_ensure_up: ifup only when down and autostart=false; waiting on upstream is left alone" {
    run sh -c '
        FREEWRT_WAN6_MOCK=1 . '"$W"'
        ifup() { echo "ifup $*" >> "$T/calls"; }
        log() { :; }
        jsonfilter() { k=${2#@.}; sed -n "s/.*\"$k\": *\([a-z]*\).*/\1/p"; }   # no OpenWrt jsonfilter on this machine
        ubus() { echo "{\"up\": false, \"autostart\": false}"; }
        wan6_ensure_up
        ubus() { echo "{\"up\": false, \"autostart\": true}"; }
        wan6_ensure_up
        ubus() { echo "{\"up\": true, \"autostart\": false}"; }
        wan6_ensure_up'
    [ "$status" -eq 0 ]
    [ "$(grep -c '^ifup wan6$' "$T/calls")" -eq 1 ]
}
