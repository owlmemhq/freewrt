# freewrt

freewrt 是基于 [OpenWrt](https://openwrt.org/) 25.12.5 的路由器固件，把受支持的
路由器变成一台分流 VPN 网关：

- **OpenVPN 主隧道**：一条到你的 VPN 服务器的隧道，看门狗保活；服务器地址固定走
  WAN，隧道不会把自己的包吞掉。
- **智能分流**（nftables）：按域名和 IP 名单决定哪些流量走隧道、哪些直连（例如
  gfwlist 式域名名单，或反过来——在海外时让国内网站走隧道回家）。
- **EasyTier 组网**：路由器与服务器组一张网，够格的机型可以当其它设备的出口。
- **LuCI 管理界面**：17 种语言，负责设置与状态显示。

freewrt 的核心不知道你的 VPN 服务器是谁在运营。凡是与具体服务有关的东西——账号、
服务器名单、组网凭据、更新——都在一个 *provider*（服务提供方）后面。核心自带一个
provider，叫 `manual`，给自己有服务器、或手里有任意 VPN 服务商 `.ovpn` 文件的人用。
服务运营方可以加自己的 provider，不必 fork 核心；见 [docs/provider.md](docs/provider.md)。

核心没有任何遥测：它只和你的 VPN 服务器、以及你自己配置的名单来源通信。见
[SECURITY.md](SECURITY.md)。

English version: [README.md](README.md).

## 支持的机型

见 [devices.tsv](devices.tsv)，共 618 款。入选标准是能跑完全版（OpenVPN 隧道 +
EasyTier 组网 + 当组网出口）：内存 ≥100 MB、闪存 ≥25 MB（eMMC/SD 直接算达标）。
软路由平台（x86、armsr、LoongArch64）在文件末尾按平台列出。

## 构建固件

镜像用 OpenWrt Image Builder（`make image`）构建，不编译源码。全机型统一的包清单
在 [packages/common.txt](packages/common.txt)；机型驱动由 Image Builder 的 profile
自动带上。EasyTier 2.6.4 打进每个镜像。

### 用 GitHub Actions

手动运行 **Build OpenWrt Firmware** 工作流（`workflow_dispatch`），传入
`devices.tsv` 里的机型 ID：

```bash
gh workflow run build.yml -f target=glinet_gl-mt3000
```

参数：

| 参数 | 含义 |
|---|---|
| `target` | `devices.tsv` 里的机型 ID（必填，默认 `x86_64`） |
| `version` | 烤进镜像的版本字符串（默认构建日期） |
| `language` | LuCI 语言，如 `en`、`zh_Hans`、`zh_Hant`（默认 `en`） |
| `size` | `auto`（按闪存自动）、`small`（最小）或 `full`（多装排障工具） |
| `release` | 是否同时把固件挂到一个草稿 GitHub Release 上 |

固件文件作为 artefact 附在工作流运行上（设了 `release` 时也附在草稿 Release 上）。

### 本地构建

从 [downloads.openwrt.org](https://downloads.openwrt.org/releases/25.12.5/targets/)
下载机型对应 target/subtarget 的 Image Builder，把本仓库的 `files/` 作为 `FILES`
覆盖层拷进去，按机型架构打入 EasyTier，再用 profile 和 `packages/common.txt` 里的
包清单跑 `make image`。确切步骤以
[.github/workflows/build.yml](.github/workflows/build.yml) 为准。

## 刷入固件

已经在跑 OpenWrt 的机器用 `*-sysupgrade.bin` 升级；从原厂固件首次刷入一般用
`*-factory.bin` / `*-factory.img`（具体看机型，查该机型的 OpenWrt 设备页）。

通过 LuCI：**系统 → 备份 / 升级**，选择镜像，刷写，等待 3–5 分钟。

通过 SSH：

```bash
scp openwrt-*-sysupgrade.bin root@192.168.11.1:/tmp/
ssh root@192.168.11.1 'sysupgrade -v /tmp/openwrt-*-sysupgrade.bin'
```

刷完后打开路由器 LAN 地址上的 LuCI 管理页（当前镜像为 `192.168.11.1`），立即
设置 root 密码。

## manual provider（自带配置）

用内置的 `manual` provider 时，OpenVPN 配置由你自己提供：

1. 在 LuCI 打开 VPN provider 页面，上传你的 `.ovpn` 文件。
2. 服务器若需要用户名和密码，也在那里填（存在 `/etc/freewrt/manual.auth`，
   权限 600）。
3. 可选：开启 EasyTier 组网，填网络名、密钥、peers 和本机的组网地址。

核心只需要这些：`provider_ovpn` 把配置交给它，之后的路由全由核心管。完整接口
（包括 manual provider 读的 UCI 选项）见 [docs/provider.md](docs/provider.md)。

## 写自己的 provider

provider 就是一个 POSIX shell 文件，放在 `/usr/lib/freewrt/provider/<名字>.sh`，
至少定义 `provider_ready`、`provider_ovpn`、`provider_check` 三个函数。可选函数
提供组网设置、出口地区名单、给 LuCI 显示的账号状态、以及登出。provider 不管路由
——核心会剥掉 provider 返回的配置里的路由指令，换上自己的。

用 `uci set freewrt.main.provider=<名字>` 选择 provider。接口约定（包括遥测与
密钥的规矩）见 [docs/provider.md](docs/provider.md)。

## 目录

| 路径 | 内容 |
|---|---|
| `devices.tsv` | 支持机型表 |
| `packages/` | 全机型统一包清单（`common.txt`）与 full 档附加（`full-extra.txt`） |
| `files/` | 烤进固件的脚本、配置与 LuCI 页面 |
| `tests/bats/` | 脚本测试 |
| `.github/workflows/` | `build.yml`（构建）、`test.yml`（测试） |
| `docs/` | provider 接口与设计说明 |

## 许可证

freewrt 以 GNU 通用公共许可证第 2 版发布，见 [LICENSE](LICENSE)。OpenWrt 与
EasyTier 组件遵循各自的许可证。
