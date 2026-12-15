# freewrt

freewrt is router firmware based on [OpenWrt](https://openwrt.org/) 25.12.5
that turns a supported router into a split-routing VPN gateway:

- **OpenVPN main tunnel** — one tunnel to your VPN server, kept up by a
  watchdog, with server addresses pinned to the WAN so the tunnel can never
  swallow its own packets.
- **Split routing** (nftables) — decide per destination what goes through the
  tunnel and what goes direct, using domain and IP lists (for example a
  gfwlist-style domain list, or the inverse for reaching home from abroad).
- **EasyTier mesh** — routers and servers join one mesh network; capable
  devices can act as exits for the others.
- **LuCI web UI** in 17 languages for setup and status.

freewrt's core does not know who runs your VPN servers. Everything that
depends on a particular service — accounts, server lists, mesh credentials,
updates — sits behind a *provider*. The core ships one provider, `manual`,
for people who run their own server or have an `.ovpn` file from any VPN
service. Service operators can add their own provider without forking the
core; see [docs/provider.md](docs/provider.md).

The core contains no telemetry: it talks only to your VPN server and to the
list sources you configure. See [SECURITY.md](SECURITY.md).

中文说明见 [README.zh-CN.md](README.zh-CN.md)。

## Supported devices

See [devices.tsv](devices.tsv) — 618 device profiles. A device is listed
only if it can run the full feature set (OpenVPN tunnel, EasyTier mesh, and
acting as a mesh exit): at least 100 MB RAM and 25 MB flash (eMMC/SD counts
as passing). Software-router platforms (x86, armsr, LoongArch64) are listed
by platform at the end of the file.

## Building

Images are built with the OpenWrt Image Builder (`make image`), not by
compiling from source. The package list shared by every device is
[packages/common.txt](packages/common.txt); device drivers come from the
Image Builder profile. EasyTier 2.6.4 is baked into every image.

### With GitHub Actions

Run the **Build OpenWrt Firmware** workflow (`workflow_dispatch`) and give it
a device profile ID from `devices.tsv`:

```bash
gh workflow run build.yml -f target=glinet_gl-mt3000
```

Inputs:

| Input | Meaning |
|---|---|
| `target` | Device profile ID from `devices.tsv` (required, default `x86_64`) |
| `version` | Version string baked into the image (default: build date) |
| `language` | LuCI language, e.g. `en`, `zh_Hans`, `zh_Hant` (default `en`) |
| `size` | `auto` (by flash size), `small` (minimal) or `full` (extra diagnostic tools) |
| `release` | Also attach the firmware to a draft GitHub Release |

The firmware files are attached to the workflow run as artefacts (and to the
draft release when `release` is set).

### Locally

Download the Image Builder for your device's target/subtarget from
[downloads.openwrt.org](https://downloads.openwrt.org/releases/25.12.5/targets/),
copy this repository's `files/` into it as the `FILES` overlay, bake in
EasyTier for the device architecture, then run `make image` with the profile
and the packages from `packages/common.txt`. The workflow file
[.github/workflows/build.yml](.github/workflows/build.yml) is the reference
for the exact steps.

## Flashing

Use the `*-sysupgrade.bin` image to upgrade a device already running
OpenWrt, and the `*-factory.bin` / `*-factory.img` image for a first install
from stock firmware (which one applies depends on the device — check the
OpenWrt device page for yours).

Via LuCI: **System → Backup / Flash Firmware**, choose the image, flash, and
wait 3–5 minutes.

Via SSH:

```bash
scp openwrt-*-sysupgrade.bin root@192.168.11.1:/tmp/
ssh root@192.168.11.1 'sysupgrade -v /tmp/openwrt-*-sysupgrade.bin'
```

After flashing, open the LuCI web interface on the router's LAN address
(`192.168.11.1` in current images) and set a root password straight away.

## The manual provider

With the built-in `manual` provider you bring your own OpenVPN
configuration:

1. In LuCI, open the VPN provider page and upload your `.ovpn` file.
2. If your server needs a username and password, enter them there too
   (stored in `/etc/freewrt/manual.auth`, mode 600).
3. Optionally enable the EasyTier mesh and fill in the network name, secret,
   peers and this router's mesh address.

That is all the core needs: `provider_ovpn` hands it the config, and the
core owns routing from there. The full interface, including the UCI options
the manual provider reads, is in [docs/provider.md](docs/provider.md).

## Writing your own provider

A provider is a POSIX shell file at `/usr/lib/freewrt/provider/<name>.sh`
defining at least `provider_ready`, `provider_ovpn` and `provider_check`.
Optional functions add mesh settings, an exit-region list, account status
for LuCI, and logout. Providers never manage routes — the core strips
routing directives from the config a provider returns and appends its own.

Select a provider with `uci set freewrt.main.provider=<name>`. The contract,
including the rules on telemetry and secrets, is specified in
[docs/provider.md](docs/provider.md).

## Repository layout

| Path | Contents |
|---|---|
| `devices.tsv` | Supported device profiles |
| `packages/` | Shared package list (`common.txt`) and full-tier extras (`full-extra.txt`) |
| `files/` | Scripts, configuration and LuCI pages baked into the image |
| `tests/bats/` | Shell script tests |
| `.github/workflows/` | `build.yml` (firmware build), `test.yml` (tests) |
| `docs/` | Provider interface and design notes |

## Licence

freewrt is licensed under the GNU General Public License, version 2 — see
[LICENSE](LICENSE). OpenWrt and EasyTier components remain under their own
licences.
