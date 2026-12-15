#!/usr/bin/env bats
# Watchdog as ticks: freewrt-daemon calls `freewrt-watchdog tick` every 10 s; the watchdog rounds every 30 s
# on its own cadence, and cross-round state (restart cooldown, failure counts, rejected fingerprint) lives in the state file.
# Credential recheck goes through the provider's provider_check (docs/provider.md): rejected stops the tunnel, no retry until the config changes.

W=files/usr/sbin/freewrt-watchdog

setup() {
    b="$BATS_TEST_TMPDIR/bin"; mkdir -p "$b" "$BATS_TEST_TMPDIR/confdir"
    printf '#!/bin/sh\necho "$*" >> "$T/vpn.calls"\n' > "$b/freewrt-vpn"; chmod +x "$b/freewrt-vpn"
    cat > "$b/freewrt-provider" <<'STUB'
#!/bin/sh
case "$1" in
    provider_ready) rc=0; [ -f "$T/provider_ready_rc" ] && rc=$(cat "$T/provider_ready_rc"); exit "$rc" ;;
    provider_check) echo check >> "$T/verify.calls"; rc=0; [ -f "$T/provider_check_rc" ] && rc=$(cat "$T/provider_check_rc"); exit "$rc" ;;
esac
exit 0
STUB
    chmod +x "$b/freewrt-provider"
    echo 'remote vpn1.example.com 1194 udp' > "$BATS_TEST_TMPDIR/confdir/manual.ovpn"
    export T="$BATS_TEST_TMPDIR" FREEWRT_WATCHDOG_MOCK=1 FREEWRT_VPN_INIT="$b/freewrt-vpn" \
        FREEWRT_PROVIDER_BIN="$b/freewrt-provider" FREEWRT_WATCHDOG_CONFDIR="$BATS_TEST_TMPDIR/confdir" \
        FREEWRT_WATCHDOG_STATE="$BATS_TEST_TMPDIR/wd.state" FREEWRT_WATCHDOG_LOCK="$BATS_TEST_TMPDIR/wd.lock"
}

# One tick: DNS healing stubbed out, tunnel process judged dead, leaving only the provider gate + recheck + restart (with cooldown) path.
tick() {
    run sh -c ". $W
        log() { echo \"\$*\" >> \"\$T/log\"; }
        check_and_heal_dns() { :; }
        is_stack_running() { return 1; }
        cmd_tick"
    [ "$status" -eq 0 ]
}
calls() { [ -f "$T/$1" ] && wc -l < "$T/$1" || echo 0; }
fp8() { awk '{print $8}' "$FREEWRT_WATCHDOG_STATE" 2>/dev/null; }
backdate() {  # $1=field index (1=last_round 2=last_verify 3=last_restart) $2=seconds to move back
    awk -v i="$1" -v d="$2" '{ $i = $i - d; print }' "$FREEWRT_WATCHDOG_STATE" > "$T/s" && mv "$T/s" "$FREEWRT_WATCHDOG_STATE"
}

@test "tick: one round and return; tunnel dead -> one ensure, one provider_check, state written to file" {
    tick
    [ "$(calls vpn.calls)" -eq 1 ]
    grep -qx 'ensure' "$T/vpn.calls"
    [ "$(calls verify.calls)" -eq 1 ]
    [ -s "$FREEWRT_WATCHDOG_STATE" ]
    [ -z "$(fp8)" ]
}

@test "tick: 30 s cadence — an immediate second call does nothing" {
    tick; tick
    [ "$(calls vpn.calls)" -eq 1 ]
    [ "$(calls verify.calls)" -eq 1 ]
}

@test "tick: restart cooldown persists across ticks — next round (30 s on) still inside the 45 s cooldown, no restart; after cooldown, restarts again" {
    tick
    backdate 1 31
    tick
    [ "$(calls vpn.calls)" -eq 1 ]
    grep -q 'waiting' "$T/log"
    backdate 1 31; backdate 3 46
    tick
    [ "$(calls vpn.calls)" -eq 2 ]
}

@test "tick: provider_check 300 s period persists across ticks" {
    tick
    backdate 1 31
    tick
    [ "$(calls verify.calls)" -eq 1 ]
    backdate 1 31; backdate 2 301
    tick
    [ "$(calls verify.calls)" -eq 2 ]
}

@test "tick: lock held by the previous beat -> skip (never wait)" {
    exec 8>"$FREEWRT_WATCHDOG_LOCK"; flock -n 8
    tick
    exec 8>&-
    [ "$(calls vpn.calls)" -eq 0 ]
}

@test "tick: provider not ready -> no credential check, no tunnel start" {
    echo 1 > "$T/provider_ready_rc"
    tick
    [ "$(calls vpn.calls)" -eq 0 ]
    [ "$(calls verify.calls)" -eq 0 ]
}

@test "tick: credentials rejected (provider_check=1) -> stop tunnel and record fingerprint; unchanged config neither rechecks nor restarts; changed config retries" {
    echo 1 > "$T/provider_check_rc"
    tick
    [ "$(calls verify.calls)" -eq 1 ]
    [ "$(calls vpn.calls)" -eq 1 ]
    grep -qx 'stop' "$T/vpn.calls"
    [ -n "$(fp8)" ]
    # Config unchanged: even at recheck time, no check and no start.
    backdate 1 31; backdate 2 301
    tick
    [ "$(calls verify.calls)" -eq 1 ]
    [ "$(calls vpn.calls)" -eq 1 ]
    # Config changed (manual.ovpn edited) and credentials healthy again: recheck, raise the tunnel, clear the fingerprint.
    echo 0 > "$T/provider_check_rc"
    echo '# changed' >> "$T/confdir/manual.ovpn"
    backdate 1 31; backdate 2 301
    tick
    [ "$(calls verify.calls)" -eq 2 ]
    [ "$(calls vpn.calls)" -eq 2 ]
    grep -qx 'ensure' "$T/vpn.calls"
    [ -z "$(fp8)" ]
}

@test "tick: provider_check temporary failure (=2) -> keep running, record no rejected fingerprint" {
    echo 2 > "$T/provider_check_rc"
    tick
    [ "$(calls vpn.calls)" -eq 1 ]
    grep -qx 'ensure' "$T/vpn.calls"
    [ -z "$(fp8)" ]
    grep -q '临时失败' "$T/log"
}

@test "tick: old 7-field state file still reads (missing 8th field counts as empty)" {
    echo '0 0 0 0 0 0 0' > "$FREEWRT_WATCHDOG_STATE"
    tick
    [ "$(calls vpn.calls)" -eq 1 ]
}

@test "no arguments also runs one tick; resident loop and self-restart retired (script swaps are freewrt-daemon's fingerprint job)" {
    grep -q '^    cmd_tick$' $W
    ! grep -q 'while true' $W || false
    ! grep -q 'restart_self_if_changed' $W || false
    ! grep -q 'handle_auth_tick' $W || false
}
