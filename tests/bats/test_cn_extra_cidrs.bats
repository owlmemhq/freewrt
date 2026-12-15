#!/usr/bin/env bats
# Supplementary domestic ranges: the country list assigns by
# registration holder, so Alibaba Cloud's mainland 8.128.0.0/10
# (registered in the US) is missing and a router in CN sent domestic
# sites hosted there into the tunnel. freewrt-vpn-routing adds such
# ranges to the cn list.

R=files/usr/sbin/freewrt-vpn-routing

setup() {
    T="$BATS_TEST_TMPDIR"; mkdir -p "$T/bin" "$T/conf"
    # Extract two functions to run (the script ends in case "$1";
    # sourcing it whole would exit)
    awk '/^cn_extra_cidrs\(\) \{/,/^}/' "$R" > "$T/fn.sh"
    awk '/^populate_domestic_set\(\) \{/,/^}/' "$R" >> "$T/fn.sh"
    # Fake nft: record batch file contents; get element always says yes
    cat > "$T/bin/nft" <<'STUB'
#!/bin/sh
[ "$1" = "-f" ] && cat "$2" >> "$NFT_LOG"
exit 0
STUB
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"
    chmod +x "$T/bin/nft" "$T/bin/logger"
    printf '1.0.1.0/24\n1.0.2.0/23\n' > "$T/cn.txt"
    printf '1.0.16.0/20\n' > "$T/jp.txt"
}

run_populate() {
    env PATH="$T/bin:$PATH" NFT_LOG="$T/nft.log" FREEWRT_VPN_MOCK=1 FREEWRT_VPN_ROUTER_COUNTRY="$2" FREEWRT_VPN_UCI_SERVER="$3" \
        FREEWRT_CONFIG_DIR="$T/conf" sh -c ". $T/fn.sh; populate_domestic_set $1"
}

@test "supplementary ranges include Alibaba mainland 8.128.0.0/10, not its overseas ranges" {
    run sh -c "$(awk '/^cn_extra_cidrs\(\) \{/,/^}/' "$R"); cn_extra_cidrs"
    [ "$status" -eq 0 ]
    grep -qx '8.128.0.0/10' <<<"$output"
    ! grep -q '^8\.2[0-9][0-9]\.' <<<"$output"
    # Every line is a valid CIDR
    ! grep -qvE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' <<<"$output"
}

@test "router in CN (forward): cn list loads with supplementary ranges" {
    run run_populate "$T/cn.txt" cn us.example.com
    [ "$status" -eq 0 ]
    grep -q 'add element inet fw4 freewrt_domestic { 8.128.0.0/10 }' "$T/nft.log"
    grep -q 'add element inet fw4 freewrt_domestic { 1.0.1.0/24 }' "$T/nft.log"
}

@test "router abroad (reverse): cn list also loads supplementary ranges" {
    run run_populate "$T/cn.txt" us cn.example.com
    [ "$status" -eq 0 ]
    grep -q '{ 8.128.0.0/10 }' "$T/nft.log"
}

@test "another country list does not get the CN supplementary ranges" {
    run run_populate "$T/jp.txt" jp us.example.com
    [ "$status" -eq 0 ]
    grep -q '{ 1.0.16.0/20 }' "$T/nft.log"
    ! grep -q '8.128.0.0/10' "$T/nft.log"
}

# -- Packets to the router itself get no direct mark (PPPoE case) -----

@test "both prerouting chains start with local-destination return" {
    n=$(grep -c '^chain freewrt_prerouting {' "$R"); [ "$n" -eq 2 ]
    # In each prerouting template it precedes all mark/domestic rules
    awk '/^chain freewrt_prerouting \{/{f=1; seen=0; next} f&&/fib daddr type local return/{seen=1} f&&/(mark set|@freewrt_domestic)/{ if(!seen){bad=1} } f&&/^}/{f=0} END{exit bad}' "$R"
    [ "$(grep -c '^    fib daddr type local return$' "$R")" -eq 2 ]
}

@test "fast path: missing this rule must not count as already correct" {
    grep -q 'current_has_local=.*fib daddr type local return' "$R"
    grep -q '\[ "\$current_has_local" = "0" \] && already_correct=0' "$R"
}
