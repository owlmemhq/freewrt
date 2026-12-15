#!/usr/bin/env bats
# LuCI provider page (docs/provider.md): account login and server list
# replaced by the provider page; first boot sets no root password and a
# random per-device Wi-Fi key; check-update stays offline until an update
# channel is configured.

V=files/usr/lib/lua/luci/view/vpn/settings.htm
C=files/usr/lib/lua/luci/controller/vpn.lua
Z=files/etc/uci-defaults/zzz-defaults
U=files/usr/sbin/check-update

@test "ui: shows current provider (freewrt.main.provider, default manual); manual has upload and mesh forms" {
    grep -q 'uci:get("freewrt", "main", "provider")' "$V"
    grep -q 'provider = "manual"' "$V"
    grep -q 'id="ovpn-file"' "$V"
    grep -q 'accept=".ovpn"' "$V"
    for id in manual-username manual-password mesh-enabled mesh-network-name \
              mesh-secret mesh-peers mesh-ipv4 mesh-exit btn-provider-save; do
        grep -q "id=\"$id\"" "$V" || { echo "missing #$id"; return 1; }
    done
    grep -q 'api_provider_save' "$V"
    grep -q 'api_provider_remove' "$V"
}

@test "ui: account login, server list and auth banner are gone" {
    for pat in api_login api_logout api_set_server refreshServerList \
               authReasonMsg codeToISO server-list login-form; do
        if grep -q "$pat" "$V" "$C"; then echo "still contains $pat"; return 1; fi
    done
}

@test "ui: banner prompts to set a root password, links to the system admin page" {
    grep -q 'id="root-password-banner"' "$V"
    grep -q 't.root_password_warning' "$V"
    grep -q 'admin/system/admin' "$V"
    grep -q 'root_password_set' "$C"
}

@test "api: provider save writes manual.ovpn/manual.auth with mode 600 and mesh settings to freewrt.mesh.*" {
    grep -q 'call("api_provider_save")' "$C"
    grep -q 'call("api_provider_remove")' "$C"
    body=$(awk '/^function api_provider_save/,/^end/' "$C")
    grep -q 'chmod 600 " .. MANUAL_OVPN' <<<"$body"
    grep -q 'chmod 600 " .. MANUAL_AUTH' <<<"$body"
    grep -q 'username .. "\\n" .. password' <<<"$body"
    for k in enabled network_name secret peers ipv4 exit; do
        grep -q "uci:set(\"freewrt\", \"mesh\", \"$k\"" <<<"$body" || { echo "mesh missing $k"; return 1; }
    done
    grep -q 'MANUAL_OVPN = "/etc/freewrt/manual.ovpn"' "$C"
    grep -q 'MANUAL_AUTH = "/etc/freewrt/manual.auth"' "$C"
}

@test "api: provider status goes through freewrt-provider, shows known keys only, missing helper is silent" {
    grep -q 'freewrt-provider provider_status' "$C"
    grep -q 'freewrt-provider provider_ready' "$C"
    body=$(awk '/^local function provider_status/,/^end/' "$C")
    grep -q 'pcall' <<<"$body"
    grep -q 'PROVIDER_STATUS_KEYS = { "user", "expires", "plan" }' "$C"
    # The status api carries the provider fields
    body=$(awk '/^function api_get_vpn_status/,/^end/' "$C")
    grep -q 'provider = provider' <<<"$body"
    grep -q 'provider_status = provider_status()' <<<"$body"
    grep -q 'manual_config_present' <<<"$body"
}

@test "api: split mode and gfw_only keep their existing UCI keys" {
    grep -q 'uci:set("freewrt", "vpn", "split_mode"' "$C"
    grep -q 'uci:set("freewrt", "vpn", "gfw_only"' "$C"
    grep -q 'id="gfw-only" onchange="setGfwOnly(this.checked)"' "$V"
    grep -q 'name="split-mode"' "$V"
}

@test "first boot: no root password, none derived from a domain; hostname and SSID are freewrt" {
    if grep -q 'passwd root' "$Z"; then echo "still sets a root password"; return 1; fi
    if grep -q 'SITE_DOMAIN' "$Z"; then echo "still derives a password from the domain"; return 1; fi
    grep -q "hostname='freewrt'" "$Z"
    grep -q "ssid='freewrt'" "$Z"
}

@test "first boot: Wi-Fi key is random per device (16 chars from /dev/urandom), same on every band" {
    grep -q '/dev/urandom' "$Z"
    grep -q 'cut -c1-16' "$Z"
    grep -q 'key="${WIFI_KEY}"' "$Z"
    # Generated once, outside the loop, not one key per iface
    [ "$(grep -c 'WIFI_KEY=""' "$Z")" -eq 1 ]
}

@test "first boot: auto-login hotplug is gone (no account, no auto-login)" {
    [ ! -e files/etc/hotplug.d/iface/90-freewrt-auto-login ]
}

@test "check-update: exits without network when freewrt.update.url or update.pub is missing" {
    grep -q 'uci -q get freewrt.update.url' "$U"
    grep -q '\[ -f /etc/freewrt/update.pub \]' "$U"
    grep -q 'updates_enabled || return 0' "$U"
    grep -q 'updates_enabled || exit 0' "$U"
}

@test "strings: 17 languages, same key count, new page strings present, old account strings gone" {
    n=0
    counts=""
    for f in files/usr/lib/lua/luci/view/vpn/i18n/*.lua; do
        for k in provider provider_manual ovpn_upload mesh_title \
                 root_password_warning wifi_key_label provider_save; do
            grep -q "^    $k = " "$f" || { echo "$f missing $k"; return 1; }
        done
        for k in login logout auth_reason_router_limit select_server server_list; do
            if grep -q "^    $k = " "$f"; then echo "$f still contains $k"; return 1; fi
        done
        counts="$counts $(grep -c '^    [a-z_]* = ' "$f")"
        n=$((n + 1))
    done
    [ "$n" -eq 17 ]
    # All 17 files must have the same key count
    [ "$(echo $counts | tr ' ' '\n' | sort -u | wc -l)" -eq 1 ] || { echo "key counts differ: $counts"; return 1; }
}

@test "strings: generate-i18n.py output matches the committed i18n files" {
    before=$(cat files/usr/lib/lua/luci/view/vpn/i18n/*.lua | md5sum)
    python3 generate-i18n.py >/dev/null
    after=$(cat files/usr/lib/lua/luci/view/vpn/i18n/*.lua | md5sum)
    [ "$before" = "$after" ]
}

@test "first boot: re-running zzz-defaults after an upgrade keeps the existing Wi-Fi key and SSID" {
    # Extract the wifi-iface loop and really run it against a stub uci.
    loop=$(awk '/^for iface in/,/^done/' "$Z")
    run_iface() {
        CUR_KEY="$1" CUR_SSID="$2" WIFI_KEY="RandomKey1234567" \
        SETS="$BATS_TEST_TMPDIR/sets" LOOP="$loop" sh -c '
            : > "$SETS"
            uci() {
                case "$*" in
                    "show wireless") echo "wireless.default_radio0=wifi-iface" ;;
                    "-q get wireless.default_radio0.key") printf "%s" "$CUR_KEY" ;;
                    "-q get wireless.default_radio0.ssid") printf "%s" "$CUR_SSID" ;;
                    set\ *) echo "$2" >> "$SETS" ;;
                esac
            }
            eval "$LOOP"
        '
        cat "$BATS_TEST_TMPDIR/sets"
    }
    # A key and SSID the user chose must survive a re-run
    out=$(run_iface "my-own-password" "HomeNet")
    ! grep -q '\.key=' <<<"$out"
    ! grep -q '\.ssid=' <<<"$out"
    # Fresh flash, no key yet: set freewrt plus the random key
    out=$(run_iface "" "OpenWrt")
    grep -q "wireless.default_radio0.ssid=freewrt" <<<"$out"
    grep -q "wireless.default_radio0.key=RandomKey1234567" <<<"$out"
    # Old shared default (SSID and key both the same domain): replace it
    out=$(run_iface "www.example.com" "www.example.com")
    grep -q "wireless.default_radio0.ssid=freewrt" <<<"$out"
    grep -q "wireless.default_radio0.key=RandomKey1234567" <<<"$out"
}

@test "api: saving with a blank password keeps the saved manual.auth password" {
    body=$(awk '/^function api_provider_save/,/^end/' "$C")
    grep -q 'password = manual_password()' <<<"$body"
    # Extract manual_password and really run it: line 2, empty if no file
    LUA=$(command -v lua5.1 || command -v lua || true)
    [ -n "$LUA" ] || skip "no lua5.1/lua"
    fn=$(awk '/^local function manual_password/,/^end/' "$C" | sed 's/^local //')
    printf 'alice\ns3cret\n' > "$BATS_TEST_TMPDIR/manual.auth"
    out=$(MANUAL_AUTH="$BATS_TEST_TMPDIR/manual.auth" FN="$fn" "$LUA" -e '
        MANUAL_AUTH = os.getenv("MANUAL_AUTH")
        loadstring(os.getenv("FN"))()
        io.write(manual_password())')
    [ "$out" = "s3cret" ]
    out=$(MANUAL_AUTH="$BATS_TEST_TMPDIR/nope.auth" FN="$fn" "$LUA" -e '
        MANUAL_AUTH = os.getenv("MANUAL_AUTH")
        loadstring(os.getenv("FN"))()
        io.write("[" .. manual_password() .. "]")')
    [ "$out" = "[]" ]
}

@test "ui: video list link is not hard-coded; shown only when freewrt.lists.video_url is set" {
    if grep -q 'github.com/.*direct.txt' "$V"; then echo "list URL still hard-coded"; return 1; fi
    grep -q 'uci:get("freewrt", "lists", "video_url")' "$V"
}
