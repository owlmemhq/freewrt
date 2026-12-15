#!/usr/bin/env bats
# freewrt-sta-keepalive tick mode: scheduled by freewrt-daemon, one round
# per call, then returns.

K=files/usr/sbin/freewrt-sta-keepalive

setup() {
    b="$BATS_TEST_TMPDIR/bin"; mkdir -p "$b"
    printf '#!/bin/sh\necho hostapd.phy0-ap0\n' > "$b/ubus"
    printf '#!/bin/sh\necho "iw $*" >> "$T/calls"\n' > "$b/iw"
    printf '#!/bin/sh\n:\n' > "$b/logger"
    chmod +x "$b"/*
    export T="$BATS_TEST_TMPDIR" PATH="$b:$PATH" FREEWRT_KEEPALIVE_DIR="$BATS_TEST_TMPDIR/ka"
}

@test "tick: probes once and returns; no probe inside PROBE_INTERVAL; probes again after" {
    run sh $K tick
    [ "$status" -eq 0 ]
    [ "$(grep -c 'station dump' "$T/calls")" -eq 1 ]
    run sh $K tick
    [ "$(grep -c 'station dump' "$T/calls")" -eq 1 ]
    echo $(( $(date +%s) - 21 )) > "$FREEWRT_KEEPALIVE_DIR/last"
    run sh $K tick
    [ "$(grep -c 'station dump' "$T/calls")" -eq 2 ]
}

@test "no argument still runs the resident loop calling probe_once (old init compat)" {
    grep -q '^probe_once() {' $K
    grep -qE '^while :; do probe_once; sleep "\$PROBE_INTERVAL"; done' $K
}
