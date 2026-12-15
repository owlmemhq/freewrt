#!/usr/bin/env bats
# Pure logic of freewrt-rmesh: mesh settings only from the freewrt-provider
# mesh JSON (docs/provider.md), peer rendering (hop ports), procd instance
# re-declaration, etc. With FREEWRT_RMESH_MOCK=1 it can be sourced without
# real network/procd actions; provider is fake (FREEWRT_PROVIDER_BIN).

# Fake provider: $1=mesh output file (empty = no output, mesh off) $2=exit code (default 0)
fake_provider() {
    b="$BATS_TEST_TMPDIR/bin-provider"; mkdir -p "$b"
    printf '#!/bin/sh\n[ "$1" = mesh ] || exit 1\ncat "%s"\nexit %s\n' "$1" "${2:-0}" > "$b/freewrt-provider"
    chmod +x "$b/freewrt-provider"
    export FREEWRT_PROVIDER_BIN="$b/freewrt-provider"
}

@test "peers: always random high ports -- every standard port becomes a random high port" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; render_peers "tcp://cn2.example.com:21480 udp://jp5.example.com:21480 tcp://ca1.example.com:21480"'
    [ "$status" -eq 0 ]
    set -- $output
    [ "$#" -eq 3 ]
    [[ "$1" =~ ^tcp://cn2\.example\.com:65[0-4][0-9][0-9]$ ]]
    [[ "$2" =~ ^udp://jp5\.example\.com:65[0-4][0-9][0-9]$ ]]
    [[ "$3" =~ ^tcp://ca1\.example\.com:65[0-4][0-9][0-9]$ ]]
    [[ "$output" != *":21480"* ]]
}

@test "peers: IPv6 literal addresses also get random high ports; other ports unchanged" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; render_peers "tcp://[2402:4e00::1]:21480 udp://[2001:310:6000:f::931b:1]:21480 tcp://x.example:11010"'
    set -- $output
    [[ "$1" =~ ^tcp://\[2402:4e00::1\]:65[0-4][0-9][0-9]$ ]]
    [[ "$2" =~ ^udp://\[2001:310:6000:f::931b:1\]:65[0-4][0-9][0-9]$ ]]
    [ "$3" = "tcp://x.example:11010" ]
}

@test "peers: repeated renders stay in the high range (random, not fixed)" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; for i in 1 2 3 4 5 6 7 8 9 10; do render_peers "tcp://cn2.example.com:21480"; done'
    [ "$status" -eq 0 ]
    for l in "${lines[@]}"; do
        p=${l##*:}
        [ "$p" -ge 65000 ] && [ "$p" -le 65499 ]
    done
    [ "$(printf '%s\n' "${lines[@]}" | sort -u | wc -l)" -gt 1 ]
}

@test "minor: empty peers array makes peers_list print empty (init.d declares no easytier instance)" {
    r="$BATS_TEST_TMPDIR/run-emptypeers"
    mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"s","peers":[]}' > "$r/rmesh-effective.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; peers_list'
    [ "$status" -eq 0 ]
    [ "$output" = "" ]
}

# -- unavailable status: keep last good config, not disabled --

@test "secret_hash_of is pure: same secret, same hash, writes nothing" {
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$BATS_TEST_TMPDIR/run-hashpure"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; secret_hash_of s1'
    h1="$output"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; secret_hash_of s1'
    [ "$output" = "$h1" ]
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; secret_hash_of s2'
    [ "$output" != "$h1" ]
    [ ! -e "$BATS_TEST_TMPDIR/run-hashpure/secret.sha" ]
}

@test "fix1: failed reconcile does not persist new hash; next round retries restart" {
    r="$BATS_TEST_TMPDIR/run-reconcile-fail"
    mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"s-new","peers":[],"ipv4":"10.99.1.5/16","exit":false}' > "$BATS_TEST_TMPDIR/mesh-reconcile-fail.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh-reconcile-fail.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '
        . files/usr/sbin/freewrt-rmesh
        reconcile_via_init() { echo "attempt" >> "$RUN/attempts.log"; return 1; }
        cmd_loop_tick_slow
    '
    [ -f "$r/attempts.log" ]
    [ ! -f "$r/secret.sha" ]
    # Another round: triggers again (last time never persisted)
    run /bin/sh -c '
        . files/usr/sbin/freewrt-rmesh
        reconcile_via_init() { echo "attempt" >> "$RUN/attempts.log"; return 1; }
        cmd_loop_tick_slow
    '
    [ "$(wc -l < "$r/attempts.log")" -eq 2 ]
}

@test "fix1: new hash persisted only after successful reconcile; no repeat after" {
    r="$BATS_TEST_TMPDIR/run-reconcile-ok"
    mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"s-new","peers":[],"ipv4":"10.99.1.5/16","exit":false}' > "$BATS_TEST_TMPDIR/mesh-reconcile-ok.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh-reconcile-ok.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '
        . files/usr/sbin/freewrt-rmesh
        reconcile_via_init() { echo "attempt" >> "$RUN/attempts.log"; return 0; }
        cmd_loop_tick_slow
    '
    [ -f "$r/secret.sha" ]
    [ "$(wc -l < "$r/attempts.log")" -eq 1 ]
    # Same secret another round: must not trigger reconcile again
    run /bin/sh -c '
        . files/usr/sbin/freewrt-rmesh
        reconcile_via_init() { echo "attempt" >> "$RUN/attempts.log"; return 0; }
        cmd_loop_tick_slow
    '
    [ "$(wc -l < "$r/attempts.log")" -eq 1 ]
}

@test "hardware fix: cmd_v6 nft table has no same-line rule-} form (nft needs newline/semicolon before })" {
    body=$(awk '/^table inet freewrt_rmesh_v6 \{$/{f=1} f&&/^EOF$/{exit} f' files/usr/sbin/freewrt-rmesh)
    [ -n "$body" ]
    run grep -nE '[^{[:space:];][[:space:]]*\}[[:space:]]*$' <<<"$body"
    [ "$status" -ne 0 ]
}

@test "hardware fix: ucode must not use uloop.run(timeout) -- returns at once, no callbacks, requests silently fail" {
    hits=$(grep -rnE 'uloop\.run\([^)]' files/usr/share/freewrt/ | grep -vE ':[0-9]+:[[:space:]]*//' || true)
    [ -z "$hits" ]
    grep -q 'uloop.timer(20000' files/usr/share/freewrt/rmesh-http.uc
}

@test "hardware fix: boot() starts tunnel via ensure (procd submit); provider not ready does not start" {
    body=$(awk '/^boot\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    [ -n "$body" ]
    # boot() calls ensure (no new todo if restart already running); ensure
    # still lands on restart, the same procd submit path
    grep -q '/etc/init.d/freewrt-vpn ensure' <<<"$body"
    en=$(awk '/^ensure\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn | grep -vE '^\s*#')
    grep -qE '^\s+restart$' <<<"$en"
    ! grep -q 'start_service' <<<"$en" || false
    ! grep -qE '^[[:space:]]*start_service[[:space:]]*$' <<<"$body" || false
    grep -q 'provider_ready || exit 0' <<<"$body"
    ! grep -q 'freewrt-auth' <<<"$body" || false
}

@test "hardware fix: start_service retires this transport old instance before deleting tun0" {
    body=$(awk '/^start_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    retire=$(grep -n '_retire_instance "\$FREEWRT_TRANSPORT"' <<<"$body" | head -1 | cut -d: -f1)
    del=$(grep -n 'ip link delete tun0' <<<"$body" | head -1 | cut -d: -f1)
    [ -n "$retire" ] && [ -n "$del" ]
    [ "$retire" -lt "$del" ]
}

# Fake uci: set writes a state file, get reads it; other subcommands only log.
_fake_uci() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/uci" <<'SH'
#!/bin/sh
st="$UCI_STATE"; [ "$1" = "-q" ] && shift
echo "$*" >> "$st.log"
case "$1" in
  get) v=$(grep -F "$2=" "$st" 2>/dev/null | tail -1); [ -n "$v" ] || exit 1; echo "${v#*=}" ;;
  set) echo "$2" | grep -q = && echo "$2" | sed "s/'//g" >> "$st" ;;
esac
exit 0
SH
    chmod +x "$BATS_TEST_TMPDIR/bin/uci"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH" UCI_STATE="$BATS_TEST_TMPDIR/uci.state"
    : > "$UCI_STATE"
}

@test "hardware fix: ensure_mesh_fw creates rmesh zone (reject in, no forward) + ping; second call no change" {
    _fake_uci
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "changed" ]
    grep -qx 'firewall.rmesh=zone' "$UCI_STATE"
    grep -qx 'firewall.rmesh.input=REJECT' "$UCI_STATE"
    grep -qx 'firewall.rmesh.forward=REJECT' "$UCI_STATE"
    grep -qx 'firewall.rmesh_ping.icmp_type=echo-request' "$UCI_STATE"
    grep -q '^add_list firewall.rmesh.device=et-mesh' "$UCI_STATE.log"
    grep -q '^commit firewall' "$UCI_STATE.log"
    : > "$UCI_STATE.log"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "unchanged" ]
    ! grep -q '^commit' "$UCI_STATE.log" || false
}

@test "hardware fix: init.d calls fw when starting mesh" {
    grep -q '/usr/sbin/freewrt-rmesh fw' files/etc/init.d/freewrt-rmesh
}

@test "hardware fix: every tun0 deletion in start_service is after both retires" {
    body=$(awk '/^start_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    other=$(grep -n '_retire_other_transports "\$FREEWRT_TRANSPORT"' <<<"$body" | head -1 | cut -d: -f1)
    own=$(grep -n '_retire_instance "\$FREEWRT_TRANSPORT"' <<<"$body" | head -1 | cut -d: -f1)
    first_del=$(grep -nE '^[[:space:]]*ip link delete tun0' <<<"$body" | head -1 | cut -d: -f1)
    [ -n "$other" ] && [ -n "$own" ] && [ -n "$first_del" ]
    [ "$other" -lt "$own" ] && [ "$own" -lt "$first_del" ]
}

@test "hardware fix: stop_service retires all tunnel instances via procd, then kill and delete tun0" {
    body=$(awk '/^stop_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    retire=$(grep -n '_retire_instance "\$inst"' <<<"$body" | head -1 | cut -d: -f1)
    kill_hy=$(grep -n 'killall hysteria' <<<"$body" | head -1 | cut -d: -f1)
    del=$(grep -nE '^[[:space:]]*ip link delete tun0' <<<"$body" | head -1 | cut -d: -f1)
    grep -q 'for inst in singbox openvpn hysteria tun2socks' <<<"$body"
    [ "$retire" -lt "$kill_hy" ] && [ "$retire" -lt "$del" ]
}

@test "hardware fix: easytier ET_IPV4 carries /16 (same subnet as nodes, else node packets fall into tun0)" {
    grep -q 'ET_IPV4="${1%%/\*}/16"' files/etc/init.d/freewrt-rmesh
    run /bin/sh -c 'set -- 10.99.1.1; echo "${1%%/*}/16"; set -- 10.99.1.1/24; echo "${1%%/*}/16"'
    [ "${lines[0]}" = "10.99.1.1/16" ]
    [ "${lines[1]}" = "10.99.1.1/16" ]
}

# -- Hop ports + standard-port protection (random high ports; standard port not exposed) --

@test "hop: table redirects WAN high ports to mesh port; mesh port accepts only dnat/replies, drops rest" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_nft_text eth0'
    [ "$status" -eq 0 ]
    grep -q '^table inet freewrt_rmesh_hop$' <<<"$output"
    grep -q '^delete table inet freewrt_rmesh_hop$' <<<"$output"
    grep -q 'iifname "eth0" meta l4proto { tcp, udp } th dport 65000-65499 redirect to :21480' <<<"$output"
    grep -q 'type filter hook input priority filter - 20; policy accept;' <<<"$output"
    grep -q 'iif "lo" accept' <<<"$output"
    grep -q 'th dport 21480 ct status dnat accept' <<<"$output"
    grep -q 'th dport 21480 ct state established,related accept' <<<"$output"
    grep -q 'th dport 21480 counter drop' <<<"$output"
    # drop must come after both accepts
    a=$(grep -n 'ct status dnat accept' <<<"$output" | cut -d: -f1)
    d=$(grep -n 'counter drop' <<<"$output" | cut -d: -f1)
    [ "$a" -lt "$d" ]
}

@test "hop: table text has no same-line rule-} form (nft needs newline/semicolon before })" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_nft_text eth0'
    run grep -nE '[^{[:space:];][[:space:]]*\}[[:space:]]*$' <<<"$output"
    [ "$status" -ne 0 ]
}

@test "hop: init.d hop on after v6 on; hop off on resolve failure and stop" {
    f=files/etc/init.d/freewrt-rmesh
    on=$(grep -n '/usr/sbin/freewrt-rmesh hop on' "$f" | cut -d: -f1)
    v6on=$(grep -n '/usr/sbin/freewrt-rmesh v6 on' "$f" | cut -d: -f1)
    [ -n "$on" ] && [ "$on" -gt "$v6on" ]
    [ "$(grep -c '/usr/sbin/freewrt-rmesh hop off' "$f")" -eq 2 ]
    stop=$(awk '/^stop_service\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$f")
    grep -q '/usr/sbin/freewrt-rmesh hop off' <<<"$stop"
    grep -q 'hop) cmd_hop "$2" ;;' files/usr/sbin/freewrt-rmesh
}

@test "hop: v6 table no longer bare-allows mesh port; outbound no longer allows its dport" {
    body=$(awk '/^table inet freewrt_rmesh_v6 \{$/{f=1} f&&/^EOF$/{exit} f' files/usr/sbin/freewrt-rmesh)
    [ -n "$body" ]
    grep -q 'th dport 21480 ct status dnat accept' <<<"$body"
    ! grep -qE 'th dport 21480 accept$' <<<"$body" || false
    ! grep -qE 'dport \{ *21480' <<<"$body" || false
    grep -q 'th dport 65000-65499 accept' <<<"$body"
    grep -q 'th sport 21480 accept' <<<"$body"
}

@test "hop: router sets no mapped-listeners (public address behind NAT unknown)" {
    ! grep -q 'mapped-listeners' files/etc/init.d/freewrt-rmesh files/usr/sbin/freewrt-rmesh || false
}

# -- legacy heartbeat section --

@test "own traffic: EasyTier has no --bind-device (routing decides exit)" {
    ! grep -q -- '--bind-device' files/etc/init.d/freewrt-rmesh || false
}

@test "own traffic: hop_mark_nft_text marks service traffic for WAN (0x200) by cgroup" {
    export FREEWRT_RMESH_MOCK=1
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_mark_nft_text'
    [ "$status" -eq 0 ]
    [[ "$output" == *"table inet freewrt_rmesh_hop"* ]]
    [[ "$output" == *"type route hook output priority mangle - 5"* ]]
    [[ "$output" == *'socket cgroupv2 level 2 "services/freewrt-rmesh" meta mark set 0x00000200'* ]]
    # nft needs newline/semicolon before } (hit on hardware)
    ! grep -nE '[^{[:space:];][[:space:]]*\}[[:space:]]*$' <<<"$output" || false
}

@test "own traffic: cmd_hop on adds mark chain separately; missing kmod-nft-socket only warns" {
    fb="$BATS_TEST_TMPDIR/bin"; mkdir -p "$fb"
    # nft stub: both texts share the table name; tell apart by content --
    # main table has replace header, mark chain has socket cgroupv2 and always fails
    cat > "$fb/nft" <<'STUB'
#!/bin/sh
body=$(cat)
case "$body" in
    *"socket cgroupv2"*) echo mark >> "$T/nft.calls"; exit 1 ;;
    *"delete table inet freewrt_rmesh_hop"*) echo main >> "$T/nft.calls" ;;
    *) echo other >> "$T/nft.calls" ;;
esac
exit 0
STUB
    printf '#!/bin/sh
echo "default via 1.1.1.1 dev wan0"
' > "$fb/ip"
    printf '#!/bin/sh
echo "$*" >> "$T/logger.log"
' > "$fb/logger"
    chmod +x "$fb"/*
    export FREEWRT_RMESH_MOCK=1
    run env PATH="$fb:$PATH" T="$BATS_TEST_TMPDIR" /bin/sh -c '. files/usr/sbin/freewrt-rmesh; cmd_hop on'
    [ "$status" -eq 0 ]
    main=$(grep -n '^main$' "$BATS_TEST_TMPDIR/nft.calls" | head -1 | cut -d: -f1)
    mark=$(grep -n '^mark$' "$BATS_TEST_TMPDIR/nft.calls" | head -1 | cut -d: -f1)
    [ -n "$main" ] && [ -n "$mark" ] && [ "$main" -lt "$mark" ]
    grep -q 'kmod-nft-socket' "$BATS_TEST_TMPDIR/logger.log"
}

# Measured: wan6 reported SOLICIT not permitted -- outbound allowed only
# EasyTier/ICMPv6, DHCPv6 client hit our own reject, WAN never got v6.
# Replies go through fw4 default Allow-DHCPv6.
@test "v6: outbound allows DHCPv6 client (udp 546->547), else wan6 gets no address" {
    body=$(awk '/^table inet freewrt_rmesh_v6 \{$/{f=1} f&&/^EOF$/{exit} f' files/usr/sbin/freewrt-rmesh)
    out=$(awk '/chain output/{f=1} f{print} f&&/^\t}/{exit}' <<<"$body")
    grep -q 'udp sport 546 udp dport 547 accept' <<<"$out"
    # Allow must come before the fallback reject
    a=$(grep -n 'udp sport 546 udp dport 547 accept' <<<"$out" | cut -d: -f1)
    r=$(grep -n 'counter reject' <<<"$out" | cut -d: -f1)
    [ "$a" -lt "$r" ]
}

# Exit node order from $RUN/exit-nodes (space-separated) -> --exit-nodes a,b (one arg)
@test "init builds --exit-nodes from \$RUN/exit-nodes (comma-separated); omitted when empty" {
    body=$(awk '/^open_easytier_instance\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-rmesh)
    grep -q '\[ -s "$RUN/exit-nodes" \] && exitnodes="--exit-nodes' <<<"$body"
    grep -q 'easytier-core --latency-first $exitnodes $exitflag $liteflag --dev-name et-mesh' <<<"$body"
    printf '10.99.1.3 10.99.0.1\n' > "$BATS_TEST_TMPDIR/en"
    [ "$(tr -s ' \n' ',' < "$BATS_TEST_TMPDIR/en" | sed 's/^,//; s/,$//')" = "10.99.1.3,10.99.0.1" ]
}

# -- Routers as EasyTier exits + private-network blocking (safety) --
@test "provider exit=true gives easytier --enable-exit-node" {
    body=$(awk '/^open_easytier_instance\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-rmesh)
    grep -q '\[ "$4" = "true" \] && exitflag="--enable-exit-node"' <<<"$body"
    grep -q 'easytier-core --latency-first $exitnodes $exitflag $liteflag --dev-name et-mesh' <<<"$body"
    grep -q 'open_easytier_instance "$ip" "$sec" "$peers" "$exit_on" "$profile"' files/etc/init.d/freewrt-rmesh
}

# Weak devices run lite profile (provider gives profile per device): relay
# only, no hole punching, never an exit, but still joins and can borrow.
@test "lite profile: relay only, no hole punching, forced non-exit" {
    body=$(awk '/^open_easytier_instance\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-rmesh)
    grep -q 'liteflag="--disable-p2p true --disable-udp-hole-punching true"' <<<"$body"
    # Lite must clear exit flag even if provider sent exit=true
    grep -qE 'if \[ "\$5" = lite \]; then' <<<"$body"
    awk '/if \[ "\$5" = lite \]/{f=1} f&&/exitflag=""/{found=1} f&&/^    fi/{exit} END{exit !found}' <<<"$body"
}
@test "lite profile: profile from provider mesh JSON; missing means full" {
    grep -q "profile=\$(/usr/sbin/freewrt-rmesh field 'profile')" files/etc/init.d/freewrt-rmesh
    grep -q '\[ "$profile" = lite \] || profile=full' files/etc/init.d/freewrt-rmesh
}
@test "mesh gate is easytier-core presence, no longer /etc/freewrt_class" {
    grep -q '\[ -x /usr/bin/easytier-core \] || return 0' files/etc/init.d/freewrt-rmesh
    ! grep -q 'cat /etc/freewrt_class 2>/dev/null) = "capable"' files/etc/init.d/freewrt-rmesh
}
@test "exit proxy must not connect to this router (except 127.0.0.1:53) or private nets (mesh excepted)" {
    export FREEWRT_RMESH_MOCK=1
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_mark_nft_text'
    c='socket cgroupv2 level 3 "services/freewrt-rmesh/easytier"'
    [[ "$output" == *"$c ip daddr 127.0.0.1 meta l4proto { tcp, udp } th dport 53 accept"* ]]
    [[ "$output" == *"$c fib daddr type local counter reject"* ]]
    [[ "$output" == *"$c oifname != \"et-mesh\" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16, 127.0.0.0/8, 224.0.0.0/4 } counter reject"* ]]
    # Order: 53 allow before local reject before private reject
    a=$(grep -n 'th dport 53 accept' <<<"$output" | head -1 | cut -d: -f1)
    b=$(grep -n 'fib daddr type local' <<<"$output" | cut -d: -f1)
    [ "$a" -lt "$b" ]
    ! grep -nE '[^{[:space:];][[:space:]]*\}[[:space:]]*$' <<<"$output" || false
}
# exit_guard also blocked easytier RPC replies; route/peer tables unreadable,
# exit selection got no latency. Only block easytier-initiated connections.
@test "exit_guard first rule allows replies (ct direction reply)" {
    export FREEWRT_RMESH_MOCK=1
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_mark_nft_text'
    body=$(awk '/chain exit_guard/{f=1} f{print} f&&/^\t}/{exit}' <<<"$output")
    first=$(grep -v -e 'chain exit_guard' -e 'type filter hook' <<<"$body" | head -1)
    [[ "$first" == *'ct direction reply accept'* ]]
}

# Three findings from end-to-end exit acceptance:
#  1) Separate input accept cannot stop fw4 rmesh REJECT; allow in input_rmesh.
#  2) mark_out marked replies to members 0x200 -> dropped via WAN.
#  3) exit_guard allowed only 127.0.0.1:53; ::1:53 rejected.
# (details in freewrt-rmesh comments)
@test "acceptance fix: mark_out first rule leaves mesh-bound packets unmarked" {
    export FREEWRT_RMESH_MOCK=1
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_mark_nft_text'
    body=$(awk '/chain mark_out/{f=1} f{print} f&&/^\t}/{exit}' <<<"$output")
    first=$(grep -v -e 'chain mark_out' -e 'type route hook' <<<"$body" | head -1)
    [[ "$first" == *'ip daddr 10.99.0.0/16 return'* ]]
}
@test "acceptance fix: no exit_in chain (allow in fw4 input_rmesh); exit_guard allows ::1:53" {
    export FREEWRT_RMESH_MOCK=1
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_mark_nft_text'
    ! grep -q 'chain exit_in' <<<"$output" || false
    [[ "$output" == *'socket cgroupv2 level 3 "services/freewrt-rmesh/easytier" ip6 daddr ::1 meta l4proto { tcp, udp } th dport 53 accept'* ]]
}
_fake_nft() {  # $1=0 makes nft -c succeed, 1 fail
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/sh\n[ "$1" = "-c" ] && exit %s\nexit 0\n' "$1" > "$BATS_TEST_TMPDIR/bin/nft"
    chmod +x "$BATS_TEST_TMPDIR/bin/nft"
}
@test "acceptance fix: ensure_mesh_fw writes input_rmesh snippet when socket match works, idempotent" {
    _fake_uci; _fake_nft 0
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_NFTD="$BATS_TEST_TMPDIR/nftd"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "changed" ]
    f="$FREEWRT_RMESH_NFTD/chain-pre/input_rmesh/20-freewrt-rmesh-exit.nft"
    grep -qx 'socket cgroupv2 level 3 "services/freewrt-rmesh/easytier" counter accept comment "freewrt-rmesh-exit-in"' "$f"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "unchanged" ]
}
@test "acceptance fix: snippet deleted only when both rules fail to load" {
    _fake_uci; _fake_nft 0
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_NFTD="$BATS_TEST_TMPDIR/nftd"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    f="$FREEWRT_RMESH_NFTD/chain-pre/input_rmesh/20-freewrt-rmesh-exit.nft"
    [ -f "$f" ]
    _fake_nft 1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "changed" ]
    [ ! -e "$f" ]
}

# Residential exit down: cgroup match never matched on some routers;
# packets reached proxy port and were rejected. Add port fallback.
_fake_nft_no_socket() {  # socket rule fails validation, rest succeed (no kmod-nft-socket)
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/nft" <<'NFTEOF'
#!/bin/sh
if [ "$1" = "-c" ]; then
    grep -q 'socket cgroupv2' && exit 1
    exit 0
fi
exit 0
NFTEOF
    chmod +x "$BATS_TEST_TMPDIR/bin/nft"
}

@test "exit allow: snippet writes both cgroup match and port fallback (both required)" {
    _fake_uci; _fake_nft 0
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_NFTD="$BATS_TEST_TMPDIR/nftd"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    f="$FREEWRT_RMESH_NFTD/chain-pre/input_rmesh/20-freewrt-rmesh-exit.nft"
    grep -qx 'socket cgroupv2 level 3 "services/freewrt-rmesh/easytier" counter accept comment "freewrt-rmesh-exit-in"' "$f"
    grep -qx 'ip saddr 10.99.0.0/16 meta l4proto { tcp, udp } th dport >= 1024 ct state new counter accept comment "freewrt-rmesh-exit-in-port"' "$f"
    [ "$(wc -l < "$f")" -eq 2 ]
}

@test "exit allow: port fallback still written when cgroup match cannot load" {
    _fake_uci; _fake_nft_no_socket
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_NFTD="$BATS_TEST_TMPDIR/nftd"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    f="$FREEWRT_RMESH_NFTD/chain-pre/input_rmesh/20-freewrt-rmesh-exit.nft"
    [ -f "$f" ]
    ! grep -q 'socket cgroupv2' "$f" || false
    grep -qx 'ip saddr 10.99.0.0/16 meta l4proto { tcp, udp } th dport >= 1024 ct state new counter accept comment "freewrt-rmesh-exit-in-port"' "$f"
}

# Exits use EasyTier built-in exit; no sing-box SS exit on routers
@test "no sb-exit: init.d declares no exit instance, no reload_exit" {
    ! grep -q 'sb-exit' files/etc/init.d/freewrt-rmesh || false
    ! grep -q 'reload_exit' files/etc/init.d/freewrt-rmesh || false
    ! grep -q 'procd_open_instance exit' files/etc/init.d/freewrt-rmesh || false
}
@test "no sb-exit: freewrt-rmesh renders no exit, reports no sing-box sessions; template deleted" {
    ! grep -qE 'render_exit|cmd_sessions_tick|sessions-tick|render-exit|sb-exit|sb-sessions' files/usr/sbin/freewrt-rmesh || false
    [ ! -e files/usr/share/freewrt/sb-exit.uc ]
    [ ! -e files/usr/share/freewrt/sb-sessions.uc ]
}
@test "no sb-exit: ensure_mesh_fw deletes old exit allow rule, creates none" {
    _fake_uci
    export FREEWRT_RMESH_MOCK=1
    echo 'firewall.rmesh_exit=rule' >> "$UCI_STATE"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "changed" ]
    grep -q '^delete firewall.rmesh_exit' "$UCI_STATE.log"
    ! grep -q 'firewall.rmesh_exit.dest_port' "$UCI_STATE" || false
}

# SSH over mesh: only node subnet, not other routers (owners have root on
# their own box; whole-mesh access would allow root brute force).
@test "mesh SSH: ensure_mesh_fw allows tcp 22 from node subnet, idempotent" {
    _fake_uci
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "changed" ]
    grep -qx 'firewall.rmesh_ssh=rule' "$UCI_STATE"
    grep -qx 'firewall.rmesh_ssh.src=rmesh' "$UCI_STATE"
    grep -qx 'firewall.rmesh_ssh.src_ip=10.99.0.0/24' "$UCI_STATE"
    grep -qx 'firewall.rmesh_ssh.proto=tcp' "$UCI_STATE"
    grep -qx 'firewall.rmesh_ssh.dest_port=22' "$UCI_STATE"
    grep -qx 'firewall.rmesh_ssh.target=ACCEPT' "$UCI_STATE"
    : > "$UCI_STATE.log"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; ensure_mesh_fw'
    [ "$output" = "unchanged" ]
    ! grep -q '^commit' "$UCI_STATE.log" || false
}

@test "hardware fix: retryer remains when resolve fails (booted before login)" {
    # Provider unconfigured at boot: resolve fails early, no loop instance;
    # mesh would never come up. Retryer is freewrt-daemon tick every beat,
    # bypassing start_service, gated only on easytier-core presence.
    # (call behavior covered by daemon tests)
    d=$(awk '/^beat\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-daemon | grep -vE '^\s*#')
    line=$(grep 'freewrt-rmesh" tick' <<<"$d")
    [[ "$line" == *'-x "$ET_CORE"'* ]]
    [[ "$line" != *resolve* ]]
}

@test "guardrail: exit limits in hop table (dynamic set clients, bandwidth on return side)" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; FREEWRT_RMESH_MAX_CLIENTS=3 FREEWRT_RMESH_MBPS=30 hop_mark_nft_text'
    [ "$status" -eq 0 ]
    # Clients: dynamic set; full -> update fails -> next rule rejects
    [[ "$output" == *"set exit_borrowers"* ]]
    [[ "$output" == *"size 3"* ]]
    [[ "$output" == *"flags dynamic,timeout"* ]]
    [[ "$output" == *"update @exit_borrowers"* ]]
    # Bandwidth: 30 Mbps = 3750 kbytes/second, outbound on et-mesh
    [[ "$output" == *"oifname \"et-mesh\""* ]]
    [[ "$output" == *"limit rate over 3750 kbytes/second"* ]]
}

@test "guardrail: defaults 3/30 without provider limits; provider values when given" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; hop_mark_nft_text'
    [[ "$output" == *"size 3"* ]]
    [[ "$output" == *"limit rate over 3750 kbytes/second"* ]]
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; FREEWRT_RMESH_MAX_CLIENTS=5 FREEWRT_RMESH_MBPS=100 hop_mark_nft_text'
    [[ "$output" == *"size 5"* ]]
    [[ "$output" == *"limit rate over 12500 kbytes/second"* ]]
}

@test "guardrail: no-limits fallback when table cannot load (mark_out/exit_guard survive)" {
    body=$(grep -vE '^\s*#' files/usr/sbin/freewrt-rmesh)
    # cmd_hop tries limited table first, then falls back to unlimited
    seg=$(awk '/^cmd_hop\(\) \{/{f=1} f{print} f&&/^}/{exit}' <<<"$body")
    grep -q 'hop_mark_nft_text' <<<"$seg"
    grep -q 'FREEWRT_RMESH_NO_LIMITS=1' <<<"$seg"
}

# -- Exit meter table (counters; reading/reporting is provider job) --
@test "exit metering: both directions own table (fw4 base accepts established first)" {
    export FREEWRT_RMESH_MOCK=1
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; meter_nft_text'
    [ "$status" -eq 0 ]
    grep -q 'table inet freewrt_rmesh_meter' <<<"$output"
    grep -q 'type filter hook input priority filter - 10; policy accept;' <<<"$output"
    grep -q 'type filter hook output priority filter - 10; policy accept;' <<<"$output"
    # Inbound original, outbound reply (borrowed = peer-initiated)
    grep -q 'iifname "et-mesh" ip saddr 10.99.0.0/16 .*th dport >= 1024 ct direction original counter comment "freewrt-rmesh-exit-in"' <<<"$output"
    grep -q 'oifname "et-mesh" ip daddr 10.99.0.0/16 .*th sport >= 1024 ct direction reply counter comment "freewrt-rmesh-exit-out"' <<<"$output"
    # Pure metering: no verdict actions
    ! grep -qE 'counter (accept|drop|reject|jump|goto)' <<<"$output" || false
    # Not in fw4 chains (strip comments first -- they mention this history)
    code=$(sed 's/#.*//' files/usr/sbin/freewrt-rmesh)
    ! grep -q 'chain-pre/output_rmesh' <<<"$code" || false
}

@test "exit metering: delete-then-create, reinstall only when absent or rules changed" {
    body=$(awk '/^ensure_mesh_fw\(\)/,/^}/' files/usr/sbin/freewrt-rmesh)
    grep -q 'delete table inet freewrt_rmesh_meter' <<<"$body"
    grep -q 'meter_nft_text' <<<"$body"
    grep -q 'meter.sig' <<<"$body"
    # Reinstalling zeroes counters; need present-and-signature check
    grep -q 'nft list chain inet freewrt_rmesh_meter in' <<<"$body"
    # Firmware busybox has no cksum (measured); md5sum only
    ! grep -qE '\| *cksum' <<<"$body" || false
}

@test "tick: slow task 300 s, exitsel 60 s, timestamp-gated; one round and return" {
    r="$BATS_TEST_TMPDIR/run-tick"; mkdir -p "$r"; b="$BATS_TEST_TMPDIR/bin"; mkdir -p "$b"
    printf '#!/bin/sh\necho "exitsel $*" >> "$T/calls"\n' > "$b/exitsel"; chmod +x "$b/exitsel"
    t() {
        run env FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r" FREEWRT_EXITSEL_BIN="$b/exitsel" T="$BATS_TEST_TMPDIR" sh -c '
            . files/usr/sbin/freewrt-rmesh
            cmd_loop_tick_slow() { echo slow >> "$T/calls"; }
            cmd_tick'
        [ "$status" -eq 0 ]
    }
    t; t
    [ "$(cat "$BATS_TEST_TMPDIR/calls" | tr "\n" ",")" = "slow,exitsel tick --if-idle," ]
    # exitsel gate passed (61 s ago), slow task not (61 s < 300)
    echo $(( $(date +%s) - 61 )) > "$r/tick.exitsel"; echo $(( $(date +%s) - 61 )) > "$r/tick.slow"
    t
    [ "$(cat "$BATS_TEST_TMPDIR/calls" | tr '\n' ',')" = "slow,exitsel tick --if-idle,exitsel tick --if-idle," ]
    echo $(( $(date +%s) - 301 )) > "$r/tick.slow"
    t
    [ "$(cat "$BATS_TEST_TMPDIR/calls" | tr '\n' ',')" = "slow,exitsel tick --if-idle,exitsel tick --if-idle,slow," ]
}

@test "tick subcommand wired in case; loop kept (old init) and calls cmd_tick" {
    grep -qE '^\s+tick\) cmd_tick ;;' files/usr/sbin/freewrt-rmesh
    body=$(awk '/^cmd_loop\(\) \{/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-rmesh)
    grep -q 'cmd_tick' <<<"$body"
}

# -- Mesh secure-mode switch --

@test "secure: no uci/provider field -> false; provider secure:true -> true" {
    r="$BATS_TEST_TMPDIR/run-secure1"; mkdir -p "$r"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    echo '{"network_name":"example-mesh","secret":"s"}' > "$r/rmesh-effective.json"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; uci() { return 1; }; mesh_secure'
    [ "$output" = false ]
    echo '{"network_name":"example-mesh","secret":"s","secure":true}' > "$r/rmesh-effective.json"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; uci() { return 1; }; mesh_secure'
    [ "$output" = true ]
}

@test "secure: local uci mesh_secure wins over provider field" {
    r="$BATS_TEST_TMPDIR/run-secure2"; mkdir -p "$r"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    echo '{"network_name":"example-mesh","secret":"s","secure":true}' > "$r/rmesh-effective.json"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; uci() { echo 0; }; mesh_secure'
    [ "$output" = false ]
    echo '{"network_name":"example-mesh","secret":"s"}' > "$r/rmesh-effective.json"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; uci() { echo 1; }; mesh_secure'
    [ "$output" = true ]
}

@test "secure: off fingerprint identical to secret-only; on changes, one restart" {
    r="$BATS_TEST_TMPDIR/run-secure3"; mkdir -p "$r"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    echo '{"network_name":"example-mesh","secret":"s"}' > "$r/rmesh-effective.json"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; uci() { return 1; }; secret_hash_of "$(restart_key_of s)"; secret_hash_of s'
    [ "${lines[0]}" = "${lines[1]}" ]
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; uci() { echo 1; }; secret_hash_of "$(restart_key_of s)"; secret_hash_of s'
    [ "${lines[0]}" != "${lines[1]}" ]
}

@test "secure: init.d ET_SECURE_MODE per freewrt-rmesh secure, same fingerprint as tick" {
    grep -q 'secure=$(/usr/sbin/freewrt-rmesh secure)' files/etc/init.d/freewrt-rmesh
    grep -q 'ET_SECURE_MODE=true' files/etc/init.d/freewrt-rmesh
    grep -q "printf '%s' \"\$key\" | sha256sum" files/etc/init.d/freewrt-rmesh
    ! grep -q "printf '%s\\\\n' \"\$sec\" | sha256sum" files/etc/init.d/freewrt-rmesh
}

# -- provider mesh: settings only from freewrt-provider mesh JSON --

@test "provider mesh: valid JSON -> normalized config stored; field/peers read it" {
    r="$BATS_TEST_TMPDIR/run-prov1"; mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"s1","peers":["tcp://cn2.example.com:21480"],"ipv4":"10.99.1.5/16","exit":true}' > "$BATS_TEST_TMPDIR/mesh1.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh1.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; resolve_rmesh; echo "rc=$?"'
    [ "$output" = "rc=0" ]
    [ "$(jq -r .network_name "$r/rmesh-effective.json")" = "example-mesh" ]
    [ "$(jq -r .secret "$r/rmesh-effective.json")" = "s1" ]
    [ "$(jq -r .exit "$r/rmesh-effective.json")" = "true" ]
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; json_field "$EFF" network_name'
    [ "$output" = "example-mesh" ]
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; peers_list'
    [ "$output" = "tcp://cn2.example.com:21480" ]
    # Stored file contains secret, mode 0600
    [ "$(stat -c '%a' "$r/rmesh-effective.json")" = "600" ]
}

@test "provider mesh: no output (mesh off) -> resolve 1, old config cleared" {
    r="$BATS_TEST_TMPDIR/run-prov2"; mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"old"}' > "$r/rmesh-effective.json"
    : > "$BATS_TEST_TMPDIR/mesh-empty.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh-empty.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; resolve_rmesh; echo "rc=$?"'
    [ "$output" = "rc=1" ]
    [ ! -f "$r/rmesh-effective.json" ]
}

@test "provider mesh: provider error (non-zero) -> keep last good, not disabled" {
    r="$BATS_TEST_TMPDIR/run-prov3"; mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"old","peers":[],"ipv4":"10.99.1.5/16","exit":false}' > "$r/rmesh-effective.json"
    : > "$BATS_TEST_TMPDIR/mesh-err.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh-err.json" 1
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; resolve_rmesh; echo "rc=$?"'
    [ "$output" = "rc=0" ]
    [ "$(jq -r .secret "$r/rmesh-effective.json")" = "old" ]
}

@test "provider mesh: invalid JSON/missing fields -> keep last good; never-good returns 1" {
    r="$BATS_TEST_TMPDIR/run-prov4"; mkdir -p "$r"
    echo 'not json' > "$BATS_TEST_TMPDIR/mesh-bad.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh-bad.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; resolve_rmesh; echo "rc=$?"'
    [ "$output" = "rc=1" ]
    echo '{"network_name":"example-mesh","secret":"old","peers":[],"ipv4":"10.99.1.5/16","exit":false}' > "$r/rmesh-effective.json"
    echo '{"network_name":"example-mesh"}' > "$BATS_TEST_TMPDIR/mesh-bad.json"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; resolve_rmesh; echo "rc=$?"'
    [ "$output" = "rc=0" ]
    [ "$(jq -r .secret "$r/rmesh-effective.json")" = "old" ]
}

@test "provider mesh: profile/secure/exit_limits pass through; peers/exit defaults" {
    r="$BATS_TEST_TMPDIR/run-prov5"; mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"s1","ipv4":"10.99.1.5/16","profile":"lite","secure":true,"exit_limits":{"max_clients":5,"mbps":100}}' > "$BATS_TEST_TMPDIR/mesh5.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh5.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; resolve_rmesh'
    [ "$status" -eq 0 ]
    [ "$(jq -r .profile "$r/rmesh-effective.json")" = "lite" ]
    [ "$(jq -r .secure "$r/rmesh-effective.json")" = "true" ]
    [ "$(jq -r .exit_limits.max_clients "$r/rmesh-effective.json")" = "5" ]
    [ "$(jq -c .peers "$r/rmesh-effective.json")" = "[]" ]
    [ "$(jq -r .exit "$r/rmesh-effective.json")" = "false" ]
    run /bin/sh -c '. files/usr/sbin/freewrt-rmesh; exit_limit_vals'
    [ "$output" = "5 12500" ]
}

@test "provider mesh: secret unchanged during provider error, no reconcile" {
    r="$BATS_TEST_TMPDIR/run-prov6"; mkdir -p "$r"
    echo '{"network_name":"example-mesh","secret":"s1","peers":[],"ipv4":"10.99.1.5/16","exit":false}' > "$BATS_TEST_TMPDIR/mesh6.json"
    fake_provider "$BATS_TEST_TMPDIR/mesh6.json"
    export FREEWRT_RMESH_MOCK=1 FREEWRT_RMESH_RUN="$r"
    run /bin/sh -c '
        . files/usr/sbin/freewrt-rmesh
        reconcile_via_init() { echo attempt >> "$RUN/attempts.log"; return 0; }
        cmd_loop_tick_slow'
    [ "$(wc -l < "$r/attempts.log")" -eq 1 ]
    # Provider errors: last good kept, hash unchanged, no reconcile
    fake_provider "$BATS_TEST_TMPDIR/mesh6.json" 1
    run /bin/sh -c '
        . files/usr/sbin/freewrt-rmesh
        reconcile_via_init() { echo attempt >> "$RUN/attempts.log"; return 0; }
        cmd_loop_tick_slow'
    [ "$(wc -l < "$r/attempts.log")" -eq 1 ]
}

@test "init.d: network name from provider mesh JSON, not hardcoded" {
    grep -q "netname=\$(/usr/sbin/freewrt-rmesh field 'network_name')" files/etc/init.d/freewrt-rmesh
    grep -q 'ET_NETWORK_NAME="$7"' files/etc/init.d/freewrt-rmesh
    ! grep -q 'ET_NETWORK_NAME=[a-z]' files/etc/init.d/freewrt-rmesh || false
    grep -q 'open_easytier_instance "$ip" "$sec" "$peers" "$exit_on" "$profile" "$secure" "$netname"' files/etc/init.d/freewrt-rmesh
}
