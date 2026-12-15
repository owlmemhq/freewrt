#!/usr/bin/env bats
# "Split off" must stay off: originally only LuCI removed the rules on
# the spot, then every OpenVPN connect (freewrt-vpn) and every mesh
# egress route install (freewrt-egress) re-enabled split routing
# unconditionally. LuCI also only removed rules when tun0 existed, so
# in mesh form the switch did nothing at all. freewrt-egress behaviour
# tests live in test_freewrt_egress.bats.

V=files/etc/init.d/freewrt-vpn
L=files/usr/lib/lua/luci/controller/vpn.lua

@test "freewrt-vpn: after tunnel up, check split_tunnel first; off means disable, not enable" {
    blk=$(awk '/ip route add 128.0.0.0\/1 dev tun0/{f=1} f{print} f&&/^}/{exit}' "$V")
    [ -n "$blk" ]
    grep -q 'uci -q get freewrt.vpn.split_tunnel' <<<"$blk"
    grep -q '/usr/sbin/freewrt-vpn-routing disable' <<<"$blk"
    chk=$(grep -n 'split_tunnel' <<<"$blk" | head -1 | cut -d: -f1)
    en=$(grep -n 'freewrt-vpn-routing enable' <<<"$blk" | head -1 | cut -d: -f1)
    [ "$chk" -lt "$en" ]
}

@test "LuCI switch: mesh form (exit-mode=mesh, no tun0) also removes/reloads split rules on the spot" {
    fn=$(awk '/^function api_set_split_tunnel/{f=1} f{print} f&&/^end/{exit}' "$L")
    grep -q '/var/run/freewrt-rmesh/exit-mode' <<<"$fn"
    grep -q 'freewrt-vpn-routing disable' <<<"$fn"
    grep -q 'freewrt-vpn-routing reload' <<<"$fn"
}
