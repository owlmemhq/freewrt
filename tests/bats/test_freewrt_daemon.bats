#!/usr/bin/env bats
# freewrt-daemon: the router's only resident daemon (the five former residents, watchdog included, merged into one).

D=files/usr/sbin/freewrt-daemon

setup() {
    export T="$BATS_TEST_TMPDIR"
    s="$T/sbin"; i="$T/initd"; b="$T/bin"; mkdir -p "$s" "$i" "$b"
    for n in freewrt-watchdog freewrt-rmesh freewrt-assist freewrt-sta-keepalive check-update; do
        printf '#!/bin/sh\necho "%s $*" >> "$T/calls"\n' "$n" > "$s/$n"
    done
    printf '#!/bin/sh\n:\n' > "$T/easytier-core"
    printf '#!/bin/sh\necho "$*" >> "$T/logger.log"\n' > "$b/logger"
    cat > "$b/uci" <<'STUB'
#!/bin/sh
case "$*" in
    *freewrt.main.watchdog*) [ -f "$T/watchdog_enabled" ] && cat "$T/watchdog_enabled" && exit 0; exit 1 ;;
    *freewrt.update.url*) [ -f "$T/update_url" ] && cat "$T/update_url" && exit 0; exit 1 ;;
esac
exit 1
STUB
    printf '#!/bin/sh\necho "$*" >> "$T/ubus.calls"\ncase "$*" in "call service list"*) cat "$T/svc.json" 2>/dev/null ;; esac\n' > "$b/ubus"
    chmod +x "$s"/* "$b"/* "$T/easytier-core"
    cp $D "$s/freewrt-daemon"
    mkdir -p "$T/tickd"
    printf '#!/bin/sh\necho "tickd $*" >> "$T/calls"\n' > "$T/tickd/10-provider"; chmod +x "$T/tickd/10-provider"
    printf '#!/bin/sh\necho "tickd-off $*" >> "$T/calls"\n' > "$T/tickd/20-off"
    echo pub > "$T/update.pub"
    echo https://example.invalid/updates > "$T/update_url"
    export PATH="$b:$PATH" FREEWRT_DAEMON_RUN="$T/run" FREEWRT_DAEMON_SBIN="$s" FREEWRT_DAEMON_INITD="$i" FREEWRT_DAEMON_ET="$T/easytier-core" \
        FREEWRT_DAEMON_TICKD="$T/tickd" FREEWRT_UPDATE_PUB="$T/update.pub"
}

once() { run sh $D once; [ "$status" -eq 0 ]; }
called() { local n; n=$(grep -c "^$1 " "$T/calls" 2>/dev/null); echo "${n:-0}"; }

@test "one beat: every core tick is called (each decides by its own timestamps), tick.d runs every beat, check-update once a day; the core no longer drives freewrt-assist" {
    start=$(date +%s)
    once
    # Fast ticks must not be slowed by the timeout guard (waiting out 1 s each would add 5 s a beat); the guard's sleep must not linger.
    [ $(( $(date +%s) - start )) -le 2 ]
    ! pgrep -f '^sleep (60|120|180)$' >/dev/null || false
    [ "$(called freewrt-watchdog)" -eq 1 ]; grep -q '^freewrt-watchdog tick$' "$T/calls"
    [ "$(called freewrt-rmesh)" -eq 1 ];      grep -q '^freewrt-rmesh tick$' "$T/calls"
    [ "$(called freewrt-sta-keepalive)" -eq 1 ]; grep -q '^freewrt-sta-keepalive tick$' "$T/calls"
    [ "$(called freewrt-assist)" -eq 0 ]
    [ "$(called tickd)" -eq 1 ]
    [ "$(called check-update)" -eq 1 ]
    once
    [ "$(called freewrt-watchdog)" -eq 2 ]
    [ "$(called freewrt-rmesh)" -eq 2 ]
    [ "$(called freewrt-sta-keepalive)" -eq 2 ]
    [ "$(called tickd)" -eq 2 ]
    [ "$(called check-update)" -eq 1 ]
    echo $(( $(date +%s) - 86401 )) > "$T/run/update.last"
    once
    [ "$(called check-update)" -eq 2 ]
}

@test "watchdog off switch: uci freewrt.main.watchdog=0 -> watchdog not called (troubleshooting must really turn it off)" {
    echo 0 > "$T/watchdog_enabled"
    once
    [ "$(called freewrt-watchdog)" -eq 0 ]
    [ "$(called freewrt-rmesh)" -eq 1 ]
}

@test "update channel unconfigured (empty url or missing public key) -> check-update not called" {
    rm "$T/update_url"
    once
    [ "$(called check-update)" -eq 0 ]
    echo https://example.invalid/updates > "$T/update_url"
    rm "$T/update.pub"
    once
    [ "$(called check-update)" -eq 0 ]
}

@test "models without easytier-core do not call freewrt-rmesh (same test as the freewrt-rmesh init)" {
    rm "$T/easytier-core"
    once
    [ "$(called freewrt-rmesh)" -eq 0 ]
}

@test "a tick hangs: killed on timeout and logged; the rest of the beat still runs" {
    printf '#!/bin/sh\necho "freewrt-watchdog $*" >> "$T/calls"\nexec sleep 100\n' > "$T/sbin/freewrt-watchdog"
    start=$(date +%s)
    run env FREEWRT_DAEMON_TO_WATCHDOG=1 sh $D once
    [ "$status" -eq 0 ]
    [ $(( $(date +%s) - start )) -le 4 ]
    grep -q 'freewrt-watchdog tick 超过 1s' "$T/logger.log"
    [ "$(called freewrt-rmesh)" -eq 1 ]
    ! pgrep -f 'sleep 100' >/dev/null || { pkill -f 'sleep 100'; false; }
}

@test "tick.d script hangs: per-run cap (1 s in tests) kills it and logs" {
    printf '#!/bin/sh\necho "tickd $*" >> "$T/calls"\nexec sleep 100\n' > "$T/tickd/10-provider"
    run env FREEWRT_DAEMON_TO_TICKD=1 sh $D once
    [ "$status" -eq 0 ]
    grep -q '超过 1s' "$T/logger.log"
    ! pgrep -f 'sleep 100' >/dev/null || { pkill -f 'sleep 100'; false; }
}

@test "retire_old: old resident daemons' inits are all stopped + disabled; rmesh loses only its loop instance (easytier untouched)" {
    for n in freewrt-assist freewrt-sta-keepalive freewrt-auth freewrt-update; do
        printf '#!/bin/sh\necho "%s $1" >> "$T/init.calls"\n' "$n" > "$T/initd/$n"; chmod +x "$T/initd/$n"
    done
    echo '{"freewrt-rmesh":{"instances":{"loop":{"running":true},"easytier":{"running":true}}}}' > "$T/svc.json"
    run env FREEWRT_DAEMON_MOCK=1 sh -c ". $D; retire_old"
    [ "$status" -eq 0 ]
    for n in freewrt-assist freewrt-sta-keepalive freewrt-auth freewrt-update; do
        grep -qx "$n stop" "$T/init.calls"
        grep -qx "$n disable" "$T/init.calls"
    done
    grep -q 'call service delete {"name":"freewrt-rmesh","instance":"loop"}' "$T/ubus.calls"
    ! grep -q 'easytier' <(grep delete "$T/ubus.calls") || false
}

@test "retire_old: init present but already disabled and not running (retired last time) -> no stop/disable again, no log spam" {
    for n in freewrt-assist freewrt-sta-keepalive freewrt-auth freewrt-update; do
        printf '#!/bin/sh\necho "%s $1" >> "$T/init.calls"\ncase "$1" in enabled|running) exit 1 ;; esac\n' "$n" > "$T/initd/$n"; chmod +x "$T/initd/$n"
    done
    echo '{"freewrt-rmesh":{"instances":{"easytier":{"running":true}}}}' > "$T/svc.json"
    run env FREEWRT_DAEMON_MOCK=1 sh -c ". $D; retire_old"
    ! grep -qE ' (stop|disable)$' "$T/init.calls" || false
    [ ! -f "$T/logger.log" ]
}

@test "retire_old: already retired (no init, no loop instance) -> does nothing" {
    echo '{"freewrt-rmesh":{"instances":{"easytier":{"running":true}}}}' > "$T/svc.json"
    run env FREEWRT_DAEMON_MOCK=1 sh -c ". $D; retire_old"
    [ "$status" -eq 0 ]
    [ ! -f "$T/init.calls" ]
    ! grep -q delete "$T/ubus.calls" || false
}

@test "fingerprint: changes only when its own script changes (ticks are fresh processes and run new code anyway)" {
    run env FREEWRT_DAEMON_MOCK=1 sh -c ". $D; fp"
    a=$output
    echo '# changed' >> "$T/sbin/freewrt-daemon"
    run env FREEWRT_DAEMON_MOCK=1 sh -c ". $D; fp"
    [ -n "$a" ] && [ "$output" != "$a" ]
}

@test "main loop: fingerprint compared after every beat; changed -> exec self; sleep 10 between beats" {
    body=$(awk '/^main\(\) \{/{f=1} f{print} f&&/^}/{exit}' $D | grep -vE '^\s*#')
    grep -q 'retire_old' <<<"$body"
    # Exec via /bin/sh: reload works even if the script lost its exec bit (field case: cp landing as 644 made exec fail with Permission denied and the daemon vanished).
    grep -q '\[ "$(fp)" != "$base" \] && { log .*; exec /bin/sh "$SELF"; }' <<<"$body"
    grep -q 'sleep "$BEAT"' <<<"$body"
    grep -q '^BEAT=10$' $D
}

# ── Wiring: procd init, freewrt-vpn raising it, first-boot enable, freewrt-rmesh without a loop instance ──

V=files/etc/init.d/freewrt-vpn

@test "init: procd single instance running /usr/sbin/freewrt-daemon, unlimited respawn" {
    f=files/etc/init.d/freewrt-daemon
    grep -qx 'USE_PROCD=1' $f
    grep -qx 'START=98' $f
    grep -q 'procd_set_param command /bin/sh /usr/sbin/freewrt-daemon$' $f
    grep -q 'procd_set_param respawn 3600 5 0' $f
}

@test "freewrt-vpn ensure_daemon: enables when not enabled, starts when not running" {
    printf '#!/bin/sh\necho "$1" >> "$T/d.calls"\ncase "$1" in enabled|running) exit 1 ;; esac\n' > "$T/initd/freewrt-daemon"
    chmod +x "$T/initd/freewrt-daemon"
    run env FREEWRT_VPN_MOCK=1 FREEWRT_DAEMON_INIT="$T/initd/freewrt-daemon" sh -c ". $V; ensure_daemon"
    [ "$status" -eq 0 ]
    [ "$(tr '\n' ' ' < "$T/d.calls")" = "enabled enable running start " ]
}

@test "freewrt-vpn ensure_daemon: already enabled and running -> touches nothing" {
    printf '#!/bin/sh\necho "$1" >> "$T/d.calls"\nexit 0\n' > "$T/initd/freewrt-daemon"; chmod +x "$T/initd/freewrt-daemon"
    run env FREEWRT_VPN_MOCK=1 FREEWRT_DAEMON_INIT="$T/initd/freewrt-daemon" sh -c ". $V; ensure_daemon"
    [ "$(tr '\n' ' ' < "$T/d.calls")" = "enabled running " ]
}

@test "freewrt-vpn start_service: ensure_daemon right after taking the start lock — before the already-running no-op and the provider gate; no longer manages freewrt-assist" {
    body=$(awk '/^start_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' $V | grep -vE '^\s*#')
    ed=$(grep -n '^\s*ensure_daemon$' <<<"$body" | head -1 | cut -d: -f1)
    lk=$(grep -n 'flock -n 7' <<<"$body" | head -1 | cut -d: -f1)
    noop=$(grep -n 'already up, no-op' <<<"$body" | head -1 | cut -d: -f1)
    ca=$(grep -n 'if ! provider_ready' <<<"$body" | head -1 | cut -d: -f1)
    [ -n "$ed" ] && [ "$lk" -lt "$ed" ] && [ "$ed" -lt "$noop" ] && [ "$ed" -lt "$ca" ]
    ! grep -q 'freewrt-assist' <<<"$body" || false
}

@test "freewrt-daemon is enabled from first boot (remote help cannot wait for a login)" {
    [ -f files/etc/uci-defaults/36-enable-daemon ]
    grep -q '^/etc/init.d/freewrt-daemon enable' files/etc/uci-defaults/36-enable-daemon
}

@test "freewrt-rmesh init declares no loop instance; the retrier is freewrt-daemon's rmesh tick (present on every path, independent of resolve success)" {
    body=$(awk '/^start_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-rmesh | grep -vE '^\s*#')
    ! grep -q 'procd_open_instance loop' <<<"$body" || false
    ! grep -q 'freewrt-rmesh loop' <<<"$body" || false
}

# Old inits still get called (LuCI is not on the component channel, so installed machines cannot be changed).
# procd starts disabled services anyway — unmodified, the old resident daemon would come back. So every old
# init's start now only ensures freewrt-daemon is running and declares no procd instance (procd then drops stale instances).
# The freewrt-auth / freewrt-assist inits were deleted with the core cleanup; only sta-keepalive and update remain.
@test "old inits (sta-keepalive/update) start: only ensure freewrt-daemon, declare no instance" {
    printf '#!/bin/sh\necho "$1" >> "$T/d.calls"\ncase "$1" in enabled|running) exit 1 ;; esac\n' > "$T/initd/freewrt-daemon"
    chmod +x "$T/initd/freewrt-daemon"
    for n in freewrt-sta-keepalive freewrt-update; do
        rm -f "$T/d.calls" "$T/procd.calls"
        run env FREEWRT_DAEMON_INIT="$T/initd/freewrt-daemon" sh -c "
            procd_open_instance() { echo open >> \"\$T/procd.calls\"; }
            procd_set_param() { :; }; procd_close_instance() { :; }
            config_load() { :; }; config_get_bool() { eval \$1=1; }
            logger() { :; }
            . files/etc/init.d/$n; start_service"
        [ "$status" -eq 0 ] || { echo "$n rc=$status $output"; false; }
        [ ! -f "$T/procd.calls" ] || { echo "$n still declares an instance"; false; }
        [ "$(tr '\n' ' ' < "$T/d.calls")" = "enabled enable running start " ] || { echo "$n did not ensure the daemon"; false; }
    done
}
