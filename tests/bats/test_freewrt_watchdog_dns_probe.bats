#!/usr/bin/env bats
# Watchdog DNS probe: tell "dnsmasq hung" apart from "dnsmasq's default upstream unreachable".
#
# Field case (outbound direction): the mesh default route carried the ISP resolver (dnsmasq's default
# upstream) abroad; everything timed out and dnsmasq stopped answering at its concurrency cap. The watchdog's
# Layer 1 probed tunnel/mesh DNS (fine) and Layer 2 probed dnsmasq (down), misjudging it as a dnsmasq hang
# and restarting dnsmasq forever without effect. Fix: on Layer-2 failure, probe the default upstream directly
# first (the uci server entry without '#'); if it is down too, it is an upstream routing problem — do not restart dnsmasq; if it answers while dnsmasq does not, dnsmasq truly hung.

W=files/usr/sbin/freewrt-watchdog

setup() {
    export T="$BATS_TEST_TMPDIR" FREEWRT_WATCHDOG_MOCK=1
    : > "$T/log"
    printf 'server=/google.com/10.99.0.53#53\n' > "$T/gfwlist.conf"
}

# Run one check_and_heal_dns round. Stub controls via environment:
#   TEST_UCI_SERVER  return value of uci dhcp.@dnsmasq[0].server
#   TEST_NS_FAIL     space-separated target IPs nslookup must fail on
#   TEST_DNSMASQ_FAILS  initial dnsmasq_fails
heal() {
    run sh -c "
        . $W
        log() { echo \"\$*\" >> \"$T/log\"; }
        is_stack_running() { return 1; }
        GFWLIST_CONF=\"$T/gfwlist.conf\"
        uci() {
            case \"\$*\" in
                *'dhcp.@dnsmasq[0].server'*) printf '%s\n' \"\$TEST_UCI_SERVER\" ;;
            esac
            return 0
        }
        nslookup() {
            # The last argument is the target resolver.
            for a in \"\$@\"; do target=\"\$a\"; done
            case \" \$TEST_NS_FAIL \" in
                *\" \$target \"*) return 1 ;;
            esac
            return 0
        }
        now=1000000
        last_un_dns_restart=0
        last_dnsm_restart=0
        un_dns_fails=0
        dnsmasq_fails=\${TEST_DNSMASQ_FAILS:-0}
        check_and_heal_dns
        echo \"dnsmasq_fails=\$dnsmasq_fails\"
    "
    [ "$status" -eq 0 ]
}

@test "watchdog: dnsmasq silent and default upstream unreachable too -> upstream routing problem; dnsmasq not restarted" {
    # Outbound direction: default upstream = ISP resolver 203.0.113.53; tunnel landing point carries '#' in uci server.
    # Layer 1 probes 10.99.0.53 (answers); dnsmasq (127.0.0.1) silent; default upstream 203.0.113.53 silent too.
    TEST_UCI_SERVER='203.0.113.53 10.99.0.53#53' \
    TEST_NS_FAIL='127.0.0.1 203.0.113.53' \
    TEST_DNSMASQ_FAILS=2 heal
    grep -q '默认上游 203.0.113.53 也不可达' "$T/log"
    grep -q '不重启 dnsmasq' "$T/log"
    ! grep -q 'dnsmasq unresponsive' "$T/log" || false
    # Not counted as a dnsmasq failure (not its fault); the counter resets.
    grep -qx 'dnsmasq_fails=0' <<<"$output"
}

@test "watchdog: default upstream answers, dnsmasq silent -> truly hung; dnsmasq restarted as before" {
    TEST_UCI_SERVER='203.0.113.53 10.99.0.53#53' \
    TEST_NS_FAIL='127.0.0.1' \
    TEST_DNSMASQ_FAILS=2 heal
    ! grep -q '默认上游.*也不可达' "$T/log" || false
    grep -q 'dnsmasq unresponsive' "$T/log"
}

@test "watchdog: inbound direction has no default upstream (upstream is the tunnel DNS) -> original logic restarts dnsmasq" {
    TEST_UCI_SERVER='172.31.0.1#53' \
    TEST_NS_FAIL='127.0.0.1' \
    TEST_DNSMASQ_FAILS=2 heal
    ! grep -q '默认上游.*也不可达' "$T/log" || false
    grep -q 'dnsmasq unresponsive' "$T/log"
}

@test "watchdog: dnsmasq answering normally -> default upstream not probed, no failure recorded" {
    TEST_UCI_SERVER='203.0.113.53 10.99.0.53#53' \
    TEST_NS_FAIL='' \
    TEST_DNSMASQ_FAILS=2 heal
    grep -qx 'dnsmasq_fails=0' <<<"$output"
    ! grep -q 'dnsmasq unresponsive' "$T/log" || false
    ! grep -q '也不可达' "$T/log" || false
}
