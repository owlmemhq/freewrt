#!/usr/bin/env bats
# Field incident: when render_gfwlist's awk was killed mid-run (suspected OOM), a truncated gfwlist.conf
# replaced the good file; dnsmasq could not start, LAN DNS went fully dark, and the file being on flash
# meant rebooting could not save it. Pinned here: on awk failure or failed validation of the new file, the
# old file stays untouched; an already-bad file is emptied before dnsmasq starts.
#
# Field incident, same machine: gfwlist.conf was 647168 bytes (a multiple of 4096), last line
# `server=/zhuich` with no newline — render's mv from /tmp (tmpfs) to flash (ubifs) was a cross-filesystem
# copy in disguise, and a reboot mid-copy left a truncated file. Worse, the earlier fix sat after
# start_service's DNS wait; the bad file broke DNS, the fix never ran, and LAN DNS stayed dark about 7 hours.
# Pinned here as well: validate first thing at start-up; empty a bad file and restart dnsmasq once; a good
# file causes no needless restart; render temp files share the target's filesystem, sync then atomic rename;
# leftover temp files are cleared next round.
#
# Rendering, validation and comparison finish in /tmp (RAM) first; unchanged content writes no flash at all
# (the list is about 650 KB; restarts/dnsfix must not wear the flash). Only real changes copy to a flash temp
# file, verify consistency, sync, rename. A failed copy keeps the old file.
#
# dnsfix does not take the start lock, so its render can run concurrently with start_service's, sharing both
# temp files; a truncated file could be copied away and renamed into place. Render/repair share one lock to
# serialise; with the lock held, render waits out its timeout and returns 1 touching nothing, while repair
# leaves temp files alone but still fixes a bad conf.

V=files/etc/init.d/freewrt-vpn

# Write a valid old gfwlist.conf (3 lines, trailing newline) to $1.
_old_conf() {
    printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53\n' > "$1"
}

# dnsmasq init stand-in: records every call, one line each, in $BATS_TEST_TMPDIR/dnsmasq-calls.
_dnsmasq_stub() {
    cat > "$BATS_TEST_TMPDIR/dnsmasq-stub" <<EOF
#!/bin/sh
echo "\$*" >> "$BATS_TEST_TMPDIR/dnsmasq-calls"
EOF
    chmod +x "$BATS_TEST_TMPDIR/dnsmasq-stub"
    rm -f "$BATS_TEST_TMPDIR/dnsmasq-calls"
}

# A background process holds the gfwlist lock (exec sleep holding fd 6; kill releases it); LOCK_PID is the holder.
_hold_lock() {
    rm -f "$BATS_TEST_TMPDIR/held"
    /bin/sh -c 'exec 6>"$1"; flock 6; echo held > "$2"; exec sleep 30' _ \
        "$BATS_TEST_TMPDIR/gfwlist.lock" "$BATS_TEST_TMPDIR/held" &
    LOCK_PID=$!
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        [ -f "$BATS_TEST_TMPDIR/held" ] && break
        sleep 0.1
    done
    [ -f "$BATS_TEST_TMPDIR/held" ]
}

_release_lock() {
    kill "$LOCK_PID" 2>/dev/null || true
    wait "$LOCK_PID" 2>/dev/null || true
}

@test "render_gfwlist: both awk branches check the exit code; validation precedes the mv" {
    fn=$(awk '/^_render_gfwlist_locked\(\)/{f=1} f{print} f&&/^}/{exit}' "$V")
    grep -q 'awk_rc' <<<"$fn"
    grep -q 'gfwlist_conf_valid' <<<"$fn"
    # Validation comes before the mv.
    v=$(grep -n 'gfwlist_conf_valid' <<<"$fn" | cut -d: -f1 | head -1)
    m=$(grep -n 'mv -f' <<<"$fn" | cut -d: -f1 | head -1)
    [ -n "$v" ] && [ -n "$m" ] && [ "$v" -lt "$m" ]
}

@test "render_gfwlist: awk failure (tunnel-DNS branch) leaves the old file untouched, deletes tmp, returns 1" {
    printf 'google.com\nyoutube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        awk() { printf 'server=/google.com/172.31.0.1#53\nserver=/zhuich'; return 1; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q 'awk' "$BATS_TEST_TMPDIR/log"
}

@test "render_gfwlist: awk failure (mesh landing-point branch) leaves the old file untouched, returns 1" {
    printf 'google.com\nyoutube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        awk() { printf 'server=/google.com/10.99.0.53#53\nserver=/zhuich'; return 1; }
        render_gfwlist ''; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q 'awk' "$BATS_TEST_TMPDIR/log"
}

@test "render_gfwlist: awk succeeds but output lacks a trailing newline -> old file untouched (validation backstop)" {
    printf 'google.com\nyoutube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        awk() { printf 'server=/google.com/172.31.0.1#53'; return 0; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q '校验失败' "$BATS_TEST_TMPDIR/log"
}

@test "render_gfwlist: awk succeeds but output has a bad line -> old file untouched" {
    printf 'google.com\nyoutube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        awk() { printf 'server=/google.com/172.31.0.1#53\ngarbage\n'; return 0; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q '校验失败' "$BATS_TEST_TMPDIR/log"
}

@test "gfwlist_conf_valid: empty file valid, valid file passes; no trailing newline / bad line / missing file fail" {
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        : > '$BATS_TEST_TMPDIR/empty'; gfwlist_conf_valid '$BATS_TEST_TMPDIR/empty'; echo \"empty=\$?\"
        printf 'server=/a.com/1.1.1.1#53\nnftset=/b.com/4#inet#fw4#freewrt_gfw\n' > '$BATS_TEST_TMPDIR/good'; gfwlist_conf_valid '$BATS_TEST_TMPDIR/good'; echo \"good=\$?\"
        printf 'server=/a.com/1.1.1.1#53' > '$BATS_TEST_TMPDIR/nonl'; gfwlist_conf_valid '$BATS_TEST_TMPDIR/nonl'; echo \"nonl=\$?\"
        printf 'server=/a.com/1.1.1.1#53\ngarbage\n' > '$BATS_TEST_TMPDIR/bad'; gfwlist_conf_valid '$BATS_TEST_TMPDIR/bad'; echo \"bad=\$?\"
        gfwlist_conf_valid '$BATS_TEST_TMPDIR/missing'; echo \"missing=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"empty=0"* ]]
    [[ "$output" == *"good=0"* ]]
    [[ "$output" == *"nonl=1"* ]]
    [[ "$output" == *"bad=1"* ]]
    [[ "$output" == *"missing=1"* ]]
}

@test "ensure_gfwlist_include: an already-truncated gfwlist.conf is emptied" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    printf 'server=/google.com/172.31.0.1#53\nserver=/zhuich' > "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    rm -f "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        uci() { case \"\$*\" in *get*confdir*) echo '/tmp/other.d';; *) return 0;; esac; }
        ensure_gfwlist_include; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [ ! -s "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    grep -q '清空' "$BATS_TEST_TMPDIR/log"
}

@test "render_gfwlist: normal rendering unaffected (regression)" {
    printf 'google.com\nyoutube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/out.conf"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/out.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        render_gfwlist '172.31.0.1#53'"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/out.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53\nserver=/youtube.com/172.31.0.1#53\nserver=/youtube.com/10.99.0.53#53\nserver=/youtube.com/10.99.0.1#53')" ]
    # After the rename, neither temp file remains.
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
}

# --- Early-start repair + atomic write ---

@test "repair_gfwlist_early: truncated file at start-up is emptied; dnsmasq restarted exactly once" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    printf 'server=/google.com/172.31.0.1#53\nserver=/zhuich' > "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    _dnsmasq_stub
    rm -f "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        repair_gfwlist_early; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    # The file still exists (it must always exist) but is empty.
    [ -f "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ ! -s "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    # dnsmasq restarted exactly once.
    [ "$(cat "$BATS_TEST_TMPDIR/dnsmasq-calls")" = "restart" ]
    grep -q '清空' "$BATS_TEST_TMPDIR/log"
}

@test "repair_gfwlist_early: valid file untouched; dnsmasq not restarted" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    _old_conf "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    _dnsmasq_stub
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        repair_gfwlist_early; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/dnsmasq-calls" ]
}

@test "repair_gfwlist_early: empty file is valid; dnsmasq not restarted" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    : > "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    _dnsmasq_stub
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        repair_gfwlist_early; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    [ -f "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ ! -s "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ ! -f "$BATS_TEST_TMPDIR/dnsmasq-calls" ]
}

@test "repair_gfwlist_early: missing file -> creates an empty file and restarts dnsmasq once (the file must always exist)" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    rm -f "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    _dnsmasq_stub
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        logger() { :; }
        repair_gfwlist_early; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    [ -f "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ ! -s "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ "$(cat "$BATS_TEST_TMPDIR/dnsmasq-calls")" = "restart" ]
}

@test "leftover temp files: repair_gfwlist_early and render_gfwlist both clear them next round" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    _old_conf "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    printf 'server=/half' > "$BATS_TEST_TMPDIR/.gfwlist.conf.new"
    printf 'server=/half' > "$BATS_TEST_TMPDIR/.gfwlist.conf.ram"
    _dnsmasq_stub
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        repair_gfwlist_early"
    [ "$status" -eq 0 ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    # Valid file + leftover tmp: clear the tmp, do not restart dnsmasq.
    [ ! -f "$BATS_TEST_TMPDIR/dnsmasq-calls" ]

    # Use domains differing from the current conf, so rendering really replaces the file (identical content returns 1).
    printf 'youtube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    printf 'server=/half' > "$BATS_TEST_TMPDIR/.gfwlist.conf.new"
    printf 'server=/half' > "$BATS_TEST_TMPDIR/.gfwlist.conf.ram"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q '^server=/youtube.com/172.31.0.1#53$' "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
}

@test "start_service: gfwlist validation precedes unbrick_dns and the DNS wait" {
    fn=$(awk '/^start_service\(\)/{f=1} f{print} f&&/^}/{exit}' "$V")
    r=$(grep -n '^    repair_gfwlist_early$' <<<"$fn" | cut -d: -f1 | head -1)
    u=$(grep -n '^    unbrick_dns$' <<<"$fn" | cut -d: -f1 | head -1)
    w=$(grep -n 'DNS not ready' <<<"$fn" | cut -d: -f1 | head -1)
    [ -n "$r" ] && [ -n "$u" ] && [ -n "$w" ]
    [ "$r" -lt "$u" ] && [ "$u" -lt "$w" ]
}

@test "render_gfwlist: renders and compares in RAM first; only real changes copy to flash, sync, then rename" {
    # The flash tmp sits in /etc/freewrt (same overlay as dnsmasq.d, atomic rename), not in the conf-dir
    # (a truncated tmp must never be read by dnsmasq); the render tmp sits in /tmp (RAM).
    grep -q '^GFWLIST_TMP=/etc/freewrt/\.gfwlist\.conf\.new$' "$V"
    grep -q '^GFWLIST_TMP_RAM=/tmp/\.gfwlist\.conf\.new$' "$V"
    fn=$(awk '/^_render_gfwlist_locked\(\)/{f=1} f{print} f&&/^}/{exit}' "$V")
    grep -q 'tmp="\$GFWLIST_TMP_RAM"' <<<"$fn"
    # Order: cmp comparison before the copy, copy before sync, sync before rename.
    c=$(grep -n 'cmp -s "\$tmp" "\$GFWLIST_CONF"' <<<"$fn" | cut -d: -f1 | head -1)
    p=$(grep -n 'cp "\$tmp" "\$GFWLIST_TMP"' <<<"$fn" | cut -d: -f1 | head -1)
    s=$(grep -n '^    sync$' <<<"$fn" | cut -d: -f1 | head -1)
    m=$(grep -n 'mv -f "\$GFWLIST_TMP" "\$GFWLIST_CONF"' <<<"$fn" | cut -d: -f1 | head -1)
    [ -n "$c" ] && [ -n "$p" ] && [ -n "$s" ] && [ -n "$m" ]
    [ "$c" -lt "$p" ] && [ "$p" -lt "$s" ] && [ "$s" -lt "$m" ]
}

@test "render_gfwlist: unchanged content writes no flash temp file and does not sync" {
    printf 'google.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" "$BATS_TEST_TMPDIR/sync-calls"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        sync() { echo sync >> '$BATS_TEST_TMPDIR/sync-calls'; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    [ ! -f "$BATS_TEST_TMPDIR/sync-calls" ]
}

@test "render_gfwlist: copy to flash fails -> old file untouched, returns 1" {
    printf 'youtube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        cp() { return 1; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q '拷贝' "$BATS_TEST_TMPDIR/log"
}

@test "render_gfwlist: copied content mismatches -> old file untouched, returns 1" {
    printf 'youtube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        cp() { printf 'server=/half\n' > \"\$2\"; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q '拷贝' "$BATS_TEST_TMPDIR/log"
}

# --- render/repair share one lock ---

@test "render_gfwlist: two renders at once, one awk dying mid-line -> final file valid and complete" {
    printf 'google.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    # A: awk writes half a line, sleeps 2 s (holding the lock), then fails.
    /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { :; }
        awk() { printf 'server=/zhuich'; sleep 2; return 1; }
        render_gfwlist '172.31.0.1#53'; echo \$? > '$BATS_TEST_TMPDIR/rc-a'" &
    pid_a=$!
    sleep 0.5
    # B: normal render, different target; must wait for A to release the lock before touching temp files
    # (if A has not taken the lock yet, B finishes first and A fails after — same final result).
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        render_gfwlist '172.31.9.1#53'; echo \"rc=\$?\""
    wait $pid_a
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/rc-a")" = "1" ]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.9.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
}

@test "render_gfwlist: lock held by someone else -> waits out the timeout, returns 1, file untouched" {
    printf 'youtube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" "$BATS_TEST_TMPDIR/log"
    _hold_lock
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'; GFWLIST_LOCK_WAIT=2
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    _release_lock
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q '锁超时' "$BATS_TEST_TMPDIR/log"
}

@test "repair_gfwlist_early: lock held -> temp files untouched, but the truncated file is still fixed and dnsmasq restarted once" {
    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    printf 'server=/google.com/172.31.0.1#53\nserver=/zhuich' > "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    printf 'server=/half' > "$BATS_TEST_TMPDIR/.gfwlist.conf.ram"
    _dnsmasq_stub
    rm -f "$BATS_TEST_TMPDIR/log"
    _hold_lock
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'; GFWLIST_LOCK_WAIT=2
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        repair_gfwlist_early; echo \"rc=\$?\""
    _release_lock
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    [ -f "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ ! -s "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf" ]
    [ "$(cat "$BATS_TEST_TMPDIR/dnsmasq-calls")" = "restart" ]
    # Temp files were not touched.
    [ "$(cat "$BATS_TEST_TMPDIR/.gfwlist.conf.ram")" = "server=/half" ]
}

@test "the lock is released after both render and repair (a background dnsmasq child does not hold it)" {
    printf 'youtube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        render_gfwlist '172.31.0.1#53'"
    [ "$status" -eq 0 ]
    run /bin/sh -c 'exec 6>"$1"; flock -n 6' _ "$BATS_TEST_TMPDIR/gfwlist.lock"
    [ "$status" -eq 0 ]

    mkdir -p "$BATS_TEST_TMPDIR/dnsmasq.d"
    printf 'server=/zhuich' > "$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf"
    cat > "$BATS_TEST_TMPDIR/dnsmasq-stub" <<EOF
#!/bin/sh
echo restart >> "$BATS_TEST_TMPDIR/dnsmasq-calls"
sleep 5 &
echo \$! > "$BATS_TEST_TMPDIR/child-pid"
EOF
    chmod +x "$BATS_TEST_TMPDIR/dnsmasq-stub"
    rm -f "$BATS_TEST_TMPDIR/dnsmasq-calls" "$BATS_TEST_TMPDIR/child-pid"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        FREEWRT_VPN_MOCK=0
        GFWLIST_DIR='$BATS_TEST_TMPDIR/dnsmasq.d'; GFWLIST_CONF='$BATS_TEST_TMPDIR/dnsmasq.d/gfwlist.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        FREEWRT_DNSMASQ_INIT='$BATS_TEST_TMPDIR/dnsmasq-stub'
        logger() { :; }
        repair_gfwlist_early"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/dnsmasq-calls")" = "restart" ]
    # While the background child still lives, the lock must already be free (fd 6 was not inherited).
    run /bin/sh -c 'exec 6>"$1"; flock -n 6' _ "$BATS_TEST_TMPDIR/gfwlist.lock"
    lock_status=$status
    kill "$(cat "$BATS_TEST_TMPDIR/child-pid")" 2>/dev/null || true
    [ "$lock_status" -eq 0 ]
}

@test "render_gfwlist: rename failure returns 1; old file untouched" {
    printf 'youtube.com\n' > "$BATS_TEST_TMPDIR/src.txt"
    _old_conf "$BATS_TEST_TMPDIR/old.conf"
    rm -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" "$BATS_TEST_TMPDIR/log"
    run /bin/sh -c ". files/etc/init.d/freewrt-vpn
        GFWLIST_SRC='$BATS_TEST_TMPDIR/src.txt'; GFWLIST_CONF='$BATS_TEST_TMPDIR/old.conf'; GFWLIST_TMP='$BATS_TEST_TMPDIR/.gfwlist.conf.new'; GFWLIST_TMP_RAM='$BATS_TEST_TMPDIR/.gfwlist.conf.ram'; GFWLIST_LOCK='$BATS_TEST_TMPDIR/gfwlist.lock'
        logger() { echo \"\$*\" >> '$BATS_TEST_TMPDIR/log'; }
        mv() { return 1; }
        render_gfwlist '172.31.0.1#53'; echo \"rc=\$?\""
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=1"* ]]
    [ "$(cat "$BATS_TEST_TMPDIR/old.conf")" = "$(printf 'server=/google.com/172.31.0.1#53\nserver=/google.com/10.99.0.53#53\nserver=/google.com/10.99.0.1#53')" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.new" ]
    [ ! -f "$BATS_TEST_TMPDIR/.gfwlist.conf.ram" ]
    grep -q 'rename' "$BATS_TEST_TMPDIR/log"
}
