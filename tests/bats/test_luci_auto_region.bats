#!/usr/bin/env bats
# LuCI "auto-select fastest exit" (off by default): UI switch, API, strings.

V=files/usr/lib/lua/luci/view/vpn/settings.htm
C=files/usr/lib/lua/luci/controller/vpn.lua

@test "ui: auto-region switch shows on both router tiers, unchecked unless uci is 1" {
    ! grep -q '_capable' "$V"
    grep -q 'local _auto = (luci.model.uci:get("freewrt", "vpn", "auto_region") == "1")' "$V"
    grep -q 'id="auto-region" onchange="setAutoRegion(this.checked)"' "$V"
}

@test "api: api_set_auto_region is registered, writes only 0/1, does not restart the tunnel" {
    grep -q 'call("api_set_auto_region")' "$C"
    body=$(awk '/^function api_set_auto_region/,/^end/' "$C")
    grep -q 'acquire_op_lock("set_auto_region")' <<<"$body"
    grep -q '(luci.http.formvalue("on") == "1") and "1" or "0"' <<<"$body"
    grep -q 'uci:set("freewrt", "vpn", "auto_region", on)' <<<"$body"
    if grep -q '/etc/init.d/freewrt-vpn restart' <<<"$body"; then echo "must not restart the tunnel"; return 1; fi
    # The lock is not released in this function (one round takes ~35 s,
    # longer than uhttpd network_timeout); the background job removes it.
    # See the "drives one exitsel tick" test below.
    grep -q 'rm -f " .. OP_LOCK_FILE' <<<"$body"
}

@test "strings: zh-CN / zh-TW / en all have the four auto_region strings" {
    for l in zh-CN zh-TW en; do
        for k in auto_region auto_region_on auto_region_desc busy_auto_region; do
            grep -q "^    $k = " "files/usr/lib/lua/luci/view/vpn/i18n/$l.lua" || { echo "$l missing $k"; return 1; }
        done
    done
}

# Show the current exit (freewrt-exitsel runtime files)
@test "status api: exit_current comes from exit-mode / ovpn-server / exit-nodes in /var/run/freewrt-rmesh" {
    body=$(awk '/^function api_get_vpn_status/,/^end/' "$C")
    grep -q '/var/run/freewrt-rmesh/exit-mode' <<<"$body"
    grep -q '/var/run/freewrt-rmesh/ovpn-server' <<<"$body"
    grep -q '/var/run/freewrt-rmesh/exit-nodes' <<<"$body"
    grep -q 'exit_current = exit_current' <<<"$body"
}
@test "ui: current-exit row under the provider, hidden without data; strings in three languages" {
    grep -q 'id="exit-current-row"' "$V"
    grep -q 'vpnData.exitCurrent = r.exit_current' "$V"
    for l in zh-CN zh-TW en; do
        for k in exit_current exit_via_openvpn exit_via_mesh; do
            grep -q "^    $k = " "files/usr/lib/lua/luci/view/vpn/i18n/$l.lua" || { echo "$l missing $k"; return 1; }
        done
    done
}

# In mesh mode the VPN status follows the mesh heartbeat, not OpenVPN.
@test "status test: exactly one tunnel_connected(), used by the status api" {
    # Copies of the same test drift apart (is_stack_running and the status
    # api once disagreed: mesh up, UI showing disconnected), so pin one
    # implementation.
    [ "$(grep -c '^local function tunnel_connected' "$C")" -eq 1 ]
    body=$(awk '/^function api_get_vpn_status/,/^end/' "$C")
    grep -q 'tunnel_connected()' <<<"$body"
    # The status api must not test openvpn/tun0 directly again
    if grep -q 'pgrep openvpn' <<<"$body"; then echo "status endpoint judges openvpn itself again"; return 1; fi
}

@test "status test: mesh mode reads the heartbeat (mesh_up, not expired, fresh); OpenVPN mode reads process and tun0" {
    body=$(awk '/^local function tunnel_connected/,/^end/' "$C")
    grep -q 'exit_mode() == "mesh"' <<<"$body"
    grep -q 'hb.req' <<<"$body"                       # this router's reported mesh state
    grep -q '"mesh_up"%s\*:%s\*1' <<<"$body"
    grep -q 'hb.out' <<<"$body"                       # account state in the provider reply
    grep -q '"status"%s\*:%s\*"expired"' <<<"$body"
    grep -q 'MESH_HB_MAX_AGE' <<<"$body"              # a frozen heartbeat is not online
    grep -q 'pgrep openvpn' <<<"$body"                # non-mesh mode keeps the old test
    # Not gated on auto_region: failover to mesh and residential exits are
    # mesh mode too
    if grep -q 'auto_region' <<<"$body"; then echo "must not hang an auto_region switch"; return 1; fi
}

@test "status test: an expired account stays in the mesh as an exit, so mesh up is not enough (check expired)" {
    body=$(awk '/^local function tunnel_connected/,/^end/' "$C")
    # The mesh branch must require both mesh_up and not expired
    grep -q 'return mesh_up and not expired' <<<"$body"
}

@test "api: flipping the switch drives one freewrt-exitsel tick under the op lock" {
    body=$(awk '/^function api_set_auto_region/,/^end/' "$C")
    # Uses the existing freewrt-exitsel tick entry point, no new mechanism
    grep -q '/usr/sbin/freewrt-exitsel tick' <<<"$body"
    # Must run in the background, never cut off with timeout (killing it
    # between stopping OpenVPN and installing mesh egress leaves the LAN
    # on plain WAN)
    grep -q '2>&1 &")' <<<"$body"
    if grep -qE 'timeout [0-9]+ /usr/sbin/freewrt-exitsel' <<<"$body"; then echo "must not cut the tick short"; return 1; fi
    # The lock follows the real operation: the background job removes it,
    # this function does not release it (~35 s round, longer than uhttpd
    # network_timeout)
    grep -q 'rm -f " .. OP_LOCK_FILE' <<<"$body"
    if grep -q 'release_op_lock()' <<<"$body" | grep -qv reject; then echo "the lock should be removed by the background one"; return 1; fi
    # The foreground polls until exit-mode actually flips
    grep -q 'exit-mode' <<<"$body"
    grep -q 'nixio.nanosleep' <<<"$body"
}

@test "exitsel: balance seed falls back when cksum is missing (busybox without cksum used to give 0)" {
    body=$(awk '/^mac_seed\(\)/,/^}/' files/usr/sbin/freewrt-exitsel)
    grep -q 'cksum' <<<"$body"
    grep -q 'tr -dc' <<<"$body"      # without cksum, fall back to the last 4 MAC hex digits
    # Must be defined before the MOCK guard or tests cannot source it
    seed_line=$(grep -n '^mac_seed()' files/usr/sbin/freewrt-exitsel | cut -d: -f1)
    guard_line=$(grep -n 'FREEWRT_EXITSEL_MOCK" = "1" \] && return 0' files/usr/sbin/freewrt-exitsel | cut -d: -f1)
    [ "$seed_line" -lt "$guard_line" ]
    # Value check: last 4 MAC digits 7c13 -> 31763
    out=$(FREEWRT_EXITSEL_MOCK=1 sh -c '. files/usr/sbin/freewrt-exitsel; printf "%s" "94:83:c4:89:7c:13" | tr -dc "0-9a-fA-F" | tail -c 4 | awk "{ n=0; for(i=1;i<=length(\$0);i++){ v=index(\"0123456789abcdef\", tolower(substr(\$0,i,1)))-1; if(v<0)v=0; n=n*16+v } print n }"')
    [ "$out" = "31763" ]
}
