#!/bin/sh
# The manual provider: the user's own OpenVPN server, or an .ovpn file from any VPN service.
# Interface: docs/provider.md. This is the one provider the core ships.
#
#   /etc/freewrt/manual.ovpn   user-uploaded OpenVPN config (uploaded via LuCI)
#   /etc/freewrt/manual.auth   optional username/password, two lines, mode 600
#   freewrt.mesh.*             optional EasyTier mesh (enabled/network_name/secret/peers/ipv4/exit)
#
# provider_regions is intentionally undefined: manual has no region list, so the exit selector does nothing.

MANUAL_OVPN="${FREEWRT_MANUAL_OVPN:-/etc/freewrt/manual.ovpn}"
MANUAL_AUTH="${FREEWRT_MANUAL_AUTH:-/etc/freewrt/manual.auth}"

provider_ready() {
    [ -s "$MANUAL_OVPN" ]
}

# Hand the user's .ovpn to the core as-is; when manual.auth exists, replace any auth-user-pass in the
# config with one pointing at manual.auth — the password lives in exactly one place.
# Write to a temp file, then mv: on failure OUT stays untouched (interface contract).
provider_ovpn() {
    local out="$1" tmp
    [ -n "$out" ] || return 1
    [ -s "$MANUAL_OVPN" ] || return 1
    tmp="$out.tmp.$$"
    cp "$MANUAL_OVPN" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
    if [ -s "$MANUAL_AUTH" ]; then
        if awk '$1 == "auth-user-pass" { next } { print }' "$tmp" > "$tmp.2"; then
            mv -f "$tmp.2" "$tmp"
        else
            rm -f "$tmp" "$tmp.2"
            return 1
        fi
        printf 'auth-user-pass %s\n' "$MANUAL_AUTH" >> "$tmp"
    fi
    chmod 600 "$tmp" 2>/dev/null
    mv -f "$tmp" "$out"
}

provider_check() {
    return 0
}

# EasyTier mesh settings as JSON. Disabled, or missing network_name/secret/ipv4: no output (= mesh off).
# peers is a space- or comma-separated UCI string; split it into an array here.
# Build the JSON with ucode: the secret may contain quotes, and hand-built JSON would break.
provider_mesh() {
    [ "$(uci -q get freewrt.mesh.enabled 2>/dev/null)" = 1 ] || return 0
    local name secret peers ipv4 exit_flag
    name=$(uci -q get freewrt.mesh.network_name 2>/dev/null)
    secret=$(uci -q get freewrt.mesh.secret 2>/dev/null)
    peers=$(uci -q get freewrt.mesh.peers 2>/dev/null)
    ipv4=$(uci -q get freewrt.mesh.ipv4 2>/dev/null)
    exit_flag=$(uci -q get freewrt.mesh.exit 2>/dev/null)
    [ -n "$name" ] && [ -n "$secret" ] && [ -n "$ipv4" ] || return 0
    ucode -e '
        let peers = [];
        for (let p in split(ARGV[2], /[ ,]+/)) if (p != "") push(peers, p);
        print(sprintf("%J", {
            network_name: ARGV[0], secret: ARGV[1], peers: peers,
            ipv4: ARGV[3], exit: ARGV[4] == "1"
        }));
    ' "$name" "$secret" "$peers" "$ipv4" "$exit_flag" 2>/dev/null
    return 0
}

# Forget credentials: delete the password file and the config together, so provider_ready turns false and the tunnel is not started again.
provider_logout() {
    rm -f "$MANUAL_AUTH" "$MANUAL_OVPN"
    return 0
}
