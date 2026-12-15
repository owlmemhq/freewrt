#!/usr/bin/env bats
# Wireless country code is applied again once the WAN is up (regression).
#
# Symptom: after flashing, the country code is empty (world domain 00,
# 20 dBm, 5G high band no-IR). The only detection ran once at freewrt-vpn
# start, when the WAN (PPPoE especially) is often not up yet; a failure
# was not retried until the next reboot.
#
# Two fixes:
#   1. freewrt-vpn procd trigger: run freewrt-wifi-country again on ifup
#      wan (the script is idempotent).
#   2. freewrt-detect: while the tunnel is up, a failed DNS method must not
#      fall back to the HTTP method through the tunnel, or the exit
#      node's country lands in the wireless regulatory domain.

setup() {
    SBOX="$BATS_TEST_TMPDIR/sbox"
    mkdir -p "$SBOX/bin" "$SBOX/etc/freewrt/country-ips"
    export PATH="$SBOX/bin:$PATH"
    for t in logger; do printf '#!/bin/sh\nexit 0\n' > "$SBOX/bin/$t"; chmod +x "$SBOX/bin/$t"; done
}

# procd trigger (instead of a hotplug file: the component channel only
# updates usr/sbin and init.d)
@test "init: freewrt-vpn runs freewrt-wifi-country on ifup wan via procd trigger" {
    body=$(awk '/^service_triggers\(\)/,/^}/' files/etc/init.d/freewrt-vpn | grep -vE '^\s*#')
    echo "$body" | grep -qE 'procd_add_interface_trigger +"interface\.\*\.up" +wan +/usr/sbin/freewrt-wifi-country'
    [ ! -e files/etc/hotplug.d/iface/91-freewrt-wifi-country ]
}

# freewrt-detect tunnel guard
setup_detect() {
    sed -e "s|^CONF_DIR=.*|CONF_DIR=$SBOX/etc/freewrt/country-ips|" \
        -e "s|^DETECT_LOG=.*|DETECT_LOG=$SBOX/detect.log|" \
        -e "s|/usr/sbin/freewrt-country-ips|$SBOX/bin/freewrt-country-ips|g" \
        files/usr/sbin/freewrt-detect > "$SBOX/detect.sh"
    chmod +x "$SBOX/detect.sh"
    printf '#!/bin/sh\necho 0\n' > "$SBOX/bin/freewrt-country-ips"; chmod +x "$SBOX/bin/freewrt-country-ips"
    # ip stub: TUN0 decides whether tun0 exists; fixed default route
    cat > "$SBOX/bin/ip" <<'STUB'
#!/bin/sh
case "$1 $2" in
    "link show") [ "${TUN0:-0}" = 1 ] && exit 0 || exit 1 ;;
    "route add"|"route del") exit 0 ;;
    *) echo "default via 10.0.0.1 dev eth0" ;;
esac
STUB
    # nslookup stub: the DNS method always fails
    printf '#!/bin/sh\nexit 1\n' > "$SBOX/bin/nslookup"
    # wget stub: HTTP method always gets an IP, ip-api says JP (the exit
    # country seen through the tunnel)
    cat > "$SBOX/bin/wget" <<'STUB'
#!/bin/sh
for a in "$@"; do url="$a"; done
case "$url" in
    *ip-api*|*ipapi*|*ipinfo*) echo '{"countryCode":"JP"}' ;;
    *) echo "1.2.3.4" ;;
esac
STUB
    chmod +x "$SBOX/bin/ip" "$SBOX/bin/nslookup" "$SBOX/bin/wget"
}

@test "detect: HTTP method works while the tunnel is down" {
    setup_detect
    TUN0=0 run "$SBOX/detect.sh" auto
    [ "$status" -eq 0 ]
    [ "$(cat "$SBOX/etc/freewrt/country-ips/current_country")" = "jp" ]
}

@test "detect: tunnel up and DNS method fails -> give up, no HTTP through the tunnel" {
    setup_detect
    TUN0=1 run "$SBOX/detect.sh" auto
    [ "$status" -ne 0 ]
    [ ! -e "$SBOX/etc/freewrt/country-ips/current_country" ]
    echo "$output" | grep -q '"success": false'
}

# The three freewrt-wifi-country rules
setup_wc() {
    sed -e "s|^CC_FILE=.*|CC_FILE=$SBOX/etc/freewrt/country-ips/current_country|" \
        -e "s|/usr/sbin/freewrt-detect|$SBOX/bin/freewrt-detect|g" \
        files/usr/sbin/freewrt-wifi-country > "$SBOX/wc.sh"
    chmod +x "$SBOX/wc.sh"
    echo "$1" > "$SBOX/radio0.country"          # current uci value
    # uci stub: one radio0; get/set/commit recorded in the sandbox
    cat > "$SBOX/bin/uci" <<STUB
#!/bin/sh
[ "\$1" = "-q" ] && shift
case "\$1 \$2" in
    "show wireless") echo "wireless.radio0=wifi-device" ;;
    "get wireless.radio0.country") c=\$(cat $SBOX/radio0.country); [ -n "\$c" ] && echo "\$c" || exit 1 ;;
    "set wireless.radio0.country="*) echo "\${2#wireless.radio0.country=}" > $SBOX/radio0.country ;;
    "commit wireless") touch $SBOX/committed ;;
esac
STUB
    printf '#!/bin/sh\ntouch %s/wifi-reloaded\n' "$SBOX" > "$SBOX/bin/wifi"
    chmod +x "$SBOX/bin/uci" "$SBOX/bin/wifi"
}
# $1 = detection result (empty = detection failed)
stub_detect() {
    if [ -n "$1" ]; then
        printf '#!/bin/sh\necho %s > %s/etc/freewrt/country-ips/current_country\nexit 0\n' "$1" "$SBOX" > "$SBOX/bin/freewrt-detect"
    else
        printf '#!/bin/sh\nexit 1\n' > "$SBOX/bin/freewrt-detect"
    fi
    chmod +x "$SBOX/bin/freewrt-detect"
}

@test "wifi-country: not detected -> leave alone, even with a cached old value" {
    setup_wc "CA"; stub_detect ""
    echo cn > "$SBOX/etc/freewrt/country-ips/current_country"   # cache from last time
    run "$SBOX/wc.sh"
    [ "$status" -eq 0 ]
    [ "$(cat "$SBOX/radio0.country")" = "CA" ]
    [ ! -e "$SBOX/committed" ]
}

@test "wifi-country: detected and different -> overwrite, including manual values" {
    setup_wc "CA"; stub_detect cn
    run "$SBOX/wc.sh"
    [ "$status" -eq 0 ]
    [ "$(cat "$SBOX/radio0.country")" = "CN" ]
    [ -e "$SBOX/committed" ]
    sleep 0.3; [ -e "$SBOX/wifi-reloaded" ]
}

@test "wifi-country: detected and same -> no commit" {
    setup_wc "CN"; stub_detect cn
    run "$SBOX/wc.sh"
    [ "$status" -eq 0 ]
    [ ! -e "$SBOX/committed" ]
}

@test "wifi-country: result 00 or invalid -> leave alone" {
    setup_wc ""; stub_detect 00
    run "$SBOX/wc.sh"
    [ -z "$(cat "$SBOX/radio0.country")" ]
    [ ! -e "$SBOX/committed" ]
}
