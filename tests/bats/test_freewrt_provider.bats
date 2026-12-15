#!/usr/bin/env bats
# freewrt-provider loader + manual provider (interface: docs/provider.md).

P=files/usr/sbin/freewrt-provider
M=files/usr/lib/freewrt/provider/manual.sh

setup() {
    export T="$BATS_TEST_TMPDIR"
    b="$T/bin"; mkdir -p "$b" "$T/providers" "$T/conf"
    cp "$M" "$T/providers/manual.sh"
    cat > "$b/uci" <<'STUB'
#!/bin/sh
case "$*" in
    *freewrt.main.provider*) cat "$T/provider_name" 2>/dev/null || echo manual ;;
    *freewrt.mesh.enabled*) echo "${MESH_ENABLED:-0}" ;;
    *freewrt.mesh.network_name*) echo "${MESH_NAME:-}" ;;
    *freewrt.mesh.secret*) printf '%s\n' "${MESH_SECRET:-}" ;;
    *freewrt.mesh.peers*) echo "${MESH_PEERS:-}" ;;
    *freewrt.mesh.ipv4*) echo "${MESH_IPV4:-}" ;;
    *freewrt.mesh.exit*) echo "${MESH_EXIT:-0}" ;;
esac
exit 0
STUB
    printf '#!/bin/sh\n:\n' > "$b/logger"
    chmod +x "$b"/*
    export PATH="$b:$PATH" FREEWRT_PROVIDER_DIR="$T/providers" \
        FREEWRT_MANUAL_OVPN="$T/conf/manual.ovpn" FREEWRT_MANUAL_AUTH="$T/conf/manual.auth"
}

loader() { run sh "$P" "$@"; }
manual() { run sh -c ". $M; $*"; }

@test "loader: unknown function name -> exit 2" {
    loader provider_nope
    [ "$status" -eq 2 ]
}

@test "loader: short names without the provider_ prefix work too (mesh = provider_mesh)" {
    echo manual > "$T/provider_name"
    loader ready; [ "$status" -eq 1 ]
    loader check; [ "$status" -eq 0 ]
    loader mesh; [ "$status" -eq 0 ]
    loader regions; [ "$status" -eq 0 ]; [ -z "$output" ]
    loader bogus; [ "$status" -eq 2 ]
}

@test "loader: missing provider file -> ready=1, check=2, ovpn=1 with OUT untouched, optional functions 0 with no output" {
    echo ghost > "$T/provider_name"
    loader provider_ready; [ "$status" -eq 1 ]
    loader provider_check; [ "$status" -eq 2 ]
    echo sentinel > "$T/out.ovpn"
    loader provider_ovpn "$T/out.ovpn"; [ "$status" -eq 1 ]
    [ "$(cat "$T/out.ovpn")" = sentinel ]
    loader provider_mesh; [ "$status" -eq 0 ]; [ -z "$output" ]
    loader provider_regions; [ "$status" -eq 0 ]; [ -z "$output" ]
    loader provider_logout; [ "$status" -eq 0 ]
}

@test "loader: provider name with path characters -> refused (never sources arbitrary files)" {
    echo '../manual' > "$T/provider_name"
    loader provider_ready
    [ "$status" -eq 1 ]
}

@test "loader: provider defines no optional functions -> default exit codes (check=2, ovpn=1, mesh=0 no output)" {
    printf 'provider_ready() { return 0; }\n' > "$T/providers/minimal.sh"
    echo minimal > "$T/provider_name"
    loader provider_ready; [ "$status" -eq 0 ]
    loader provider_check; [ "$status" -eq 2 ]
    loader provider_ovpn "$T/out.ovpn"; [ "$status" -eq 1 ]
    loader provider_mesh; [ "$status" -eq 0 ]; [ -z "$output" ]
    loader provider_status; [ "$status" -eq 0 ]; [ -z "$output" ]
}

@test "manual: no manual.ovpn -> not ready; present -> ready" {
    manual provider_ready; [ "$status" -eq 1 ]
    echo 'remote vpn1.example.com 1194 udp' > "$FREEWRT_MANUAL_OVPN"
    manual provider_ready; [ "$status" -eq 0 ]
}

@test "manual provider_ovpn: copies as-is; with manual.auth, replaces the built-in auth-user-pass" {
    cat > "$FREEWRT_MANUAL_OVPN" <<'EOF'
client
remote vpn1.example.com 1194 udp
auth-user-pass /somewhere/else.txt
<ca>
-----BEGIN CERTIFICATE-----
X
-----END CERTIFICATE-----
</ca>
EOF
    printf 'user1\npass1\n' > "$FREEWRT_MANUAL_AUTH"
    manual provider_ovpn "$T/out.ovpn"
    [ "$status" -eq 0 ]
    grep -qx 'remote vpn1.example.com 1194 udp' "$T/out.ovpn"
    [ "$(grep -c '^auth-user-pass ' "$T/out.ovpn")" -eq 1 ]
    grep -qx "auth-user-pass $FREEWRT_MANUAL_AUTH" "$T/out.ovpn"
    grep -q 'BEGIN CERTIFICATE' "$T/out.ovpn"
}

@test "manual provider_ovpn: without manual.auth adds no auth-user-pass; missing config leaves OUT untouched" {
    echo 'remote vpn1.example.com 1194 udp' > "$FREEWRT_MANUAL_OVPN"
    manual provider_ovpn "$T/out.ovpn"
    [ "$status" -eq 0 ]
    ! grep -q '^auth-user-pass' "$T/out.ovpn" || false
    rm "$FREEWRT_MANUAL_OVPN"
    echo sentinel > "$T/out.ovpn"
    manual provider_ovpn "$T/out.ovpn"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/out.ovpn")" = sentinel ]
}

@test "manual provider_check is always 0; provider_regions undefined" {
    manual provider_check; [ "$status" -eq 0 ]
    run sh -c ". $M; type provider_regions"
    [ "$status" -ne 0 ]
}

@test "manual provider_mesh: disabled -> no output; enabled -> valid JSON (secret quotes escaped, peers split into an array)" {
    manual provider_mesh
    [ "$status" -eq 0 ]; [ -z "$output" ]
    run env MESH_ENABLED=1 MESH_NAME=home MESH_SECRET='a"b' MESH_PEERS='p1.example.com, p2.example.com p3.example.com' \
        MESH_IPV4=10.99.1.5 MESH_EXIT=1 sh -c ". $M; provider_mesh"
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r .network_name)" = home ]
    [ "$(echo "$output" | jq -r .secret)" = 'a"b' ]
    [ "$(echo "$output" | jq -r '.peers | length')" = 3 ]
    [ "$(echo "$output" | jq -r .ipv4)" = 10.99.1.5 ]
    [ "$(echo "$output" | jq -r .exit)" = true ]
    # Missing ipv4 -> no output (mesh off).
    run env MESH_ENABLED=1 MESH_NAME=home MESH_SECRET=s sh -c ". $M; provider_mesh"
    [ -z "$output" ]
}

@test "manual provider_logout: deletes config and password; readiness turns false at once" {
    echo 'remote vpn1.example.com 1194 udp' > "$FREEWRT_MANUAL_OVPN"
    printf 'u\np\n' > "$FREEWRT_MANUAL_AUTH"
    manual provider_logout
    [ "$status" -eq 0 ]
    [ ! -e "$FREEWRT_MANUAL_OVPN" ] && [ ! -e "$FREEWRT_MANUAL_AUTH" ]
    manual provider_ready; [ "$status" -eq 1 ]
}

@test "default config: provider=manual, update channel off, mesh off" {
    grep -q "option provider 'manual'" files/etc/config/freewrt
    grep -q "option watchdog '1'" files/etc/config/freewrt
    grep -q "option url ''" files/etc/config/freewrt
    grep -q "option enabled '0'" files/etc/config/freewrt
}
