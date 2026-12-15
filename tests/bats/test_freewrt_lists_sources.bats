#!/usr/bin/env bats
# List sources: all from UCI freewrt.lists.*, defaults are public
# upstreams. Curated lists with no public upstream (force-cn, video)
# are not fetched when unconfigured; the baked-in copy stands. Failed
# or implausible fetches always keep the existing copy.

setup() {
    T="$BATS_TEST_TMPDIR"; mkdir -p "$T/bin"
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/uci"
    chmod +x "$T/bin"/*
    export PATH="$T/bin:$PATH"
}

@test "force-cn: no URL configured means no fetch, baked copy kept, success" {
    echo '1.12.0.0/20' > "$T/force.txt"
    run env FREEWRT_FORCE_CN_DST="$T/force.txt" FREEWRT_FORCE_CN_TMP="$T/new" \
        sh files/usr/sbin/freewrt-force-cn-refresh
    [ "$status" -eq 0 ]
    [ "$(cat "$T/force.txt")" = '1.12.0.0/20' ]
}

@test "force-cn: configured URL returning junk keeps existing copy" {
    cat > "$T/bin/wget" <<'SH'
#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in -O) out=$2; shift 2 ;; *) shift ;; esac; done
echo '<html>not a list</html>' > "$out"
SH
    chmod +x "$T/bin/wget"
    echo '1.12.0.0/20' > "$T/force.txt"
    run env FREEWRT_FORCE_CN_URL="https://lists.example.com/force.txt" \
        FREEWRT_FORCE_CN_DST="$T/force.txt" FREEWRT_FORCE_CN_TMP="$T/new" \
        sh files/usr/sbin/freewrt-force-cn-refresh
    [ "$status" -ne 0 ]
    [ "$(cat "$T/force.txt")" = '1.12.0.0/20' ]
}

@test "country-ips: public ipdeny + APNIC defaults, UCI can override" {
    grep -q 'freewrt.lists.country_ips_url' files/usr/sbin/freewrt-country-ips
    grep -q 'www.ipdeny.com/ipblocks/data/aggregated/%s-aggregated.zone' files/usr/sbin/freewrt-country-ips
    grep -q 'freewrt.lists.apnic_url' files/usr/sbin/freewrt-country-ips
    grep -q 'ftp.apnic.net' files/usr/sbin/freewrt-country-ips
}

@test "country-ips: implausible fetch does not replace existing copy" {
    cat > "$T/bin/wget" <<'SH'
#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in -O) out=$2; shift 2 ;; *) shift ;; esac; done
echo '<html>error</html>' > "$out"
SH
    chmod +x "$T/bin/wget"
    mkdir -p "$T/conf"
    printf '1.0.1.0/24\n' > "$T/conf/cn.txt"
    run env FREEWRT_COUNTRY_IPS_DIR="$T/conf" sh files/usr/sbin/freewrt-country-ips update cn
    [ "$(cat "$T/conf/cn.txt")" = '1.0.1.0/24' ]
}

@test "detect: public IP/country services UCI-configurable, public defaults with fallbacks" {
    grep -q 'freewrt.lists.detect_ip_urls' files/usr/sbin/freewrt-detect
    grep -q 'api.ipify.org' files/usr/sbin/freewrt-detect
    grep -q 'icanhazip.com' files/usr/sbin/freewrt-detect
    grep -q 'freewrt.lists.detect_country_urls' files/usr/sbin/freewrt-detect
    grep -q 'ip-api.com' files/usr/sbin/freewrt-detect
    grep -q 'ipinfo.io' files/usr/sbin/freewrt-detect
}

@test "video-domains: source only from UCI, no hard-coded upstream" {
    grep -q 'freewrt.lists.video_url' files/usr/sbin/freewrt-video-domains
    ! grep -qE 'https?://' files/usr/sbin/freewrt-video-domains
}
