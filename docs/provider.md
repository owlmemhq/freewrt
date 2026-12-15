# Provider interface

freewrt's core does not know who runs the VPN servers. Everything that depends on a
particular service (accounts, server lists, mesh credentials, updates) sits behind a
*provider*. The core ships one provider, `manual`. A service operator can add its own
provider as an extra package or as files baked into its own build.

## Choosing a provider

```
uci get freewrt.main.provider      # default: manual
```

The core loads `/usr/lib/freewrt/provider/<name>.sh` with `.` (POSIX sh, busybox ash).
If the file is missing, the core logs an error and treats the provider as not ready.
Use `freewrt-provider <function> [args]` from scripts and LuCI. It loads the
configured provider and calls the function.

## Functions

Every provider must define the first three functions. The others are optional. A missing
optional function means "not supported".

| Function | Returns | Meaning |
|---|---|---|
| `provider_ready` | exit 0 / 1 | 0 when there is enough configuration to try connecting (credentials or config file present). Does no network I/O. |
| `provider_ovpn OUT` | exit 0 / non-zero | Writes a complete OpenVPN client config to file `OUT`, including `remote` lines, CA, keys and any `auth-user-pass FILE`. On failure, leaves `OUT` untouched. May use the network. |
| `provider_check` | exit 0 / 1 / 2 | Periodic check, at most every 300 s. 0 = fine; 1 = credentials rejected, so stop the tunnel and do not retry until the configuration changes; 2 = temporary failure, so keep running. |
| `provider_mesh` | JSON on stdout or nothing | EasyTier settings: `{"network_name":"…","secret":"…","peers":["tcp://…"],"ipv4":"10.x.y.z/16","exit":false}`. No output means mesh is off. |
| `provider_regions` | JSON on stdout | Optional region list for the exit selector: `[{"id":"jp","name":"Japan","remotes":["host:port",…]}]`. |
| `provider_status` | JSON on stdout | Optional account or plan details for LuCI, e.g. `{"user":"…","expires":"2027-01-01"}`. The core shows only the keys it knows. |
| `provider_logout` | exit 0 | Optional. Forgets the stored credentials. |

Rules:

- **The core owns the tunnel.** After `provider_ovpn` writes `OUT`, the core strips any
  `dev`, `route-noexec`, `route-up`, `script-security`, `up`, `down` and `redirect-gateway`
  directives from it. It then appends its own (`dev tun0`, `route-noexec`,
  `script-security 2`, `route-up /usr/sbin/freewrt-ovpn-route-up`). Providers must not
  manage routes.
- **WAN routes for the servers come from the config.** The core reads the `remote` lines in
  `OUT` and pins each server address to the WAN, so the tunnel cannot swallow its own
  packets. Providers do not print server IPs separately.
- **No telemetry in the core.** The core sends nothing to anyone except the VPN servers
  and the list sources the user has configured (see `freewrt.lists.*`). A provider that
  reports anything must say what it reports in its own documentation.
- **Hooks.** The daemon runs every executable in `/usr/lib/freewrt/tick.d/` once per tick
  (10 s), with a 20 s timeout and no arguments. Providers put periodic extras there, such
  as rate limits or plan checks. The core ships this directory empty.
- Secrets live under `/etc/freewrt/` with mode 600. They are never logged.

## The `manual` provider

For people who run their own server or have an `.ovpn` file from any VPN service:

| UCI / file | Meaning |
|---|---|
| `/etc/freewrt/manual.ovpn` | The user's OpenVPN config, uploaded in LuCI |
| `/etc/freewrt/manual.auth` | Optional username and password, two lines, mode 600 |
| `freewrt.mesh.enabled`, `network_name`, `secret`, `peers`, `ipv4`, `exit` | Optional EasyTier mesh |

`provider_check` always returns 0. `provider_regions` is not defined.

## Updates

The signed component channel is off by default. To turn it on, set
`freewrt.update.url` and put a usign public key in `/etc/freewrt/update.pub`. The core
never contacts an update server that the user or the build has not configured.
