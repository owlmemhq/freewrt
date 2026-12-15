#!/usr/bin/env bats
# Gfw-only mode (freewrt.vpn.gfw_only, default 1): in forward direction
# only blocked traffic tunnels, everything else goes direct. These
# tests guard constraints whose breakage means a dead LAN or silent
# failure.

S=files/usr/sbin/freewrt-vpn-routing
V=files/etc/init.d/freewrt-vpn
C=files/usr/lib/lua/luci/controller/vpn.lua

@test "both modes declare @freewrt_gfw and @freewrt_gfw_ip (dnsmasq nftset= to a missing set will not start)" {
    [ "$(grep -c '^set freewrt_gfw {' "$S")" -eq 2 ]
    [ "$(grep -c '^set freewrt_gfw_ip {' "$S")" -eq 2 ]
}

@test "forward + gfw_only: domestic direct+return, blocked return into tunnel, rest direct" {
    blk=$(awk '/local forward_rules/{f=1} f{print} f&&/^        fi$/{exit}' "$S")
    grep -q 'if gfw_mode_wanted; then' <<<"$blk"
    grep -q '@freewrt_domestic meta mark set 0x200 return' <<<"$blk"
    grep -q '@freewrt_gfw counter return' <<<"$blk"
    grep -q '@freewrt_gfw_ip counter return' <<<"$blk"
    grep -q '    meta mark set 0x200"' <<<"$blk"
}

@test "fast path: gfw_only disagreeing with live rules forces a rewrite" {
    grep -q 'nft list set inet fw4 freewrt_gfw >/dev/null' "$S"
    grep -q 'current_has_gfw=' "$S"
}

@test "disable does not delete @freewrt_gfw (dnsmasq would not restart)" {
    dis=$(awk '/^disable_split\(\)/{f=1} f{print} f&&/^}/{exit}' "$S")
    [ -n "$dis" ]
    ! grep -q 'freewrt_gfw' <<<"$dis"
}

@test "render_gfwlist: nftset= lines only when the set is really live" {
    fn=$(awk '/^_render_gfwlist_locked\(\)/{f=1} f{print} f&&/^}/{exit}' "$V")
    grep -q 'nft list set inet fw4 freewrt_gfw' <<<"$fn"
    grep -q 'nftset=/' <<<"$fn"
}

@test "LuCI switch: reinstall split rules first, then dnsfix (reverse order breaks dnsmasq)" {
    fn=$(awk '/^function api_set_gfw_only/{f=1} f{print} f&&/^end/{exit}' "$C")
    r=$(grep -n 'freewrt-vpn-routing reload' <<<"$fn" | cut -d: -f1)
    d=$(grep -n 'freewrt-vpn dnsfix' <<<"$fn" | cut -d: -f1)
    [ -n "$r" ] && [ -n "$d" ] && [ "$r" -lt "$d" ]
}

@test "factory config defaults it on" {
    grep -q "option gfw_only '1'" files/etc/config/freewrt
}

@test "missing/short list means no gfw-only mode (@freewrt_gfw would stay empty, blocked sites direct)" {
    fn=$(awk '/^gfw_mode_wanted\(\)/{f=1} f{print} f&&/^}/{exit}' "$S")
    grep -q '/etc/freewrt/gfwlist.txt' <<<"$fn"
    grep -q -- '-ge 1000' <<<"$fn"
    ! grep -q 'uci get freewrt.vpn.gfw_only 2>/dev/null || echo 1)" = "1" ]; then' "$S"
}

@test "no nftset lines after installing rules means immediate dnsfix (fast path and full rewrite)" {
    [ "$(grep -c '^    *ensure_gfw_dns$' "$S")" -eq 2 ]
    fn=$(awk '/^configure_dns\(\)/{f=1} f{print} f&&/^}/{exit}' "$V")
    ! grep -q 'freewrt-vpn-routing' <<<"$fn"
}
