#!/usr/bin/env bats
# freewrt-components: freshly flashed firmware whose built-in scripts match the release package's commit does not download again.
# Extracts install_scripts alone and runs it with fake fetch / log.

C=files/usr/sbin/freewrt-components

setup() {
    export DIR="$BATS_TEST_TMPDIR/components" TMP="$BATS_TEST_TMPDIR/tmp" BASE=http://example.invalid
    export FREEWRT_COMMIT_FILE="$BATS_TEST_TMPDIR/freewrt_commit" FREEWRT_BUILTIN_FILE="$BATS_TEST_TMPDIR/scripts.builtin" FETCH_LOG="$BATS_TEST_TMPDIR/fetch.log"
    mkdir -p "$DIR" "$TMP"; : > "$FETCH_LOG"
    {
        echo 'log() { echo "$*" >> "$TMP/log"; }'
        echo 'fetch() { echo "$1" >> "$FETCH_LOG"; return 1; }'
        awk '/^install_scripts\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$C"
    } > "$BATS_TEST_TMPDIR/fn.sh"
}
run_install() { sh -c '. "$1"; install_scripts "$2" "$3" "$4"' _ "$BATS_TEST_TMPDIR/fn.sh" "$@"; }

@test "no version record, firmware commit equals the release package: record the version, no download" {
    printf 'commit=fab90b4a0000\nshort=fab90b4a\n' > "$FREEWRT_COMMIT_FILE"
    run run_install 20261009-fab90b4a scripts/freewrt-20261009-fab90b4a.tar.gz abc
    [ "$status" -eq 0 ]
    [ "$(cat "$DIR/scripts.version")" = 20261009-fab90b4a ]
    [ ! -s "$FETCH_LOG" ]
}

@test "no version record, different commit: downloads as usual" {
    printf 'short=11112222\n' > "$FREEWRT_COMMIT_FILE"
    run run_install 20261009-fab90b4a scripts/x.tar.gz abc
    [ "$status" -ne 0 ]                       # the fake fetch fails
    grep -q 'scripts/x.tar.gz' "$FETCH_LOG"
    [ ! -e "$DIR/scripts.version" ]
}

@test "firmware has no commit file: downloads as usual" {
    run run_install 20261009-fab90b4a scripts/x.tar.gz abc
    grep -q 'scripts/x.tar.gz' "$FETCH_LOG"
}

@test "another version already recorded: even with equal commits, versions decide; downloads as usual" {
    printf 'short=fab90b4a\n' > "$FREEWRT_COMMIT_FILE"
    echo 20260930-aaaa1111 > "$DIR/scripts.version"
    run run_install 20261009-fab90b4a scripts/x.tar.gz abc
    grep -q 'scripts/x.tar.gz' "$FETCH_LOG"
    [ "$(cat "$DIR/scripts.version")" = 20260930-aaaa1111 ]
}

@test "no version record, different commit, but scripts.builtin names the same version: no download" {
    printf 'short=11112222\n' > "$FREEWRT_COMMIT_FILE"
    echo 20261009-fab90b4a > "$FREEWRT_BUILTIN_FILE"
    run run_install 20261009-fab90b4a scripts/x.tar.gz abc
    [ "$status" -eq 0 ]
    [ "$(cat "$DIR/scripts.version")" = 20261009-fab90b4a ]
    [ ! -s "$FETCH_LOG" ]
}

@test "scripts.builtin names an older version: downloads as usual" {
    echo 20260930-aaaa1111 > "$FREEWRT_BUILTIN_FILE"
    run run_install 20261009-fab90b4a scripts/x.tar.gz abc
    grep -q 'scripts/x.tar.gz' "$FETCH_LOG"
}

# ── Update channel opt-in: unconfigured means download nothing ──────

run_components() {
    b="$BATS_TEST_TMPDIR/bin"; mkdir -p "$b"
    cat > "$b/uci" <<'STUB'
#!/bin/sh
case "$*" in *freewrt.update.url*) [ -f "$T/update_url" ] && cat "$T/update_url" ;; esac
exit 0
STUB
    cat > "$b/uclient-fetch" <<'STUB'
#!/bin/sh
echo "$*" >> "$T/fetch.calls"
exit 1
STUB
    printf '#!/bin/sh\necho "$*" >> "$T/logger.log"\n' > "$b/logger"
    chmod +x "$b"/*
    run env PATH="$b:$PATH" T="$BATS_TEST_TMPDIR" FREEWRT_COMPONENTS_DIR="$BATS_TEST_TMPDIR/comp" \
        FREEWRT_COMPONENTS_TMP="$BATS_TEST_TMPDIR/ctmp" FREEWRT_UPDATE_PUB="$BATS_TEST_TMPDIR/update.pub" sh "$C"
}

@test "opt-in: freewrt.update.url unconfigured -> exits at once, downloads nothing" {
    run_components
    [ "$status" -eq 0 ]
    [ ! -f "$BATS_TEST_TMPDIR/fetch.calls" ]
    grep -q '更新通道未配置' "$BATS_TEST_TMPDIR/logger.log"
}

@test "opt-in: update URL set but public key missing -> exits at once, downloads nothing" {
    echo https://example.invalid/updates > "$BATS_TEST_TMPDIR/update_url"
    run_components
    [ "$status" -eq 0 ]
    [ ! -f "$BATS_TEST_TMPDIR/fetch.calls" ]
    grep -q '公钥' "$BATS_TEST_TMPDIR/logger.log"
}

@test "opt-in: URL and public key both configured -> only then fetches the manifest" {
    echo https://example.invalid/updates > "$BATS_TEST_TMPDIR/update_url"
    echo pub > "$BATS_TEST_TMPDIR/update.pub"
    run_components
    [ "$status" -eq 0 ]
    grep -q 'manifest.json' "$BATS_TEST_TMPDIR/fetch.calls"
}
