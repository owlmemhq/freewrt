#!/bin/sh
# One-shot (idempotent): slim the package list in every configs/*.config.
#
# Background: after the firmware moved off OpenConnect, a set of packages
# that existed only for it was never cleaned up. Every package below was
# checked against the runtime files and has zero references.
#
# Two kinds of change:
#
# 1) Drop unused packages (about 1.07 MB at mipsel_24kc sizes)
#      libxml2              389.4 KB   OpenConnect XML config parsing
#      openssl-util         321.6 KB   CLI tool, never called by any script
#      p11-kit              192.1 KB   PKCS#11 smart cards, OpenConnect cert auth
#      libp11                52.2 KB   same
#      odhcpd                59.3 KB   installed, then explicitly disabled at first boot
#      (openssh-sftp-server is no longer dropped: scp needs it for remote
#       maintenance; build.yml adds it uniformly instead)
#      resolveip              2.2 KB
#
# 2) openssl -> mbedtls (saves 1.41 MB)
#      libopenssl 1706.8 KB -> libmbedtls 298.3 KB
#      libustream-openssl -> libustream-mbedtls (same size, but stops
#      dragging openssl in)
#      libopenssl-conf dropped too (openssl-only configuration)
#
#    Why this is safe: the tunnel binaries are statically compiled and carry
#    their own TLS stack; the tun-to-socks helper never touches TLS; every
#    config's wpad is the wpad-basic-mbedtls variant. System TLS only serves
#    wget HTTPS API calls, for which mbedtls is enough — and it is OpenWrt's
#    default choice anyway.
#
#    ca-bundle must stay: HTTPS calls need it to verify certificate chains.
#
# dnsmasq-full is untouched: nftset= is a full-only feature and the
# video-direct routing depends on it.

set -eu
cd "$(dirname "$0")/../configs"

DROP="libxml2 openssl-util p11-kit libp11 resolveip odhcpd libopenssl-conf"

changed=0
for f in *.config; do
    before=$(md5sum "$f" | cut -d' ' -f1)

    for pkg in $DROP; do
        # Match the whole line exactly, so exclusion entries such as
        # CONFIG_PACKAGE_-pkg=y are not caught by mistake
        sed -i "/^CONFIG_PACKAGE_${pkg}=y\$/d" "$f"
    done

    sed -i "s/^CONFIG_PACKAGE_libopenssl=y\$/CONFIG_PACKAGE_libmbedtls=y/" "$f"
    sed -i "s/^CONFIG_PACKAGE_libustream-openssl=y\$/CONFIG_PACKAGE_libustream-mbedtls=y/" "$f"

    # odhcpd-ipv6only comes from the target's DEFAULT_PACKAGES, so deleting
    # the line above is not enough; it must be explicitly excluded to stay
    # out of the firmware. IPv6 is managed by freewrt itself, so no
    # DHCPv6/RA service is needed.
    grep -q "^CONFIG_PACKAGE_-odhcpd-ipv6only=y\$" "$f" || \
        echo "CONFIG_PACKAGE_-odhcpd-ipv6only=y" >> "$f"

    after=$(md5sum "$f" | cut -d' ' -f1)
    [ "$before" != "$after" ] && changed=$((changed + 1))
done

echo "Patched $changed / $(ls *.config | wc -l) configs"
