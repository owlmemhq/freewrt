#!/usr/bin/env bats
# There is no per-device .config: the device table (devices.tsv) plus one shared
# package list (packages/common.txt); device drivers come from the Image Builder
# profile. The support bar is "runs the full feature set" (OpenVPN + EasyTier
# mesh + mesh exit).
no() { ! "$@" || false; }   # a bare ! does not fail a bats test

rows() { grep -vE '^\s*#|^\s*$' devices.tsv; }

@test "devices.tsv: 618 profiles, 7 columns each, IDs unique and lowercase" {
    [ "$(rows | wc -l)" = 618 ]
    [ "$(rows | awk -F'\t' 'NF!=7' | wc -l)" = 0 ]
    [ "$(rows | cut -f1 | sort -u | wc -l)" = 618 ]
    [ "$(rows | cut -f1 | grep -c '[A-Z]')" = 0 ]
}

@test "devices.tsv: every device meets the bar (RAM >= 100 MB; flash >= 25 MB or eMMC/SD; software-router platforms exempt)" {
    # 16 MB flash devices are not supported; the bar is flash >= 25 MB.
    bad=$(rows | awk -F'\t' '$5+0 > 0 && ($5+0 < 100 || ($6 !~ /^(emmc|sd)$/ && $6+0 < 25)) { print $1 }')
    plat=$(rows | awk -F'\t' '$5+0 == 0 && $2 !~ /^(x86|armsr|loongarch64)\// { print $1 }')
    [ -z "$plat" ] || { echo "unknown specs but not a software-router platform: $plat"; return 1; }
    [ -z "$bad" ] || { echo "below the bar: $bad"; return 1; }
}

@test "devices.tsv: target looks like platform/subtarget; software-router IDs start with the platform name" {
    [ "$(rows | cut -f2 | grep -cE '^[a-z0-9]+/[a-z0-9_-]+$')" = 618 ]
    rows | awk -F'\t' '$3=="Software Router" { if ($1 !~ /^(x86|armsr|loongarch64)/) { print $1; exit 1 } }'
}

@test "packages/common.txt: mesh and tunnel packages are all present" {
    for p in openvpn-mbedtls kmod-tun nftables dnsmasq-full kmod-nft-socket ucode-mod-fs ucode-mod-uclient ucode-mod-uloop luci luci-compat lua-cjson zram-swap kmod-zram tcpdump-mini kmod-veth; do
        grep -qx "$p" packages/common.txt || { echo "missing $p"; return 1; }
    done
}

# The package manager must be in the firmware (tools get installed while
# diagnosing). It used to arrive only via the Image Builder default set; if
# that set changes it would silently vanish. Since 25.12 it is apk
# (apk-mbedtls) with luci-app-package-manager as the UI.
@test "packages/common.txt: explicitly carries the apk package manager and its UI" {
    grep -qx 'apk-mbedtls' packages/common.txt
    grep -qx 'luci-app-package-manager' packages/common.txt
    ! grep -qx 'luci-app-opkg' packages/common.txt || false
}

@test "packages/full-extra.txt: full tier carries strace and diffutils" {
    grep -qx 'strace' packages/full-extra.txt
    grep -qx 'diffutils' packages/full-extra.txt
}

@test "packages/common.txt: no sing-box or hysteria packages" {
    no grep -qiE 'sing-box|hysteria|hev-socks5' packages/common.txt
}

@test "build.yml: resolves devices from devices.tsv and packages from packages/common.txt; no configs/" {
    step=$(awk '/name: Resolve Device/{f=1} f{print} f && /name: Install Dependencies/{exit}' .github/workflows/build.yml)
    grep -q 'devices.tsv' <<<"$step"
    no grep -q 'legacy-aliases.tsv' .github/workflows/build.yml
    grep -q 'packages/common.txt' <<<"$step"
    no grep -q 'CONFIG_PACKAGE_' .github/workflows/build.yml
    [ ! -d configs ]
}

@test "build.yml: EasyTier always baked in, arch derived from the Image Builder ARCH_PACKAGES" {
    step=$(awk '/name: Bake in EasyTier/{f=1} f{print} f && /name: Add Language Packages/{exit}' .github/workflows/build.yml)
    grep -q 'CONFIG_TARGET_ARCH_PACKAGES' <<<"$step"
    grep -q 'ET_ARCH=mips' <<<"$step"
    grep -q 'ET_ARCH=aarch64' <<<"$step"
    grep -q 'echo capable > "$F/etc/freewrt_class"' <<<"$step"
    no grep -q 'not capable class' <<<"$step"
}

@test "build.yml: easytier-cli only in the full tier; scripts must check it is executable before using it" {
    step=$(awk '/name: Bake in EasyTier/{f=1} f{print} f && /name: Add Language Packages/{exit}' .github/workflows/build.yml)
    # The line installing cli must be guarded by the full-tier check, never unconditional
    grep -q 'if \[ "${SIZE_TIER:-small}" = full \]; then' <<<"$step"
    cli_line=$(grep -n 'install -Dm755 .*easytier-cli' <<<"$step" | cut -d: -f1)
    cond_line=$(grep -n 'if \[ "${SIZE_TIER:-small}" = full \]; then' <<<"$step" | cut -d: -f1)
    [ -n "$cli_line" ] && [ "$cond_line" -lt "$cli_line" ]
    grep -q 'easytier-core' <<<"$step"
    # Scripts may use easytier-cli but must never assume it exists (the small
    # tier does not bake it in). Every reference point has to check it is
    # executable first; without that check, small-tier routers error on
    # every heartbeat.
    for f in $(grep -rl 'easytier-cli' files/usr/sbin files/etc/init.d 2>/dev/null); do
        body=$(sed 's/#.*//' "$f")
        grep -q 'easytier-cli' <<<"$body" || continue        # comment-only mention, skip
        grep -q '\[ -x "\$cli" \] || return' <<<"$body"
    done
}

@test "build.yml: an image exceeding the firmware partition fails the build (Image Builder only warns)" {
    step=$(awk '/name: Build Firmware/{f=1} f{print} f && /name: Collect Artifacts/{exit}' .github/workflows/build.yml)
    grep -q "grep -q 'is too big' build.log" <<<"$step"
    grep -q 'exit 1' <<<"$step"
}

# ── Size tiers: small = the minimal image; full = diagnostic tools preinstalled ──
tier_packages() {  # $1=small|full -> print that tier's final package list (same logic as build.yml, verbatim)
    SIZE_TIER="$1" sh -c '
        PACKAGES=$(grep -vE "^\s*#|^\s*$" packages/common.txt | tr "\n" " ")
        TIER="${SIZE_TIER:-small}"; [ "$TIER" = full ] || TIER=small
        if [ "$TIER" = full ]; then
            EXTRA=$(grep -vE "^\s*#|^\s*$" packages/full-extra.txt | tr "\n" " ")
            for p in $EXTRA; do
                case "$p" in -*) PACKAGES=$(printf " %s " "$PACKAGES" | sed "s/ ${p#-} / /g") ;; esac
            done
            PACKAGES="$PACKAGES $(printf "%s\n" $EXTRA | grep -v "^-" | tr "\n" " ")"
        fi
        printf "%s\n" $PACKAGES
    '
}

@test "tiers: small is exactly the minimal list (nothing from full-extra)" {
    out=$(tier_packages small)
    grep -qx 'tcpdump-mini' <<<"$out"
    for p in tcpdump ss coreutils-timeout openssh-client curl ip-full; do
        no grep -qx "$p" <<<"$out"
    done
}

@test "tiers: full adds the tools and removes conflicting tcpdump-mini by name (both own /usr/sbin/tcpdump)" {
    out=$(tier_packages full)
    for p in tcpdump ss coreutils-timeout openssh-client curl ip-full; do
        grep -qx "$p" <<<"$out" || { echo "full tier missing $p"; return 1; }
    done
    no grep -qx 'tcpdump-mini' <<<"$out"
    # full-extra removals are deleted by name, not left as -tcpdump-mini for
    # the Image Builder to interpret; common.txt's own -odhcpd-ipv6only is a
    # different matter and is passed through as before
    no grep -qx -- '-tcpdump-mini' <<<"$out"
    grep -qx -- '-odhcpd-ipv6only' <<<"$out"
}

@test "tiers: tier is chosen by flash size automatically (only 16 MB is small); size can still force it" {
    W=.github/workflows/build.yml
    # Devices that fit the full set must not be labelled small; only 16 MB
    # flash is small. The tier used to default to small and depend on the
    # caller passing size, which callers did not do.
    grep -q "default: 'auto'" "$W"
    grep -q '\[ "\$FLASH" = 16 \] && AUTO_TIER=small || AUTO_TIER=full' "$W"
    grep -q 'FLASH=$(echo "$ROW" | cut -f6)' "$W"        # flash size is devices.tsv column 6
    # auto/empty/unrecognised values fall through to the automatic tier;
    # only small/full force it
    body=$(awk '/SIZE_INPUT:-auto}" in/,/esac/' "$W")
    grep -q 'full) TIER=full' <<<"$body"
    grep -q 'small) TIER=small' <<<"$body"
    grep -q '\*) TIER="\$AUTO_TIER"' <<<"$body"
    # A full image that does not fit the partition retries once as small
    # instead of failing the build outright
    fw=$(awk '/name: Build Firmware/,/name: Collect Artifacts/' "$W")
    grep -q 'is too big. build.log && \[ "${SIZE_TIER}" = full \]' <<<"$fw"
    grep -q 'IB_PACKAGES_SMALL' <<<"$fw"
    grep -q 'SIZE_TIER_DOWNGRADED=1' <<<"$fw"
    body=$(awk '/Bake in EasyTier/,/Add Language Packages/' "$W")
    grep -q 'if \[ "${SIZE_TIER:-small}" = full \]; then' <<<"$body"
    grep -q 'easytier-cli" "\$F/usr/bin/easytier-cli"' <<<"$body"
    grep -q 'ET_CLI_SHA' <<<"$body"                      # cli is SHA-256 verified too
}
