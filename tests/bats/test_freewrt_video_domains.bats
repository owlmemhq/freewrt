#!/usr/bin/env bats
# Unit tests for freewrt-video-domains
# Run: bats tests/bats/test_freewrt_video_domains.bats

SCRIPT="${BATS_TEST_DIRNAME}/../../files/usr/sbin/freewrt-video-domains"
FIX="${BATS_TEST_DIRNAME}/fixtures"

setup() {
    export FREEWRT_VIDEO_ROOT="$(mktemp -d)"
    export FREEWRT_VIDEO_MOCK=1
    mkdir -p "${FREEWRT_VIDEO_ROOT}/etc/freewrt"
    mkdir -p "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d"
    mkdir -p "${FREEWRT_VIDEO_ROOT}/var/lock"
    mkdir -p "${FREEWRT_VIDEO_ROOT}/var/log"
}

teardown() {
    rm -rf "$FREEWRT_VIDEO_ROOT"
}

@test "script exists and is executable" {
    [ -x "$SCRIPT" ]
}

@test "invoked without args prints usage and exits 2" {
    run "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Usage:"* ]]
}

@test "parse-list: strips comments, blanks, whitespace, lowercases" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/in.txt"
    run "$SCRIPT" parse-list "${FREEWRT_VIDEO_ROOT}/in.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == *"netflix.ca"* ]]
    [[ "$output" == *"bilivideo.com"* ]]
    [[ "$output" == *"apdcdn.tc.qq.com"* ]]
    [[ "$output" != *"#"* ]]
    [[ "$output" != *"comment line"* ]]
}

@test "parse-list: returns empty for missing file" {
    run "$SCRIPT" parse-list "${FREEWRT_VIDEO_ROOT}/nope.txt"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "parse-list: handles uppercase input by lowercasing" {
    echo "FOO.BAR.com" > "${FREEWRT_VIDEO_ROOT}/up.txt"
    run "$SCRIPT" parse-list "${FREEWRT_VIDEO_ROOT}/up.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == "foo.bar.com" ]]
}

@test "validate-domain: accepts valid domains" {
    run "$SCRIPT" validate-domain "foo.example.com"
    [ "$status" -eq 0 ]
    run "$SCRIPT" validate-domain "a.b"
    [ "$status" -eq 0 ]
    run "$SCRIPT" validate-domain "x-y.example.net"
    [ "$status" -eq 0 ]
}

@test "validate-domain: rejects double-dot, leading-dot, trailing-dot" {
    run "$SCRIPT" validate-domain "foo..bar"
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate-domain ".foo.bar"
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate-domain "foo.bar."
    [ "$status" -ne 0 ]
}

@test "validate-domain: rejects leading/trailing dash, bare hostname, empty, illegal chars" {
    run "$SCRIPT" validate-domain "-foo.bar"
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate-domain "foo.bar-"
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate-domain "nodot"
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate-domain ""
    [ "$status" -ne 0 ]
    run "$SCRIPT" validate-domain "foo!bar.com"
    [ "$status" -ne 0 ]
}

@test "merge: combines remote + local, deduped" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    cp "$FIX/domains-local-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local"
    run "$SCRIPT" merge
    [ "$status" -eq 0 ]
    [[ "$output" == *"netflix.ca"* ]]
    [[ "$output" == *"my.custom-cdn.example.com"* ]]
    local n
    n=$(echo "$output" | grep -cx "hdslb.com")
    [ "$n" = "1" ]
}

@test "merge: works with only remote present" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" merge
    [ "$status" -eq 0 ]
    [[ "$output" == *"netflix.ca"* ]]
}

@test "merge: works with only local present" {
    cp "$FIX/domains-local-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local"
    run "$SCRIPT" merge
    [ "$status" -eq 0 ]
    [[ "$output" == *"my.custom-cdn.example.com"* ]]
}

@test "merge: empty when no files" {
    run "$SCRIPT" merge
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "render-dnsmasq: produces nftset directives" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" render-dnsmasq
    [ "$status" -eq 0 ]
    [[ "$output" == *"nftset=/netflix.ca/4#inet#fw4#freewrt_video"* ]]
    [[ "$output" == *"nftset=/bilivideo.com/4#inet#fw4#freewrt_video"* ]]
    [[ "$output" == *"# Auto-generated"* ]]
}

@test "render-dnsmasq: skips blank/invalid domains from merge output" {
    printf "\nnetflix.ca\n\n" > "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" render-dnsmasq
    [ "$status" -eq 0 ]
    local n
    n=$(echo "$output" | grep -c "^nftset=")
    [ "$n" = "1" ]
}

@test "enable: writes dnsmasq include with merged domains" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" enable
    [ "$status" -eq 0 ]
    local conf="${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf"
    [ -f "$conf" ]
    grep -q "nftset=/netflix.ca/4#inet#fw4#freewrt_video" "$conf"
}

@test "enable: writes atomically via .new then rename" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" enable
    [ "$status" -eq 0 ]
    [ ! -f "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf.new" ]
}

@test "disable: removes dnsmasq include" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    "$SCRIPT" enable
    run "$SCRIPT" disable
    [ "$status" -eq 0 ]
    [ ! -f "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf" ]
}

@test "add: appends valid domain to local file" {
    run "$SCRIPT" add "foo.example.com"
    [ "$status" -eq 0 ]
    grep -qx "foo.example.com" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local"
}

@test "add: rejects invalid domain" {
    run "$SCRIPT" add "not_a_domain"
    [ "$status" -ne 0 ]
}

@test "add: idempotent — duplicate not appended" {
    "$SCRIPT" add "foo.example.com"
    "$SCRIPT" add "foo.example.com"
    local n
    n=$(grep -cx "foo.example.com" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local")
    [ "$n" = "1" ]
}

@test "remove: deletes existing domain" {
    "$SCRIPT" add "foo.example.com"
    run "$SCRIPT" remove "foo.example.com"
    [ "$status" -eq 0 ]
    ! grep -qx "foo.example.com" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local" || false
}

@test "remove: idempotent when domain absent" {
    touch "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local"
    run "$SCRIPT" remove "not.present.example"
    [ "$status" -eq 0 ]
}

@test "add: releases lock on success" {
    "$SCRIPT" add "foo.example.com"
    [ ! -f "${FREEWRT_VIDEO_ROOT}/var/lock/freewrt-video.lock" ]
}

@test "refresh: successful curl updates remote and last_refresh" {
    export FREEWRT_VIDEO_URL="https://lists.example.com/direct.txt"
    export FREEWRT_VIDEO_MOCK_CURL_OK=1
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/mock-fetch.txt"
    export FREEWRT_VIDEO_MOCK_CURL_PAYLOAD="${FREEWRT_VIDEO_ROOT}/mock-fetch.txt"

    run "$SCRIPT" refresh
    [ "$status" -eq 0 ]
    [ -f "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote" ]
    grep -q "netflix.ca" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
}

@test "refresh: failed curl preserves old remote" {
    export FREEWRT_VIDEO_URL="https://lists.example.com/direct.txt"
    echo "OLD.CONTENT" > "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    export FREEWRT_VIDEO_MOCK_CURL_OK=0

    run "$SCRIPT" refresh
    [ "$status" -ne 0 ]
    grep -q "OLD.CONTENT" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
}

@test "refresh: empty payload is treated as failure" {
    export FREEWRT_VIDEO_URL="https://lists.example.com/direct.txt"
    echo "OLD.CONTENT" > "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    export FREEWRT_VIDEO_MOCK_CURL_OK=1
    echo -n "" > "${FREEWRT_VIDEO_ROOT}/empty.txt"
    export FREEWRT_VIDEO_MOCK_CURL_PAYLOAD="${FREEWRT_VIDEO_ROOT}/empty.txt"

    run "$SCRIPT" refresh
    [ "$status" -ne 0 ]
    grep -q "OLD.CONTENT" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
}

@test "status: outputs expected lines under MOCK" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"video_direct:"* ]]
    [[ "$output" == *"split_mode:"* ]]
    [[ "$output" == *"domains:"* ]]
}

@test "list: tags source on each domain" {
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    cp "$FIX/domains-local-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.local"
    run "$SCRIPT" list
    [ "$status" -eq 0 ]
    [[ "$output" == *"remote netflix.ca"* ]]
    [[ "$output" == *"local my.custom-cdn.example.com"* ]]
}

@test "enable is a no-op when video_direct=0" {
    export FREEWRT_VIDEO_DIRECT=0
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" enable
    [ "$status" -eq 0 ]
    [ ! -f "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf" ]
}

@test "reverse mode: also fills @freewrt_video, video segments direct" {
    # The direction flipped twice; keep both turns recorded here:
    #   1. A CN video service would not play -> reverse filled
    #      @freewrt_domestic (into the tunnel)
    #   2. Video stream servers must go direct -> back to
    #      @freewrt_video (direct)
    # Now both directions fill @freewrt_video; no split_mode fork.
    export FREEWRT_SPLIT_MODE=reverse
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" enable
    [ "$status" -eq 0 ]
    [ -f "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf" ]
    grep -q "nftset=/netflix.ca/4#inet#fw4#freewrt_video" "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf"
    ! grep -q "freewrt_domestic" "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf" || false
}

@test "forward mode: still fills @freewrt_video, domestic video direct" {
    export FREEWRT_SPLIT_MODE=forward
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" enable
    [ "$status" -eq 0 ]
    grep -q "nftset=/netflix.ca/4#inet#fw4#freewrt_video" "${FREEWRT_VIDEO_ROOT}/etc/dnsmasq.d/freewrt-video.conf"
}

@test "status shows the target set for on-site diagnosis" {
    export FREEWRT_SPLIT_MODE=reverse
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"freewrt_video"* ]]
}

@test "freewrt-vpn-routing: reverse emits the @freewrt_video mark, before domestic return" {
    # Both directions direct. Two places must agree: the heredoc emits
    # the rule, and reload's "already correct" test derives want_video
    # from video_direct, or rules never install while looking installed
    # (the earlier reverse flip missed the fast path exactly this way).
    R=files/usr/sbin/freewrt-vpn-routing
    reverse=$(awk '/if \[ "\$mode" = "reverse" \]; then/{f=1} f{print} f && /^    else$/{exit}' "$R")
    grep -q 'video_rule="    ip daddr @freewrt_video counter meta mark set 0x200"' <<<"$reverse"
    # Order: the video mark must precede the @freewrt_domestic return,
    # or a video IP inside a CN range returns into the tunnel first and
    # this rule never matches
    v=$(grep -n '${video_rule}' <<<"$reverse" | head -1 | cut -d: -f1)
    d=$(grep -n 'ip daddr @freewrt_domestic return' <<<"$reverse" | head -1 | cut -d: -f1)
    [ -n "$v" ] && [ -n "$d" ] && [ "$v" -lt "$d" ]
    # Fast path no longer splits by direction
    ! grep -q '\[ "\$mode" != "reverse" \]' "$R" || false
}

@test "freewrt-video-domains: target_set does not fork on split_mode (both @freewrt_video)" {
    body=$(awk '/^target_set\(\)/,/^}/' files/usr/sbin/freewrt-video-domains)
    ! grep -q 'freewrt_domestic' <<<"$body" || false
    ! grep -q 'split_mode' <<<"$body" || false
}

@test "enable order: nft set and routing first, dnsmasq restart last (else LAN DNS dark)" {
    # Measured: cmd_enable used to restart dnsmasq before reloading
    # routing; with the set absent from the live ruleset dnsmasq died
    # with "nftset ... No such file or directory" and nothing resolved.
    body=$(awk '/^cmd_enable\(\)/,/^}/' files/usr/sbin/freewrt-video-domains)
    r=$(grep -n 'freewrt-vpn-routing reload' <<<"$body" | head -1 | cut -d: -f1)
    d=$(grep -n 'init.d/dnsmasq restart' <<<"$body" | head -1 | cut -d: -f1)
    [ -n "$r" ] && [ -n "$d" ] && [ "$r" -lt "$d" ]
    grep -q 'ensure_target_set' <<<"$body"
    # If the set cannot be created, do not restart dnsmasq anyway
    ens=$(awk '/^ensure_target_set\(\)/,/^}/' files/usr/sbin/freewrt-video-domains)
    grep -q 'nft add set' <<<"$ens"
    grep -q 'return 1' <<<"$ens"
}

@test "repo-wide: no tr character classes in shell scripts (BusyBox maps literally)" {
    # Measured: tr '[:upper:]' '[:lower:]' on BusyBox turns u->l, p->w
    # (literal character mapping, p appears twice, later wins).
    # Effect 1: video domains apdcdn->awdcdn, vpic->vwic, pgdt->wgdt;
    #           any domain with p/u silently never split-routed.
    # Effect 2: freewrt-detect turned no (Norway) into NP, matching
    #           NP|NPL, judged as Nepal.
    # The warning existed in one script while two others kept the bug,
    # hence this gate.
    hits=""
    for f in files/usr/sbin/freewrt-* files/etc/init.d/freewrt-*; do
        [ -f "$f" ] || continue
        sed 's/#.*//' "$f" | grep -qE "tr +['\"]?\[:" && hits="$hits $f"
    done
    [ -z "$hits" ] || { echo "these files use tr character classes: $hits"; false; }
}

@test "list rendering: domains with p/u must not be renamed (BusyBox tr trap regression)" {
    # The old cases only used domains without p/u (netflix.ca), so the
    # bug was never exercised.
    printf 'apdcdn.tc.qq.com\nvpic.video.qq.com\npgdt.gtimg.cn\npuui.qpic.cn\nsoku.com\n' \
        > "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    run "$SCRIPT" render-dnsmasq
    [ "$status" -eq 0 ]
    for d in apdcdn.tc.qq.com vpic.video.qq.com pgdt.gtimg.cn puui.qpic.cn soku.com; do
        grep -q "nftset=/$d/" <<<"$output"
    done
    for bad in awdcdn vwic wgdt wlli sokl; do
        ! grep -q "$bad" <<<"$output" || false
    done
}

@test "reverse mode: EasyTier peer ports always via WAN (else tunnel loops into itself)" {
    # Measured: 152 of 221 dport=21480 connections had entered the
    # tunnel, showing as stuck ConnectingDst sessions on the relaying
    # peer. An IP allowlist like @freewrt_ovpn_upstream cannot work
    # here: p2p peer addresses are learned at runtime.
    R=files/usr/sbin/freewrt-vpn-routing
    rev=$(awk '/if \[ "\$mode" = "reverse" \]; then/{f=1} f{print} f && /^    else$/{exit}' "$R")
    out=$(awk '/chain freewrt_output/{f=1} f{print} f && /^}/{exit}' <<<"$rev")
    grep -q 'th dport 21480 counter meta mark set 0x200' <<<"$out"
    grep -q 'th dport 65000-65499 counter meta mark set 0x200' <<<"$out"
    # Must precede the @freewrt_domestic return, or domestic peers
    # return into the tunnel first.
    # Strip comment lines before comparing order: comments also mention
    # the @freewrt_domestic return and would match first.
    code=$(sed 's/#.*//' <<<"$out" | grep -v '^[[:space:]]*$')
    p=$(grep -n 'th dport 21480' <<<"$code" | head -1 | cut -d: -f1)
    d=$(grep -n '@freewrt_domestic return' <<<"$code" | head -1 | cut -d: -f1)
    [ -n "$p" ] && [ -n "$d" ] && [ "$p" -lt "$d" ]
    # Output only, never prerouting (that would hijack LAN clients
    # connecting to these ports)
    pre=$(awk '/chain freewrt_prerouting/{f=1} f{print} f && /^}/{exit}' <<<"$rev" | sed 's/#.*//')
    ! grep -q '21480' <<<"$pre" || false
}

@test "fast path must know the EasyTier port exceptions, else rules never rewrite after upgrade" {
    R=files/usr/sbin/freewrt-vpn-routing
    code=$(sed 's/#.*//' "$R")
    grep -q 'current_has_meshports=.*freewrt_output.*dport 21480' <<<"$code"
    grep -q '\[ "\$mode" = "reverse" \] && \[ "\$current_has_meshports" = "0" \]' <<<"$code"
}

@test "component/video mirror addresses: core carries no operator mirror default" {
    # Component updates use freewrt.update.url + /etc/freewrt/update.pub
    # (off by default); the video list source lives in freewrt.lists.*.
    code=$(grep -vE '^\s*#' files/etc/init.d/freewrt-vpn)
    ! grep -q 'component_url' <<<"$code" || false
    ! grep -q 'video_url' <<<"$code" || false
    grep -q 'freewrt.update.url' files/usr/sbin/freewrt-components
}

@test "refresh: no video_url configured keeps existing list, no fetch" {
    echo "OLD.CONTENT" > "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
    export FREEWRT_VIDEO_MOCK_CURL_OK=1
    cp "$FIX/domains-remote-sample.txt" "${FREEWRT_VIDEO_ROOT}/mock-fetch.txt"
    export FREEWRT_VIDEO_MOCK_CURL_PAYLOAD="${FREEWRT_VIDEO_ROOT}/mock-fetch.txt"
    run "$SCRIPT" refresh
    [ "$status" -eq 0 ]
    grep -q "OLD.CONTENT" "${FREEWRT_VIDEO_ROOT}/etc/freewrt/video-domains.remote"
}
