#!/usr/bin/env bats
#
# restart/reload must submit the instance set start_service declares to procd (field failure: after an
# openvpn -> singbox restart, procd still held only the openvpn instance; sing-box never started, the
# singbox branch deleted tun0, and the whole machine lost its network).
#
# Also pins the safety constraint: when start_service returns early (provider gate, site briefly
# unreachable…), the empty instance set must never be submitted — procd receiving an empty set stops every running tunnel.

INIT=files/etc/init.d/freewrt-vpn

body_of() {  # extract a function body, dropping comment lines
    awk "/^$1\\(\\)/,/^}/" "$INIT" | grep -vE '^\s*#'
}

@test "_restart_locked no longer calls start_service bare; it goes through the procd wrapper" {
    body=$(body_of _restart_locked)
    echo "$body" | grep -q '_start_service_procd'
    # After removing the wrapper's name, no start_service call may remain.
    ! echo "$body" | sed 's/_start_service_procd//g' | grep -qw 'start_service' || false
}

@test "restart and reload_service both go through _restart_entry (one shared fix)" {
    body_of restart | grep -q '_restart_entry'
    body_of reload_service | grep -q '_restart_entry'
    body_of _restart_entry | grep -q '_restart_locked'
    ! body_of _restart_entry | grep -qw 'start_service' || false
}

@test "_start_service_procd mirrors rc.common's rc_procd: open(service name, script) -> start_service -> close set" {
    body=$(body_of _start_service_procd)
    echo "$body" | grep -q 'procd_open_service "$(_procd_svc_name)" "$initscript"'
    echo "$body" | grep -q 'procd_close_service set'
    body_of _procd_svc_name | grep -q 'basename "${basescript:-${initscript:-$NAME}}"'
    o=$(echo "$body" | grep -n 'procd_open_service "' | head -1 | cut -d: -f1)
    s=$(echo "$body" | grep -n '^\s*start_service$' | tail -1 | cut -d: -f1)
    c=$(echo "$body" | grep -n 'procd_close_service set' | head -1 | cut -d: -f1)
    [ "$o" -lt "$s" ] && [ "$s" -lt "$c" ]
}

@test "_procd_should_send: submits only when instances were declared" {
    run /bin/sh -c '. files/etc/init.d/freewrt-vpn; _procd_should_send 1'
    [ "$status" -eq 0 ]
    run /bin/sh -c '. files/etc/init.d/freewrt-vpn; _procd_should_send 0'
    [ "$status" -ne 0 ]
    run /bin/sh -c '. files/etc/init.d/freewrt-vpn; _procd_should_send ""'
    [ "$status" -ne 0 ]
}

# Stub functions simulate rc.common with procd.sh loaded, recording call order.
PROCD_STUBS='
    procd_open_service() { echo "OPEN $1 $2" >> "$T/acts"; }
    procd_close_service() { echo "CLOSE $1" >> "$T/acts"; }
    _procd_call() { echo "DISCARD $*" >> "$T/acts"; }
    logger() { :; }
    initscript=/etc/init.d/freewrt-vpn
'

@test "_start_service_procd: start_service early return (rc=1, provider gate / site down) -> no submit, JSON discarded, return code passed through" {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    run /bin/sh -c ". $INIT
        $PROCD_STUBS
        start_service() { echo START >> \$T/acts; return 1; }
        _start_service_procd"
    [ "$status" -eq 1 ]
    [ "$(tr '\n' '|' < "$T/acts")" = "OPEN freewrt-vpn /etc/init.d/freewrt-vpn|START|DISCARD json_cleanup|" ]
}

@test "_start_service_procd: start_service no-op early return (rc=0, stack healthy / another start running) also submits nothing" {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    run /bin/sh -c ". $INIT
        $PROCD_STUBS
        start_service() { echo START >> \$T/acts; return 0; }
        _start_service_procd"
    [ "$status" -eq 0 ]
    ! grep -q CLOSE "$T/acts" || false
    grep -q 'DISCARD json_cleanup' "$T/acts"
}

@test "_start_service_procd: instances declared -> close set is issued after start_service" {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    run /bin/sh -c ". $INIT
        $PROCD_STUBS
        start_service() { echo START >> \$T/acts; FREEWRT_INSTANCES_DECLARED=1; return 0; }
        _start_service_procd"
    [ "$status" -eq 0 ]
    [ "$(tr '\n' '|' < "$T/acts")" = "OPEN freewrt-vpn /etc/init.d/freewrt-vpn|START|CLOSE set|" ]
}

@test "_start_service_procd: the previous round's flag never leaks into the next (cleared every time)" {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    run /bin/sh -c ". $INIT
        $PROCD_STUBS
        FREEWRT_INSTANCES_DECLARED=1
        start_service() { echo START >> \$T/acts; return 1; }
        _start_service_procd"
    [ "$status" -eq 1 ]
    grep -q 'DISCARD json_cleanup' "$T/acts"
    ! grep -q CLOSE "$T/acts" || false
}

@test "real start_service returning early at the provider gate -> through the wrapper, submits no empty instance set" {
    # Run the real start_service (MOCK); stub only the external dependencies before the provider gate:
    # front-door pgrep always "not running", config_* no-ops, provider_ready fails.
    # start_service hard-codes exec 7>/var/lock/freewrt-start.lock.
    [ -w /var/lock ] || skip "/var/lock is not writable"
    existed=0; [ -e /var/lock/freewrt-start.lock ] && existed=1
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    run /bin/sh -c ". $INIT
        $PROCD_STUBS
        pgrep() { return 1; }
        flock() { return 0; }
        config_load() { :; }; config_get() { :; }; config_get_bool() { :; }
        provider_ready() { echo PROVIDER_FAIL >> \$T/acts; return 1; }
        _start_service_procd 7>\$T/start.lock"
    [ "$status" -eq 1 ]
    [ "$existed" = 1 ] || rm -f /var/lock/freewrt-start.lock
    [ "$(tr '\n' '|' < "$T/acts")" = "OPEN freewrt-vpn /etc/init.d/freewrt-vpn|PROVIDER_FAIL|DISCARD json_cleanup|" ]
}

@test "_start_service_procd: outside rc.common (no procd functions) calls start_service directly as before" {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    run /bin/sh -c ". $INIT
        start_service() { echo START >> \$T/acts; return 3; }
        _start_service_procd"
    [ "$status" -eq 3 ]
    [ "$(cat "$T/acts")" = "START" ]
}

@test "_restart_locked + pending coalescing: every round opens/starts/closes on its own; stop timing unchanged" {
    export T="$BATS_TEST_TMPDIR" FREEWRT_VPN_MOCK=1
    touch "$T/pending"
    run /bin/sh -c ". $INIT
        $PROCD_STUBS
        RESTART_OWNER=\$T/owner
        RESTART_PENDING=\$T/pending
        sleep() { echo SLEEP >> \$T/acts; }
        stop_service() { echo STOP >> \$T/acts; }
        start_service() { echo START >> \$T/acts; FREEWRT_INSTANCES_DECLARED=1; }
        _restart_locked"
    [ "$status" -eq 0 ]
    one="STOP|SLEEP|OPEN freewrt-vpn /etc/init.d/freewrt-vpn|START|CLOSE set|"
    [ "$(tr '\n' '|' < "$T/acts")" = "$one$one" ]
    [ ! -f "$T/pending" ]
}

@test "start_service: every return precedes _retire_other_transports; no early return between there and setting the flag" {
    body=$(body_of start_service)
    retire=$(echo "$body" | grep -n '_retire_other_transports "\$FREEWRT_TRANSPORT"' | cut -d: -f1)
    flag=$(echo "$body" | grep -n 'FREEWRT_INSTANCES_DECLARED=1' | cut -d: -f1)
    last_ret=$(echo "$body" | grep -nw 'return' | tail -1 | cut -d: -f1)
    first_inst=$(echo "$body" | grep -n 'procd_open_instance' | head -1 | cut -d: -f1)
    last_inst=$(echo "$body" | grep -n 'procd_close_instance' | tail -1 | cut -d: -f1)
    [ -n "$retire" ] && [ -n "$flag" ] && [ -n "$last_ret" ]
    [ "$last_ret" -lt "$retire" ]
    [ "$retire" -lt "$first_inst" ]
    [ "$last_inst" -lt "$flag" ]
    # The flag is set to 1 in exactly this one place.
    [ "$(echo "$body" | grep -c 'FREEWRT_INSTANCES_DECLARED=1')" -eq 1 ]
}

# OpenVPN is the only main tunnel now: what remains to remove is pre-upgrade instances of cancelled transports.
@test "_stale_instances: before starting OpenVPN, removes cancelled transports' installed instances, never its own" {
    run /bin/sh -c '. files/etc/init.d/freewrt-vpn; _stale_instances openvpn'
    [ "$output" = "singbox hysteria tun2socks" ]
}

# Stubs for _retire_other_transports: ubus returns a given registry, jsonfilter answers only
# "is this instance registered", pgrep answers from the instances listed in $T/alive.
RETIRE_STUBS='
    FREEWRT_VPN_MOCK=0
    logger() { :; }
    sleep() { :; }
    kill() { echo "KILL $*" >> "$T/acts"; }
    ubus() { cat "$T/registered"; }
    jsonfilter() { inst=$(echo "$2" | sed -n "s/.*instances\[.\([a-z0-9]*\).\].*/\1/p"); grep -qx "$inst" "$T/registered" && echo true; return 0; }
    procd_kill() { echo "PROCD_KILL $1 $2" >> "$T/acts"; sed -i "/^$2\$/d" "$T/alive"; }
    pgrep() { for i in $(cat "$T/alive"); do [ "$2" = "$(_instance_pattern "$i")" ] && { echo 4242; return 0; }; done; return 1; }
    initscript=/etc/init.d/freewrt-vpn
'

# sing-box as main tunnel was cancelled: pre-upgrade routers running sing-box still have the singbox instance registered in procd; switching to OpenVPN must remove it.
@test "_retire_other_transports: an installed singbox instance is removed when switching to openvpn" {
    export T="$BATS_TEST_TMPDIR"
    echo singbox > "$T/registered"; echo singbox > "$T/alive"; : > "$T/acts"
    run /bin/sh -c ". $INIT
        $RETIRE_STUBS
        _retire_other_transports openvpn"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/acts")" = "PROCD_KILL freewrt-vpn singbox" ]
}

@test "_retire_other_transports: same-transport restart does nothing (no ubus delete, no kills)" {
    export T="$BATS_TEST_TMPDIR"
    echo openvpn > "$T/registered"; echo openvpn > "$T/alive"; : > "$T/acts"
    run /bin/sh -c ". $INIT
        $RETIRE_STUBS
        _retire_other_transports openvpn"
    [ "$status" -eq 0 ]
    [ ! -s "$T/acts" ]
}

@test "_retire_other_transports: hysteria -> openvpn removes both the hysteria and tun2socks instances" {
    export T="$BATS_TEST_TMPDIR"
    printf 'hysteria\ntun2socks\n' > "$T/registered"; : > "$T/alive"; : > "$T/acts"
    run /bin/sh -c ". $INIT
        $RETIRE_STUBS
        _retire_other_transports openvpn"
    [ "$status" -eq 0 ]
    [ "$(tr '\n' '|' < "$T/acts")" = "PROCD_KILL freewrt-vpn hysteria|PROCD_KILL freewrt-vpn tun2socks|" ]
}

@test "_retire_other_transports: unregistered leftover processes get TERM directly, no procd delete issued" {
    export T="$BATS_TEST_TMPDIR"
    : > "$T/registered"; echo hysteria > "$T/alive"; : > "$T/acts"
    run /bin/sh -c ". $INIT
        $RETIRE_STUBS
        kill() { echo \"KILL \$*\" >> \$T/acts; : > \$T/alive; }
        _retire_other_transports openvpn"
    [ "$(cat "$T/acts")" = "KILL 4242" ]
}

@test "_retire_other_transports: under MOCK, procd is untouched" {
    run /bin/sh -c 'FREEWRT_VPN_MOCK=1; . files/etc/init.d/freewrt-vpn
        ubus() { echo CALLED; }; _retire_other_transports openvpn'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "procd_kill is called in a subshell (otherwise json_init clobbers the instance set being assembled)" {
    body_of _retire_instance | grep -q '( procd_kill "\$svc" "\$inst" )'
}
