#!/usr/bin/env bats
# freewrt-gfwlist-refresh: sources from UCI freewrt.lists.gfwlist_url,
# default the public gfwlist/gfwlist upstream; tried in order, failure
# or implausible content keeps the existing list.

S=files/usr/sbin/freewrt-gfwlist-refresh

setup() {
    B="$BATS_TEST_TMPDIR/bin"; mkdir -p "$B"
    export WGET_LOG="$BATS_TEST_TMPDIR/wget.log" PAYLOADS="$BATS_TEST_TMPDIR/payloads"; mkdir -p "$PAYLOADS"; : > "$WGET_LOG"
    # Fake wget: payload file named by URL host; missing means failure
    cat > "$B/wget" <<'SH'
#!/usr/bin/env sh
while [ $# -gt 0 ]; do case "$1" in -O) out=$2; shift 2 ;; -q|--timeout=*) shift ;; *) url=$1; shift ;; esac; done
echo "$url" >> "$WGET_LOG"
host=$(echo "$url" | sed 's|https\?://||; s|[/:].*||')
[ -f "$PAYLOADS/$host" ] || exit 1
cp "$PAYLOADS/$host" "$out"
SH
    printf '#!/usr/bin/env sh\nexit 0\n' > "$B/logger"
    printf '#!/usr/bin/env sh\nexit 1\n' > "$B/uci"
    chmod +x "$B"/*
    export PATH="$B:$PATH"
    export FREEWRT_GFWLIST_TMP="$BATS_TEST_TMPDIR/new" FREEWRT_GFWLIST_DST="$BATS_TEST_TMPDIR/gfwlist.txt"
    export FREEWRT_GFWLIST_URLS="https://mirror.test/gfwlist.txt https://github.test/gfwlist.txt"
}
big() { seq 1 1200 | sed 's/.*/site&.example.com/'; echo "$1"; }

@test "first source has a good list: use it, never ask the second" {
    big from-mirror.net > "$PAYLOADS/mirror.test"; big from-github.net > "$PAYLOADS/github.test"
    run sh "$S"
    grep -q from-mirror.net "$FREEWRT_GFWLIST_DST"
    [ "$(wc -l < "$WGET_LOG")" -eq 1 ]
}

@test "first source unreachable: fall back to the second" {
    big from-github.net > "$PAYLOADS/github.test"
    run sh "$S"
    grep -q from-github.net "$FREEWRT_GFWLIST_DST"
    [ "$(wc -l < "$WGET_LOG")" -eq 2 ]
}

@test "first source gives a truncated list: reject it, fall back" {
    printf 'a.com\nb.com\n' > "$PAYLOADS/mirror.test"; big from-github.net > "$PAYLOADS/github.test"
    run sh "$S"
    grep -q from-github.net "$FREEWRT_GFWLIST_DST"
}

@test "both sources fail: keep existing list, return failure" {
    echo keep.me > "$FREEWRT_GFWLIST_DST"
    run sh "$S"
    [ "$status" -ne 0 ]
    [ "$(cat "$FREEWRT_GFWLIST_DST")" = keep.me ]
}

@test "upstream AutoProxy base64 rules: extract domains only, drop @@ and regex" {
    { echo '[AutoProxy 0.2.9]'; echo '! comment'; echo '||blocked.example.com';
      echo '|http://plain.example.net/path'; echo '.dot.example.org';
      echo '@@||allowed.example.com'; echo '/^https?:\/\/regex\.example\.com/';
      seq 1 1200 | sed 's/.*/||site&.example.com/'
    } | base64 > "$PAYLOADS/mirror.test"
    run sh "$S"
    [ "$status" -eq 0 ]
    grep -qx 'blocked.example.com' "$FREEWRT_GFWLIST_DST"
    grep -qx 'plain.example.net' "$FREEWRT_GFWLIST_DST"
    grep -qx 'dot.example.org' "$FREEWRT_GFWLIST_DST"
    ! grep -q 'allowed.example.com' "$FREEWRT_GFWLIST_DST"
    ! grep -q 'regex' "$FREEWRT_GFWLIST_DST"
}

@test "default source is public gfwlist/gfwlist, UCI can override" {
    grep -q 'raw.githubusercontent.com/gfwlist/gfwlist/master/gfwlist.txt' "$S"
    grep -q 'freewrt.lists.gfwlist_url' "$S"
}
