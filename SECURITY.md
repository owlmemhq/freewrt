# Security policy

## What the firmware sends, and to whom

freewrt's core contains no telemetry, analytics or phone-home of any kind.
Outbound connections from the core go only to:

- **Your VPN server** — the `remote` hosts in the OpenVPN configuration your
  provider supplies, plus the EasyTier peers if you enable the mesh.
- **List sources you configure** — the domain/IP list URLs under
  `freewrt.lists.*`, fetched to refresh the split-routing lists. Point them
  wherever you like, or turn refreshing off and use the lists baked into the
  image.
- **A country-lookup service** — split routing needs to know which country
  the router is in. The default lookup is `http://ip-api.com`, which is
  **plaintext HTTP**: the request reveals the router's public IP address to
  that third-party service (and to anyone on the path). The service is
  configurable, with fallbacks; if that disclosure bothers you, point it at
  a service you trust or use local GeoIP data instead.
- **Public-IP lookup services** — `freewrt-detect` also queries public-IP
  echo services to learn the router's WAN address. The defaults are
  `api.ipify.org`, `icanhazip.com` and `checkip.amazonaws.com`; each query
  necessarily reveals the router's public IP address to that service. The
  list is configurable via `freewrt.lists.detect_ip_urls`.
- **An update server only if you configure one** — the signed component
  channel is off by default. It activates only when `freewrt.update.url` is
  set and a usign public key is present at `/etc/freewrt/update.pub`, and it
  verifies signatures before applying anything.

A provider may contact its own service (for accounts, server lists or plan
checks). That is the provider's documented behaviour, not the core's: a
provider that reports anything must say what it reports in its own
documentation. The built-in `manual` provider contacts nobody — it only reads
the `.ovpn` file and credentials you put on the router.

Secrets (OpenVPN credentials, mesh secret, provider tokens) live under
`/etc/freewrt/` with mode 600 and are never logged.

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub's private
vulnerability reporting on this repository (**Security → Report a
vulnerability**), rather than opening a public issue. Include the affected
version or commit, the device model, and steps to reproduce if you have them.

We will acknowledge the report, work on a fix, and credit you in the release
notes unless you prefer otherwise.
