#!/usr/bin/env bats
# Unit tests for freewrt-block-proxyware
# Run: bats tests/bats/test_freewrt_block_proxyware.bats

SCRIPT="${BATS_TEST_DIRNAME}/../../files/usr/sbin/freewrt-block-proxyware"

setup() {
    export FREEWRT_BP_ROOT="$(mktemp -d)"
    export FREEWRT_BP_MOCK=1
    CONF="${FREEWRT_BP_ROOT}/etc/freewrt/dnsmasq.d/block-proxyware.conf"
}

teardown() {
    rm -rf "$FREEWRT_BP_ROOT"
}

@test "script exists, is executable and passes sh -n" {
    [ -x "$SCRIPT" ]
    sh -n "$SCRIPT"
}

@test "writes the list into the dnsmasq confdir (not /etc/dnsmasq.d, which dnsmasq never reads)" {
    run "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -s "$CONF" ]
    grep -q '^address=/honeygain.com/0.0.0.0$' "$CONF"
    grep -q '^address=/earnapp.com/0.0.0.0$' "$CONF"
    grep -q '^address=/peer2p.com/0.0.0.0$' "$CONF"
}

@test "every line is a comment or a well-formed address= entry" {
    run "$SCRIPT"
    run grep -vE '^(#.*|address=/[a-z0-9][a-z0-9.-]*\.[a-z]+/0\.0\.0\.0)$' "$CONF"
    [ "$status" -eq 1 ]
}

@test "no unverified CN P2P entries and no masmovil.net; the 4 verified Tencent PCDN endpoints are in" {
    run "$SCRIPT" print
    [ "$status" -eq 0 ]
    [[ "$output" != *"masmovil.net"* ]]
    [[ "$output" != *"sandai.net"* ]]
    [[ "$output" != *"shareit.com"* ]]
    [[ "$output" != *"qq.com"* ]]
    [[ "$output" != *"p2p.iqiyi.com"* ]]
    [[ "$output" == *"address=/apd-vodp2pnat.teg.tencent-cloud.net/0.0.0.0"* ]]
    [ "$(echo "$output" | grep -c 'teg.tencent-cloud.net')" -eq 4 ]
}

@test "no duplicate domains" {
    run "$SCRIPT" print
    dups=$(echo "$output" | grep '^address=' | sort | uniq -d)
    [ -z "$dups" ]
}

@test "second run leaves the file untouched" {
    "$SCRIPT"
    before=$(stat -c %Y "$CONF")
    sleep 1
    "$SCRIPT"
    [ "$(stat -c %Y "$CONF")" = "$before" ]
}
