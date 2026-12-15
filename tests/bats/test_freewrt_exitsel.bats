#!/usr/bin/env bats
# freewrt-exitsel: chosen region, fastest exit (OpenVPN included). Regions
# and servers only from freewrt-provider regions (docs/provider.md);
# without regions tick does nothing. Pure functions: exitsel_filter and
# damped exitsel_pick; provider is fake (FREEWRT_PROVIDER_BIN).

S=files/usr/sbin/freewrt-exitsel
pick() { FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; exitsel_pick $*"; }
filt() { FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; exitsel_filter $*"; }

# Candidate row: <kind> <ISO> <mesh_ip> <hostname|-> <lat_ms|-> <loss_pct>
CANDS='node JP 10.99.0.16 jp1 180 0
node JP 10.99.0.18 jp3 120 0
residential JP 10.99.1.9 - 90 30
node KR 10.99.0.8 kr1 60 0
node CN 10.99.0.1 cn2 40 0
residential CN 10.99.1.3 - 290 2
node US 10.99.0.12 us1 - 0'

# -- Selection: exitsel_pick <current|-> <candidate|-> <streak> <last switch> <now>
@test "pick: current is fastest -> stay" {
    run sh -c "printf '%s\n' '$CANDS' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.1 - 0 0 10000'"
    [ "$output" = "stay 10.99.0.1 0" ]
}
@test "pick: loss >10%/empty latency never qualify; 50ms+ slower -> first round counts" {
    run sh -c "printf '%s\n' '$CANDS' | grep -v ' CN ' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 - 0 0 10000'"
    # Residential 90ms but 30% loss excluded; current beyond fastest+50 -> count
    [ "$output" = "count 10.99.0.8 1" ]
}
@test "pick: current within fastest +50ms -> stay (balancing)" {
    run sh -c "printf 'node JP 10.99.0.18 jp3 110 0\nnode KR 10.99.0.8 kr1 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 - 0 0 10000'"
    [ "$output" = "stay 10.99.0.18 0" ]
}
@test "pick: switch after 3 consecutive and >=1800 s since last; short gap accumulates" {
    L='node JP 10.99.0.18 jp3 120 0
node KR 10.99.0.8 kr1 60 0'
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 10.99.0.8 1 0 10000'"
    [ "$output" = "count 10.99.0.8 2" ]
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 10.99.0.8 2 0 10000'"
    [ "$output" = "switch 10.99.0.8 0" ]
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 10.99.0.8 2 9000 10000'"
    [ "$output" = "count 10.99.0.8 3" ]
}
@test "pick: streak counts out-of-band rounds; band changes do not reset" {
    run sh -c "printf 'node JP 10.99.0.18 jp3 200 0\nnode KR 10.99.0.8 kr1 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 10.99.0.12 2 0 10000'"
    [ "$output" = "switch 10.99.0.8 0" ]
}
@test "pick: current no longer valid -> 3 rounds switch, no 1800 s wait" {
    L='node KR 10.99.0.8 kr1 60 0'
    # 100 s since switch: valid-but-slow waits, invalid does not
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.1.9 10.99.0.8 1 9900 10000'"
    [ "$output" = "count 10.99.0.8 2" ]
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.1.9 10.99.0.8 2 9900 10000'"
    [ "$output" = "switch 10.99.0.8 0" ]
    # In directory but 30% loss (invalid) counts the same
    run sh -c "printf 'residential CN 10.99.1.9 - 40 30\nnode KR 10.99.0.8 kr1 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.1.9 10.99.0.8 2 9900 10000'"
    [ "$output" = "switch 10.99.0.8 0" ]
    # Control: still valid, just slower -> no switch before 1800 s
    run sh -c "printf 'node JP 10.99.0.18 jp3 200 0\nnode KR 10.99.0.8 kr1 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 10.99.0.8 2 9900 10000'"
    [ "$output" = "count 10.99.0.8 3" ]
}
@test "pick: tunnel up ($7=1) conservative -- mesh ping loss not unusable, +100ms, 10 rounds, 4 h" {
    P() { printf "$1" | FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; exitsel_pick $2"; }
    # Current mesh ping lost 1/3 (33%), another fastest -- old rule switched in 3
    L='node JP 10.99.0.2 jp1 261 0\nnode JP 10.99.0.6 jp2 136 0\nnode JP 10.99.0.7 jp3 244 33\n'
    [ "$(P "$L" '10.99.0.7 10.99.0.6 2 9900 10000')" = "switch 10.99.0.6 0" ]
    [ "$(P "$L" '10.99.0.7 10.99.0.6 2 9900 10000 - 1')" = "count 10.99.0.6 3" ]
    [ "$(P "$L" '10.99.0.7 10.99.0.6 9 0 20000 - 1')" = "switch 10.99.0.6 0" ]       # 10 rounds and 4 hours
    [ "$(P "$L" '10.99.0.7 10.99.0.6 20 9000 20000 - 1')" = "count 10.99.0.6 21" ]   # 4 hours not met
    # Dropped from directory: streak switches, no 4-hour wait
    [ "$(P 'node JP 10.99.0.6 jp2 136 0\n' '10.99.0.7 10.99.0.6 9 19900 20000 - 1')" = "switch 10.99.0.6 0" ]
    # Within 100ms equally good; beyond starts counting
    [ "$(P 'node JP 10.99.0.6 jp2 136 0\nnode JP 10.99.0.2 jp1 230 0\n' '10.99.0.2 - 0 0 20000 - 1')" = "stay 10.99.0.2 0" ]
    [ "$(P 'node JP 10.99.0.6 jp2 136 0\nnode JP 10.99.0.2 jp1 240 0\n' '10.99.0.2 - 0 0 20000 - 1')" = "count 10.99.0.6 1" ]
    # No $7 (auto-region): rules unchanged
    [ "$(P 'node JP 10.99.0.6 jp2 136 0\nnode JP 10.99.0.2 jp1 230 0\n' '10.99.0.2 - 0 0 20000')" = "count 10.99.0.6 1" ]
}
@test "tick: steady=1 only in OpenVPN mode with tunnel up" {
    body=$(awk '/^cmd_tick\(\)/{f=1} f{print} f&&/^}/{exit}' $S | grep -vE '^\s*#')
    grep -q '\[ "\$auto" != 1 \] && tun_up && steady=1' <<<"$body"
    grep -q 'exitsel_pick "$cur" "$cand" "$cnt" "$last" "$now" "$seed" "$steady"' <<<"$body"
}
@test "pick: current not in list counts out of band; no current switches directly" {
    run sh -c "printf 'node KR 10.99.0.8 kr1 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 10.99.0.8 2 0 10000'"
    [ "$output" = "switch 10.99.0.8 0" ]
    run sh -c "printf 'node KR 10.99.0.8 kr1 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000'"
    [ "$output" = "switch 10.99.0.8 0" ]
}
@test "pick: no candidates -> none" {
    run sh -c "printf '' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick 10.99.0.18 - 0 0 10000'"
    [ "$output" = "none - 0" ]
}
# Unmeasurable/0ms never qualify; within-50ms nodes balance.
@test "pick: zero/non-numeric latency never qualifies" {
    run sh -c "printf 'residential CN 10.99.1.1 - 0 0\nnode CN 10.99.0.1 cn2 231 0\nnode CN 10.99.0.2 cn3 abc 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000'"
    [ "$output" = "switch 10.99.0.1 0" ]
    run sh -c "printf 'node CN 10.99.0.1 cn2 0 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000'"
    [ "$output" = "none - 0" ]
}
@test "pick: balancing inside fastest +50ms band by device seed (sorted, seed mod count)" {
    L='node JP 10.99.0.18 jp3 120 0
node JP 10.99.0.16 jp1 100 0
node JP 10.99.0.17 jp2 149 0
node JP 10.99.0.19 jp4 151 0'
    # Band (<=150): three nodes; 151ms one is out
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000 0'"
    [ "$output" = "switch 10.99.0.16 0" ]
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000 1'"
    [ "$output" = "switch 10.99.0.17 0" ]
    run sh -c "printf '%s\n' '$L' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000 5'"
    [ "$output" = "switch 10.99.0.18 0" ]
}
@test "exitsel_valid: fallback/pairing use only valid candidates" {
    run sh -c "printf 'node CN 10.99.0.1 cn2 0 0\nnode CN 10.99.0.2 cn3 - 0\nnode CN 10.99.0.3 cn4 80 50\nresidential CN 10.99.1.2 - 30 -\nnode CN 10.99.0.4 cn5 90 -\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_valid'"
    [ "$output" = "node CN 10.99.0.4 cn5 90 -" ]
    ! grep -q "sort -k5 -n | awk 'NR==1" <<<"$(awk '/^cmd_tick\(\)/{f=1} f{print} f&&/^}/{exit}' $S | grep -v exitsel_valid)" || false
}
@test "candidates: this router itself never a candidate" {
    body=$(awk '/^candidates\(\)/{f=1} f{print} f&&/^}/{exit}' $S)
    grep -q 'self=' <<<"$body"
    grep -q '"$ip" = "$self"' <<<"$body"
}
@test "tick: seed from br-lan MAC (mac_seed fallback) passed to exitsel_pick" {
    grep -q 'seed=$(mac_seed)' $S
    grep -q 'exitsel_pick "$cur" "$cand" "$cnt" "$last" "$now" "$seed"' $S
    # cksum preferred (no reshuffle); else last 4 hex digits
    body=$(awk '/^mac_seed\(\)/,/^}/' $S)
    grep -q '/sys/class/net/br-lan/address' <<<"$body"
    grep -q 'cksum' <<<"$body"
}

# -- Filter: exitsel_filter <auto 0|1> <selected ISO> <offered ISO list>
# OpenVPN mode (auto off) OpenVPN-only: nodes only, no residential
@test "filter: auto off -> only selected-region nodes" {
    run sh -c "printf '%s\n' '$CANDS' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_filter 0 JP JP,KR,CN,US'"
    [ "$(echo "$output" | awk '{print $3}' | tr '\n' ' ')" = "10.99.0.16 10.99.0.18 " ]
}
@test "filter: auto off return-home (CN) -> only CN nodes" {
    run sh -c "printf '%s\n' '$CANDS' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_filter 0 CN JP,KR,CN'"
    [ "$(echo "$output" | awk '{print $3}' | tr '\n' ' ')" = "10.99.0.1 " ]
}
@test "filter: auto on outbound -> within offered, CN removed" {
    run sh -c "printf '%s\n' '$CANDS' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_filter 1 JP JP,KR,CN'"
    [ "$(echo "$output" | awk '{print $2}' | sort -u | tr '\n' ' ')" = "JP KR " ]
}
@test "filter: return-home (CN) only CN regardless of auto" {
    run sh -c "printf '%s\n' '$CANDS' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_filter 1 CN JP,KR,CN'"
    [ "$(echo "$output" | awk '{print $3}' | tr '\n' ' ')" = "10.99.0.1 10.99.1.3 " ]
}

# -- Region code <-> ISO (uk maps to GB)
@test "code2iso / iso2code: uk<->GB, rest case-swapped" {
    [ "$(FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; code2iso uk")" = GB ]
    [ "$(FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; code2iso jp")" = JP ]
    [ "$(FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; iso2code GB")" = uk ]
    [ "$(FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; iso2code JP")" = jp ]
}

# -- Integration with existing scripts
@test "freewrt-vpn: server list is provider-owned; core ignores exitsel ovpn-server" {
    ! grep -q 'ovpn-server' files/etc/init.d/freewrt-vpn || false
    body=$(awk '/^render_ovpn_conf\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    grep -q 'provider_ovpn' <<<"$body"
}
@test "freewrt-vpn: return-home by effective_region (not cn.* hostname)" {
    grep -q '^effective_region()' files/etc/init.d/freewrt-vpn
    body=$(awk '/^effective_region\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    grep -q '/var/run/freewrt-rmesh/region' <<<"$body"
    g=$(awk '/^gfwlist_applicable\(\)/{f=1} f{print} f&&/^}/{exit}' files/etc/init.d/freewrt-vpn)
    grep -q 'effective_region' <<<"$g"
    ! grep -q 'resolve_connect_server' <<<"$g" || false
}
@test "freewrt-vpn-routing: get_server_country prefers exitsel region" {
    body=$(awk '/^get_server_country\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-vpn-routing)
    grep -q '/var/run/freewrt-rmesh/region' <<<"$body"
}
@test "freewrt-rmesh: tick runs exitsel tick --if-idle every 60 s (name/args unchanged)" {
    grep -q 'FREEWRT_EXITSEL_BIN:-/usr/sbin/freewrt-exitsel' files/usr/sbin/freewrt-rmesh   # period in rmesh tick tests
    grep -q '"$es" tick --if-idle' files/usr/sbin/freewrt-rmesh
}

# Non-direct residential had no peer loss, counted 0, picked, house offline.
@test "pick: residential unknown loss never qualifies; nodes unknown loss do" {
    run sh -c "printf 'residential CN 10.99.1.2 - 30 -\nnode CN 10.99.0.1 cn2 231 -\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; exitsel_pick - - 0 0 10000'"
    [ "$output" = "switch 10.99.0.1 0" ]
}
@test "candidates: unmeasurable members latency/loss are - (not 0)" {
    grep -q 'echo "$kind $iso $ip $host ${1:--} ${2:--}"' files/usr/sbin/freewrt-exitsel
}
# Ghost sessions filled OpenVPN slots; 30 s wait gave up before tun0
# connected, routes/split/DNS never installed, LAN stayed direct.
@test "freewrt-vpn: wait for tun0 up to 300 s (not 30 s)" {
    grep -q 'while \[ "$i" -lt 300 \]; do' files/etc/init.d/freewrt-vpn
    grep -q 'tun0 did not come up in 300s' files/etc/init.d/freewrt-vpn
    ! grep -q 'logger -t "$NAME" "tun0 did not come up in 30s"' files/etc/init.d/freewrt-vpn || false
}
@test "freewrt-vpn: labels/reverse-split country from effective_region" {
    grep -q 'case "$(effective_region)" in' files/etc/init.d/freewrt-vpn
    ! grep -q 'case "$connect_host" in' files/etc/init.d/freewrt-vpn || false
    grep -q 'country=$(effective_region)' files/etc/init.d/freewrt-vpn
}

# Manual region change left stale ovpn-server; damping kept old node 30 min.
@test "tick: region/auto toggle changed -> first pick, immediate re-pick" {
    grep -q 'selkey="$sel/$auto"' files/usr/sbin/freewrt-exitsel
    grep -q '\[ "$(cat "$RUN/exitsel.sel" 2>/dev/null)" != "$selkey" \]' files/usr/sbin/freewrt-exitsel
}
@test "LuCI provider save: clear exitsel ovpn-server/region before tunnel restart" {
    body=$(awk '/^function api_provider_save/,/^end/' files/usr/lib/lua/luci/controller/vpn.lua)
    grep -q 'os.remove("/var/run/freewrt-rmesh/ovpn-server")' <<<"$body"
    grep -q 'os.remove("/var/run/freewrt-rmesh/region")' <<<"$body"
    r=$(grep -n 'os.remove("/var/run/freewrt-rmesh/ovpn-server")' <<<"$body" | cut -d: -f1)
    x=$(grep -n 'freewrt-vpn restart' <<<"$body" | head -1 | cut -d: -f1)
    [ "$r" -lt "$x" ]
}

# persist-tun keeps tun0 address on dead tunnel; fallback never fired.
@test "tun_up: ping tunnel gateway via tun0 (.1), not just address" {
    body=$(awk '/^tun_up\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel)
    grep -q 'ping -I tun0' <<<"$body"
    grep -q '".1"' <<<"$body"
}

# path_latency is not real latency (relay 85ms/first hop 204ms; direct
# 500ms vs ping 270ms). Ping over mesh directly (not OpenVPN).
@test "ping_parse: busybox ping summary -> <avg latency> <loss%>" {
    out=$(printf '3 packets transmitted, 3 packets received, 0%% packet loss\nround-trip min/avg/max = 224.7/225.6/226.1 ms\n' | FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; ping_parse")
    [ "$out" = "226 0" ]
    out=$(printf '3 packets transmitted, 2 packets received, 33%% packet loss\nround-trip min/avg/max = 254.6/270.1/316.2 ms\n' | FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; ping_parse")
    [ "$out" = "270 33" ]
}
@test "ping_parse: all lost/no output -> latency -" {
    out=$(printf '3 packets transmitted, 0 packets received, 100%% packet loss\n' | FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; ping_parse")
    [ "$out" = "- 100" ]
    out=$(printf '' | FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; ping_parse")
    [ "$out" = "- -" ]
}
@test "candidates: latency/loss from parallel mesh ping, not easytier-cli" {
    body=$(awk '/^candidates\(\)/{f=1} f{print} f&&/^}/{exit}' $S)
    grep -q 'ping -c 3 -W 2 -w 8 -q' <<<"$body"
    grep -q 'ping_parse' <<<"$body"
    grep -q 'done; wait; }' <<<"$body"   # wait shares subshell with background pings
    ! grep -q '$CLI route' <<<"$body" || false
    ! grep -q '$CLI peer' <<<"$body" || false
}

# First round after restart measured two nodes; pick degraded, 1800 s
# rule pinned it half an hour at 434ms tunnel latency.
@test "tick: first pick starts no 30-minute cooldown (last switch 0)" {
    body=$(awk '/^cmd_tick\(\)/{f=1} f{print} f&&/^}/{exit}' $S)
    grep -q 'lastsw=$now; \[ "$cur" = "-" \] && lastsw=0' <<<"$body"
    grep -q 'echo "$ip - 0 $lastsw $down - 0" > "$STATE"' <<<"$body"
}

# -- Transport mode comparison --
# tun0 and et-mesh are both online already; egress switch is ip rule +
# fw4 rules, no reconnect. Compare latencies with margin/damping;
# switching breaks established TCP, the only cost.



# -- Auto-region mesh-main mode (no OpenVPN) --
@test "transport_tick: auto=1 writes state back, no tun0 comparison" {
    body=$(awk '/^transport_tick\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel)
    grep -q 'if \[ "\$auto" = 1 \]; then' <<<"$body"
}

# OpenVPN mode no longer switches by latency; mesh only as 60 s fallback.
# Back to ovpn on tunnel recovery.
@test "ovpn_mode_transport: mesh + tunnel recovered -> back to OpenVPN" {
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_mode_transport mesh 1'"
    [ "$output" = "to-ovpn" ]
}
@test "ovpn_mode_transport: mesh tunnel down -> stay; already ovpn -> stay" {
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_mode_transport mesh 0; ovpn_mode_transport ovpn 1; ovpn_mode_transport ovpn 0'"
    [ "$output" = "$(printf 'stay\nstay\nstay')" ]
}
@test "transport_tick: auto off only ovpn_mode_transport (transport_pick deleted)" {
    body=$(awk '/^transport_tick\(\)/{f=1} f{print} f&&/^}/{exit}' $S | grep -vE '^\s*#')
    grep -q 'ovpn_mode_transport' <<<"$body"
    ! grep -q 'transport_pick\|tun_rtt' <<<"$body" || false
    ! grep -q '^transport_pick()' $S || false
}
@test "cmd_tick: auto off residential current -> unpicked, switch to node, no damping" {
    body=$(awk '/^cmd_tick\(\)/{f=1} f{print} f&&/^}/{exit}' $S | grep -vE '^\s*#')
    blk=$(awk '/10\.99\.0\.\*\) ;;/{f=1} f{print} f&&/esac/{exit}' <<<"$body")
    grep -q 'cur=-' <<<"$blk"
    ln=$(grep -n '10\.99\.0\.\*) ;;' <<<"$body" | cut -d: -f1)
    pk=$(grep -n 'exitsel_pick "\$cur"' <<<"$body" | cut -d: -f1)
    [ -n "$ln" ] && [ "$ln" -lt "$pk" ]
}

@test "transport_tick: mesh fallback routes missing self-heals before auto branch" {
    # et-mesh recreated, kernel dropped fallback routes; OpenVPN has
    # route-up hook, mesh none. Both auto/non-auto mesh hit this, so
    # self-heal check must precede the auto branch.
    # (neither branch alone covers it)
    body=$(awk '/^transport_tick\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel)
    grep -q '\$(cat "\$RUN/exit-mode" 2>/dev/null)" = mesh' <<<"$body"
    grep -q '0.0.0.0/1 dev et-mesh' <<<"$body"
    grep -q '128.0.0.0/1 dev et-mesh' <<<"$body"
    grep -q '/usr/sbin/freewrt-egress mesh && log' <<<"$body"
    ! grep -q 'table 101' <<<"$body" || false
    heal_line=$(grep -n '0.0.0.0/1 dev et-mesh' <<<"$body" | head -1 | cut -d: -f1)
    guard_line=$(grep -n 'if \[ "\$auto" = 1 \]; then' <<<"$body" | cut -d: -f1)
    [ "$heal_line" -lt "$guard_line" ]
}

# Mesh mode no tun0; LuCI cannot toggle split rules on deployed routers.
# Compare split_tunnel vs actual marking rule each round; mismatch
# re-runs freewrt-egress mesh.
@test "transport_tick: split switch vs rules mismatch -> re-run egress mesh" {
    body=$(awk '/^transport_tick\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel | grep -vE '^\s*#')
    grep -q 'uci -q get freewrt.vpn.split_tunnel' <<<"$body"
    grep -q 'fwmark 0x200 lookup 100' <<<"$body"
    grep -q '分流开关自愈' <<<"$body"
    # Mesh mode only (OpenVPN mode LuCI/route-up handle it)
    blk=$(awk '/分流开关自愈/{print NR}' <<<"$body" | head -1)
    pre=$(head -n "$blk" <<<"$body" | tail -n 12)
    grep -q 'exit-mode' <<<"$pre"
}

@test "transport_tick: auto=1 stay but OpenVPN running -> self-heal stop" {
    # Watchdog restarted OpenVPN; candidate never changed, stay path
    # never managed it. Independent self-heal required, not switch-time
    # one-time stop.
    body=$(awk '/^transport_tick\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel)
    auto_block=$(awk '/if \[ "\$auto" = 1 \]; then/{f=1} f{print} f&&/^    fi$/{exit}' <<<"$body")
    grep -q "pgrep -f '/usr/sbin/openvpn'" <<<"$auto_block"
    grep -q '/etc/init.d/freewrt-vpn stop' <<<"$auto_block"
}

@test "cmd_tick: auto=1 skips OpenVPN-down-60 s fallback (no tun0 normal)" {
    body=$(awk '/^cmd_tick\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel)
    grep -q 'if \[ "\$auto" != 1 \]; then' <<<"$body"
}

@test "cmd_tick switch: auto=1 both kinds mesh, no ovpn-server/region, no vpn restart" {
    body=$(awk '/^cmd_tick\(\)/{f=1} f{print} f&&/^}/{exit}' files/usr/sbin/freewrt-exitsel)
    switch_body=$(awk '/# switch/{f=1} f{print}' <<<"$body")
    auto_block=$(awk '/if \[ "\$auto" = 1 \]; then/{f=1} f{print} f&&/^    fi$/{exit}' <<<"$switch_body")
    grep -q 'set_exit_nodes "\$ip" "\$cands"' <<<"$auto_block"
    grep -q '/usr/sbin/freewrt-egress mesh' <<<"$auto_block"
    grep -q '/etc/init.d/freewrt-vpn stop' <<<"$auto_block"
    ! grep -q 'write_if_changed "\$RUN/ovpn-server"' <<<"$auto_block"
    ! grep -q 'freewrt-vpn restart' <<<"$auto_block"
    # auto=1 branch returns before kind=node check
    grep -q 'return 0' <<<"$auto_block"
}

# -- OpenVPN server re-check: ovpn_server_check <server> <down secs> <region>
# Residential pick connected OpenVPN to fastest node; node decommissioned,
CN_CANDS='node CN 10.99.0.53 cn1 45 0
residential CN 10.99.1.8 - 30 0
node JP 10.99.0.16 jp1 180 0'
chk() { printf '%s\n' "$CN_CANDS" | FREEWRT_EXITSEL_MOCK=1 sh -c ". $S; ovpn_server_check $*"; }
@test "ovpn check: server in candidates, tunnel up -> ok" {
    run chk cn1.example.com 0 cn
    [ "$output" = "ok" ]
}
# Node briefly dropped from candidates during restart; switched away/back
# within a minute, two wasted restarts. Absence needs two rounds
# (tunnel down 60 s still immediate).
@test "ovpn check: first absent round records miss 1, no switch" {
    run chk cn2.example.com 0 cn 0
    [ "$output" = "miss 1" ]
}
@test "ovpn check: cluster domain + tunnel up -> ok (never in candidates)" {
    run chk cn.example.com 0 cn 5
    [ "$output" = "ok" ]
    run chk cn.example.com 60 cn 0
    [ "$output" = "replace cn1.example.com" ]
}
@test "cmd_tick: absence count in \$RUN/ovpn-miss, cleared on ok" {
    body=$(awk '/^cmd_tick\(\) \{/{f=1} f{print} f&&/^}/{exit}' $S | grep -vE '^\s*#')
    grep -q 'cat "$RUN/ovpn-miss"' <<<"$body"
    grep -qE 'miss\\ \*\) *echo "\$\{chk#miss \}" > "\$RUN/ovpn-miss"' <<<"$body"
    grep -q 'rm -f "$RUN/ovpn-miss"' <<<"$body"
}
@test "ovpn check: removed from directory (absent 2 rounds) -> fastest same-region" {
    run chk cn2.example.com 0 cn 1
    [ "$output" = "replace cn1.example.com" ]
}
@test "ovpn check: in candidates, tunnel down 60 s -> other node; none -> cluster" {
    run chk cn1.example.com 60 cn
    [ "$output" = "replace cn.example.com" ]
    run chk cn1.example.com 59 cn
    [ "$output" = "ok" ]
}
@test "ovpn check: no server -> none" {
    run chk "''" 0 cn
    [ "$output" = "none" ]
}
@test "ovpn check: two nodes, tunnel down -> switch to other, never itself" {
    run sh -c "printf 'node CN 10.99.0.53 cn1 45 0\nnode CN 10.99.0.1 cn2 60 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_server_check cn1.example.com 120 cn'"
    [ "$output" = "replace cn2.example.com" ]
}

# LuCI tick and daemon tick can run concurrently, stomping state/OpenVPN.
# Tick locks: default waits (LuCI round must run); scheduled --if-idle
# skips when locked. mkdir+pid not flock: vpn restart subshell inherits fd.
# (flock would be held for minutes)
tick_env() {
    b="$BATS_TEST_TMPDIR/bin"; mkdir -p "$b" "$BATS_TEST_TMPDIR/run"
    printf '#!/bin/sh\necho "$*" >> "%s/log"\n' "$BATS_TEST_TMPDIR" > "$b/logger"
    printf '#!/bin/sh\nexit 1\n' > "$b/uci"
    chmod +x "$b"/*
    export PATH="$b:$PATH" FREEWRT_EXITSEL_RUN="$BATS_TEST_TMPDIR/run"
}
@test "tick --if-idle: previous round running -> skip at once" {
    tick_env
    mkdir "$BATS_TEST_TMPDIR/run/exitsel.lock.d"; echo $$ > "$BATS_TEST_TMPDIR/run/exitsel.lock.d/pid"
    run timeout 10 sh $S tick --if-idle
    [ "$status" -eq 0 ]
    grep -q '上一轮 tick 还在跑' "$BATS_TEST_TMPDIR/log"
}
@test "tick (default): previous round running -> wait, then run" {
    tick_env
    d="$BATS_TEST_TMPDIR/run/exitsel.lock.d"
    sh -c "mkdir '$d'; echo \$\$ > '$d/pid'; sleep 3; rm -rf '$d'" &
    sleep 0.5
    start=$(date +%s)
    run timeout 20 sh $S tick
    [ "$status" -eq 0 ]
    [ $(( $(date +%s) - start )) -ge 2 ]
    ! grep -q '上一轮 tick 还在跑' "$BATS_TEST_TMPDIR/log" 2>/dev/null || false
    [ ! -e "$d" ]   # own lock cleaned up
}
@test "tick: dead lock holder (stale) -> clear and run" {
    tick_env
    mkdir "$BATS_TEST_TMPDIR/run/exitsel.lock.d"; echo 999999 > "$BATS_TEST_TMPDIR/run/exitsel.lock.d/pid"
    run timeout 10 sh $S tick --if-idle
    [ "$status" -eq 0 ]
    ! grep -q '上一轮 tick 还在跑' "$BATS_TEST_TMPDIR/log" 2>/dev/null || false
    [ ! -e "$BATS_TEST_TMPDIR/run/exitsel.lock.d" ]
}

# A ping never exited; orphaned round held lock 16 days. Cap live holders.
# (daemon timeout only kills the parent)
stuck_holder() {  # stuck tick: cmdline like freewrt-exitsel, grandchild; pid in lock
    mkdir -p "$BATS_TEST_TMPDIR/old"
    cat > "$BATS_TEST_TMPDIR/old/$1" <<'EOF'
#!/bin/sh
( sleep 987 & echo $! > "$1/ping.pid"; wait ) &
echo $$ > "$1/exitsel.lock.d/pid"
wait
EOF
    mkdir "$BATS_TEST_TMPDIR/run/exitsel.lock.d"
    sh "$BATS_TEST_TMPDIR/old/$1" "$BATS_TEST_TMPDIR/run" 3>&- &
    holder=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$BATS_TEST_TMPDIR/run/ping.pid" ] && [ -s "$BATS_TEST_TMPDIR/run/exitsel.lock.d/pid" ] && break; sleep 0.2; done
    stuck=$(cat "$BATS_TEST_TMPDIR/run/ping.pid")
}
gone() {  # process gone or unreaped zombie only
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        case "$(sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null)" in ''|Z*) return 0 ;; esac
        sleep 0.2
    done
    return 1
}
@test "tick: holder past cap (stuck) -> kill tree, clear lock, run, log" {
    tick_env; stuck_holder freewrt-exitsel; sleep 3
    FREEWRT_EXITSEL_MAX_HOLD=1 run timeout 10 sh $S tick --if-idle
    [ "$status" -eq 0 ]
    gone "$holder"
    gone "$stuck"
    grep -q '卡住' "$BATS_TEST_TMPDIR/log"
    ! grep -q '跳过这一轮' "$BATS_TEST_TMPDIR/log" || false
    [ ! -e "$BATS_TEST_TMPDIR/run/exitsel.lock.d" ]
}
@test "tick: holder under cap -> leave it, skip round" {
    tick_env; stuck_holder freewrt-exitsel
    run timeout 10 sh $S tick --if-idle
    kill -0 "$holder"; kill -0 "$stuck"
    [ "$(cat "$BATS_TEST_TMPDIR/run/exitsel.lock.d/pid")" = "$holder" ]
    grep -q '跳过这一轮' "$BATS_TEST_TMPDIR/log"
    kill "$stuck" "$holder"
}
@test "tick: pid reused past cap -> clear lock only, do not kill" {
    tick_env; stuck_holder other-program; sleep 3
    FREEWRT_EXITSEL_MAX_HOLD=1 run timeout 10 sh $S tick --if-idle
    [ "$status" -eq 0 ]
    kill -0 "$holder"; kill -0 "$stuck"
    [ ! -e "$BATS_TEST_TMPDIR/run/exitsel.lock.d" ]
    kill "$stuck" "$holder"
}
@test "every ping has overall deadline (-w)" {
    ! grep -nE '^[^#]*\bping (-I|-c)' $S | grep -v -- ' -w [0-9]' || false
}

# Mesh ping loss 33% treated as absent, switching servers; OpenVPN direct
# so mesh ping says nothing. Presence = directory membership; tunnel
# death is the 60 s rule.
@test "ovpn check: in directory, mesh ping invalid -> still ok" {
    run sh -c "printf 'node CN 10.99.0.53 cn1 278 33\nnode CN 10.99.0.1 cn2 284 33\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_server_check cn2.example.com 0 cn 1'"
    [ "$output" = "ok" ]
}
@test "ovpn check: tunnel down 60 s picks only valid; none -> cluster domain" {
    run sh -c "printf 'node CN 10.99.0.53 cn1 278 33\nnode CN 10.99.0.1 cn2 284 33\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_server_check cn2.example.com 60 cn 0'"
    [ "$output" = "replace cn.example.com" ]
}

# -- provider regions: sole source of regions/servers --

@test "regions: offered from ids (uk->GB), region_remotes strips ports" {
    f="$BATS_TEST_TMPDIR/regions.json"
    echo '[{"id":"jp","name":"Japan","remotes":["jp1.example.com:1194","jp2.example.com:1194"]},{"id":"uk","name":"UK","remotes":["uk1.example.com:8443"]}]' > "$f"
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; offered $f'"
    [ "$output" = "JP,GB" ]
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; region_remotes $f jp'"
    [ "$output" = "jp1.example.com,jp2.example.com" ]
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; region_remotes $f uk'"
    [ "$output" = "uk1.example.com" ]
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; region_remotes $f cn'"
    [ "$output" = "" ]
}

@test "regions: regions_valid non-empty JSON array only" {
    f="$BATS_TEST_TMPDIR/regions-v.json"
    echo '[{"id":"jp","remotes":[]}]' > "$f"
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; regions_valid $f && echo yes || echo no'"
    [ "$output" = yes ]
    echo '[]' > "$f"
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; regions_valid $f && echo yes || echo no'"
    [ "$output" = no ]
    echo 'not json' > "$f"
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; regions_valid $f && echo yes || echo no'"
    [ "$output" = no ]
    run sh -c "FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; regions_valid $BATS_TEST_TMPDIR/nope.json && echo yes || echo no'"
    [ "$output" = no ]
}

@test "tick: no regions (none/error/empty) -> does nothing, exits normally" {
    tick_env
    echo "ovpn-server-old" > "$BATS_TEST_TMPDIR/run/ovpn-server"
    for mode in empty error emptyarray; do
        b="$BATS_TEST_TMPDIR/bin"
        case $mode in
            empty)      printf '#!/bin/sh\nexit 0\n' > "$b/freewrt-provider" ;;
            error)      printf '#!/bin/sh\nexit 1\n' > "$b/freewrt-provider" ;;
            emptyarray) printf '#!/bin/sh\necho "[]"\n' > "$b/freewrt-provider" ;;
        esac
        chmod +x "$b/freewrt-provider"
        run env FREEWRT_PROVIDER_BIN="$b/freewrt-provider" timeout 10 sh $S tick --if-idle
        [ "$status" -eq 0 ]
        # Does nothing: runtime files kept, no state write
        [ "$(cat "$BATS_TEST_TMPDIR/run/ovpn-server")" = "ovpn-server-old" ]
        [ ! -e "$BATS_TEST_TMPDIR/run/exitsel.state" ]
        [ ! -e "$BATS_TEST_TMPDIR/run/regions.json" ]
    done
}

@test "tick: regions snapshot stored; backups uses snapshot remotes" {
    tick_env
    b="$BATS_TEST_TMPDIR/bin"
    echo '[{"id":"cn","name":"China","remotes":["cn9.example.com:1194","cn8.example.com:1194"]}]' > "$BATS_TEST_TMPDIR/regions-src.json"
    printf '#!/bin/sh\n[ "$1" = regions ] && cat "%s"\n' "$BATS_TEST_TMPDIR/regions-src.json" > "$b/freewrt-provider"
    chmod +x "$b/freewrt-provider"
    export FREEWRT_PROVIDER_BIN="$b/freewrt-provider"
    # No et-mesh/exits.json: reset branch, snapshot already stored
    run timeout 10 sh $S tick --if-idle
    [ "$status" -eq 0 ]
    [ -s "$BATS_TEST_TMPDIR/run/regions.json" ]
    printf 'node CN 10.99.0.53 cn1 45 0\n' > "$BATS_TEST_TMPDIR/run/candidates"
    run sh $S backups cn1.example.com
    [ "$output" = "$(printf 'cn9.example.com\ncn8.example.com\ncn.example.com')" ]
}

@test "ovpn check: in remotes (not directory), tunnel up -> ok; switch prefers remotes" {
    run sh -c "printf 'residential CN 10.99.1.8 - 30 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_server_check cn9.example.com 0 cn 5 cn9.example.com,cn8.example.com'"
    [ "$output" = "ok" ]
    run sh -c "printf 'residential CN 10.99.1.8 - 30 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_server_check cn9.example.com 60 cn 0 cn9.example.com,cn8.example.com'"
    [ "$output" = "replace cn8.example.com" ]
}

@test "backups: remotes after nodes before cluster, dedup, no primary" {
    run sh -c "printf 'node CN 10.99.0.53 cn1 45 0\nnode CN 10.99.0.9 cn3 30 0\n' | FREEWRT_EXITSEL_MOCK=1 sh -c '. $S; ovpn_backups cn1.example.com cn9.example.com,cn3.example.com'"
    [ "$output" = "$(printf 'cn3.example.com\ncn9.example.com\ncn.example.com')" ]
}
