#!/usr/bin/env bats
# Extra restart at boot (field-measured): freewrt-daemon's watchdog first beat saw "tunnel not up" and issued a restart;
# 10 s later freewrt-vpn boot() issued another. The second registered as pending and rebuilt everything right after
# the first finished, split routing off about 13 s longer. Both callers only want "the tunnel up" — with a restart
# already running, leave it to that restart and register no pending (ensure). Other callers (region switches, exitsel rechecks, component updates) keep using restart: the rerun is exactly what they want, to pick up new config.

V=files/etc/init.d/freewrt-vpn

setup() {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1 FREEWRT_RESTART_LOCK="$BATS_TEST_TMPDIR/restart.lock" \
        FREEWRT_RESTART_DONE="$BATS_TEST_TMPDIR/restart.done"
}

ens() {
    run sh -c ". $V
        logger() { echo \"\$*\" >> \"\$T/log\"; }
        restart() { echo restart >> \"\$T/calls\"; }
        ensure"
    [ "$status" -eq 0 ]
}

@test "ensure: no restart running -> restarts as usual" {
    ens
    [ "$(cat "$T/calls")" = restart ]
}

@test "ensure: restart running (restart lock held) -> no restart, no pending, one log line only" {
    exec 8>"$FREEWRT_RESTART_LOCK"; flock -n 8
    ens
    exec 8>&-
    [ ! -f "$T/calls" ]
    [ ! -e /var/lock/freewrt-restart.pending ] || [ "$(stat -c %Y /var/lock/freewrt-restart.pending)" -lt "$(date +%s)" ]
    grep -q '交给它' "$T/log"
}

# Second field visit: the watchdog's first beat spent a dozen seconds on DNS healing before judging "tunnel not up";
# at that moment boot()'s restart had just finished and released the lock — everything rebuilt. The judgement was stale: the just-finished run was already raising the tunnel.
@test "ensure: previous restart finished within 30 s -> let it raise the tunnel; do not restart" {
    echo $(( $(date +%s) - 5 )) > "$FREEWRT_RESTART_DONE"
    ens
    [ ! -f "$T/calls" ]
    grep -q '刚做完' "$T/log"
}

@test "ensure: previous restart finished over 30 s ago (it did not raise the tunnel) -> restarts as usual" {
    echo $(( $(date +%s) - 31 )) > "$FREEWRT_RESTART_DONE"
    ens
    [ "$(cat "$T/calls")" = restart ]
}

@test "_restart_locked records the finish time on completion (reruns included)" {
    run sh -c ". $V
        logger() { :; }; stop_service() { :; }; _start_service_procd() { :; }; sleep() { :; }
        RESTART_OWNER=\"\$T/owner\"; RESTART_PENDING=\"\$T/pending\"
        _restart_locked"
    [ "$status" -eq 0 ]
    d=$(cat "$FREEWRT_RESTART_DONE"); [ $(( $(date +%s) - d )) -le 2 ]
}

@test "ensure is a public subcommand; restart/reload share one lock (overridable via FREEWRT_RESTART_LOCK)" {
    grep -qE '^EXTRA_COMMANDS="dnsfix ensure"$' $V
    grep -qF 'RESTART_LOCK="${FREEWRT_RESTART_LOCK:-/var/lock/freewrt-restart.lock}"' $V
    [ "$(grep -c '( _restart_entry ) 8>"$RESTART_LOCK"' $V)" -eq 2 ]
    ! grep -q '8>/var/lock/freewrt-restart.lock' $V || false
}

@test "boot() raises the tunnel with ensure (no longer restart)" {
    body=$(awk '/^boot\(\) \{/{f=1} f{print} f&&/^}/{exit}' $V | grep -vE '^\s*#')
    grep -q '/etc/init.d/freewrt-vpn ensure' <<<"$body"
    ! grep -q 'freewrt-vpn restart' <<<"$body" || false
}

@test "the watchdog's \"tunnel process dead\" branch uses ensure" {
    body=$(awk '/^watchdog_once\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-watchdog | grep -vE '^\s*#')
    blk=$(awk '/VPN stack processes dead/{f=1} f{print} f&&/last_restart=\$now/{exit}' <<<"$body")
    grep -q '"${FREEWRT_VPN_INIT:-/etc/init.d/freewrt-vpn}" ensure' <<<"$blk"
}
