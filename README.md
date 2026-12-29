# Sing-box 管理面板

面向 Debian / Ubuntu / RHEL 系与 Alpine（OpenRC）服务器的 Sing-box 一键管理脚本。通过交互式菜单集中管理 VLESS-Reality / AnyTLS-Reality / Shadowsocks 2022 节点、TCP/UDP 端口转发、Cloudflare WARP 分流、DNS 与防火墙，并内置 BBR / BBRv3 网络加速切换，提供配置校验、自动备份和失败回滚。

## 一键安装

```bash
bash <(curl -sL https://raw.githubusercontent.com/3922510-creator/singbox/main/install.sh)
```

Alpine（自带 ash、没有 bash）用这一行：

```sh
wget -qO- https://raw.githubusercontent.com/3922510-creator/singbox/main/install.sh | sh
```

安装器是 POSIX sh 写的，会把 `bash`、`curl`、`jq`、`qrencode` 等依赖一并装好（Alpine 上自动用 `apk`，需要时自动补 `community` 仓库）。
Alpine 上安装/更新核心时，脚本会实测官方二进制能否运行，不能就自动 `apk add gcompat libc6-compat`（官方 release 是 glibc 构建，Alpine 是 musl）。

安装完成后运行：

```bash
SB      # 或 sb
```

也可以直接下载脚本：

```bash
curl -fsSL https://raw.githubusercontent.com/3922510-creator/singbox/main/singbox.sh -o singbox.sh
chmod +x singbox.sh
sudo bash singbox.sh
```

## 主要功能

### 节点与转发

- VLESS-Reality 节点添加、删除与管理
- VLESS + WS 无 TLS 直连：`sb → 节点管理 → 7`，默认 TCP `10080`，可自填 UUID 和路径，留空则随机生成。已有节点在 `sb → 节点管理 → 8` 编辑。配置负载均衡时，在两台后端填相同的 UUID 和路径（路径区分大小写）。保存会重启 Sing-box，可在选项 `1` 重新获取分享链接和二维码。传输不加密。
- VMess AEAD + WS 无 TLS：`sb → 节点管理 → 9`，默认 TCP `15949` 和固定路径 `/api/v1/stream`，都可自填。UUID 留空随机生成，`alterId=0`，不配置 TLS 或 WS Host。保存会重启当前 sing-box 服务，失败自动回滚；选项 `1` 可重新获取 `vmess://` 链接和二维码。经 IX 或其他转发入口时，客户端地址填写实际转发入口，而不是落地机公网 IP。
- 编辑已有节点：`sb → 节点管理 → 8`，支持 VLESS、VMess、AnyTLS 和面板生成的 SS2022。可修改端口、UUID／密码／密钥，以及适用节点的 WebSocket 路径、REALITY SNI 和首个 Short ID；留空保留原值。只改选中的节点和用户，不改节点类型、标签或分流规则。保存前会确认，校验或启动失败会回滚。改端口后会尝试放行新端口，不自动删除旧防火墙规则，也不会修改外部转发。
- AnyTLS-Reality 节点添加、删除与管理（需 sing-box ≥ 1.12.0，低于该版本菜单会直接拒绝并提示升级）
- Shadowsocks 2022：`sb → 节点管理 → 6`，默认 TCP/UDP `8388`，使用 `2022-blake3-aes-256-gcm`，自动生成 32 字节密钥。客户端须支持 SS2022。若新节点导致服务无法启动，恢复上一份配置。
- 三种节点都支持分享链接与二维码，分享链接含连接凭据，请勿公开。
- TCP / UDP 端口转发规则增删查

> **AnyTLS + Reality 的客户端限制**：服务端只有 sing-box 内核能跑；客户端需 sing-box 内核（官方 sing-box、Karing、Hiddify、v2rayN 等），
> 或 Shadowrocket 2.2.65+（类型选 AnyTLS，TLS 开启后填 SNI / 公钥 / 短 ID / 指纹，导入 `anytls://…?security=reality&pbk=&sid=` 链接会自动带上）。
> mihomo（Clash Meta）明确不支持 AnyTLS+Reality（服务端与客户端都不支持），Xray 不支持 AnyTLS。
> 想要全平台可用的节点用 VLESS-Reality，要抗 TLS-in-TLS 长度特征时用 AnyTLS-Reality。

### WARP / SOCKS5 出口与分流

主菜单 → `3` → `10` 添加或更新一个 SOCKS5 出口（地址、端口，可选用户名和密码）。
配置出口不会自动开启分流，也不会改默认出口；两个出口都配置时，可逐条规则手动选择，不自动回落。
进入 `3` 页面直接实测并显示 `S5` / `WARP` 的 IPv4、IPv6；IPv6 检测不到则不显示。同次菜单会话复用检测结果，配置变更或重新进入页面会重新检测。临时核心使用系统分配的本地端口，不改生产配置或重启服务。

- 基于 sing-box 1.11+ `endpoint` 架构配置 WARP
- 免费 WARP 账号自动注册与配置（直连 Cloudflare 官方 API，无需 Zero Trust 或第三方注册工具），默认接入 `162.159.192.8:2408/UDP`，不会自动开启分流
- AI 分流开关（`SagerNet/sing-geosite` `geosite-category-ai-chat-!cn.srs`，默认每 24 小时自动更新）
- 流媒体分流开关（`SagerNet/sing-geosite` `geosite-category-entertainment@!cn.srs`，默认每 24 小时自动更新）
- AI、流媒体、域名后缀、指定入站节点均可选择 WARP、SOCKS5 或 SS 家宽；AI、流媒体再次选择当前出口即关闭该规则
- 查看、删除三种出口的分流规则；删除出口仅清理指向该出口的分流规则

### v3.8.6：配置保护、防火墙与 SS 家宽

- 已存在的配置若损坏、为空或不是 JSON 对象，脚本会报错退出，保留原文件和 `.bak`，不会自动重置。只有配置不存在时才初始化；各操作遇到配置错误立即中止。
- VLESS-Reality / VLESS + WS / AnyTLS-Reality 只申请放行 TCP；SS2022 和端口转发申请 TCP + UDP。防火墙结果单独显示，失败或未识别时不再显示“已放行”。原生 iptables/ip6tables 仅尝试为 INPUT 默认 DROP 补规则，自定义链、nftables、规则持久化和云安全组仍需人工核对。
- `sb → WARP / SOCKS5 / SS 出口与分流 → 12` 添加或更新 SS 家宽，使用 `isp-ss` 标签，也可接管已有同名 Shadowsocks 出站。地址、端口、加密方式和密钥需与家宽服务端一致；支持三种 SS2022 方式与 aes-128-gcm / aes-256-gcm / chacha20-ietf-poly1305。不安装或修改远端家宽服务。
- SS 家宽复用 AI、流媒体、域名和指定节点分流，以及临时核心出口 IP 检测；添加出口不会自动启用分流或更改默认出口。更新保留规则及原出站其他选项；配置经核心校验，启动失败自动回滚。菜单 `13` 删除 SS 出口及关联分流规则，保留其他出口；SS 为默认出口时拒绝删除。

### 网络加速（BBR / BBRv3）

菜单入口：主菜单 → `6` 网络加速。常用的 BBR、切回 CUBIC 和 TCP 缓冲区直接可选；切换 `fq`、查看完整状态与管理内核集中在 `4` 高级选项。

- 一键切换 `BBR + fq` / `BBRv3 + fq`，或恢复系统默认 `CUBIC + fq_codel`
- 即时生效：写入 `/etc/sysctl.d/99-zz-bbr-mode.conf` 持久化，同时替换网卡根队列（默认队列只对新网卡生效）
- 先 `tc` 实测内核支不支持目标队列，不支持就直接拒绝且**一点配置都不改**（避免把内核没编译的 qdisc 写进 sysctl.d），回读校验失败还会把配置文件恢复原样
- 自动判定内核是否 BBRv3（内核 release 名 + `tcp_bbr` 模块 version 字段），不靠猜
- 从第三方源（`XDflight/bbr3-debs`）安装 BBRv3 内核（仅 deb 系；Alpine 用官方内核），可自选版本，不自动重启
- 查看已安装内核与完整状态判定依据

### 系统与网络工具

- 安装 / 更新 Sing-box 核心
- `服务与核心 → 8`：卸载核心和服务并删除配置，保留 `sb` 面板。`服务与核心 → 9`：同时删除 `sb` / `SB` 并退出。两项均需输入 `y`，会删除 `/etc/sing-box`（含配置备份），不改动防火墙、DDNS 或 Swap；需要保留配置时请先备份到其他目录。
- 服务启停、状态查看和日志查看
- 流媒体与 AI 快捷检测，以及 IP 质量体检（`检测与运维 → 2`，接入 [xykt/IPQuality](https://github.com/xykt/IPQuality)，涵盖风控评分、主流流媒体/AI 解锁、邮局与黑名单检测；确认后以 root 权限下载运行外部脚本）
- 回程路由：主菜单 `8` → `3`，回车默认测 IPv4 三网，也可选 IPv6、多地含教育网或自定义 IP。探测时直接显示每跳 IP、ASN（查得到时）和延迟，最后附汇总。NextTrace 不可用或未取得跳点时，尝试本机 `traceroute`，只显示 IP 和延迟；两者均限时。没有 IPv6 路由会跳过，不会等待探测超时。
- **SSH Bark 告警**：`sb → 8 检测与运维 → 6 SSH 登录告警（Bark）`。选 `1` 粘贴以 Device Key 结尾的 HTTPS Bark Webhook URL（支持 URL 中的 HTTP Basic Auth，不回显；不要附带示例消息或查询参数），或留空分开填写服务地址与 Device Key，再选 `2` 测试。仅支持 systemd/journald，需要 Python 3。监听启用后的 SSH 日志：成功登录逐次通知，同一 IP 5 分钟内失败 5 次才通知，30 分钟内不重复爆破告警。只通知，不封禁、不改防火墙，Key 存在 root 可读的 `/etc/sb-ssh-bark.json`。选 `3` 可停用并保留配置；选 `4` 可为每台 VPS 设置独立备注，通知标题及 Bark 分组都会显示备注，留空则用系统主机名。不需要重新填 Webhook 或重启告警服务即可修改备注（从旧版升级后，需先重启一次告警服务以加载新版）。服务中断时的事件不补发，也不能检测宿主机绕过 SSH 的操作。
  - 输入 `y` / `Y` 后才下载并以 root 权限运行上游脚本，`n` 或直接回车取消；首次运行可能安装 NextTrace，结果仅供参考。
  - HTTPS 下载、超时和语法检查，结束后清理面板下载的临时文件；失败会返回面板。不修改 sing-box 配置、不重启服务。
  - 此入口运行在线第三方代码（包括其后续安装器），不是内置离线检测；检测目标、线路判定、架构与发行版兼容性由上游维护。
- DNS 设置（Cloudflare、Google、Quad9、AliDNS、自定义）
- 主菜单 → `7` 防火墙管理（UFW）：输入裸端口如 `443` 管理 TCP 和 UDP，或输入 `443/tcp`、`443/udp` 只改指定协议。`3` 查看已配置规则；确认启用后先放行已识别的 SSH TCP 端口，放行失败则不启用。进入菜单不会安装 UFW。
- 配置查看、手动编辑、校验、重置和回滚

## 安全与可靠性

- 必须使用 root 运行
- 配置修改先写入临时文件，校验通过后才正式替换
- 自动保留上一次有效配置，失败时自动回滚
- 使用并发锁，避免多个管理实例同时修改配置
- 规则集首次使用时自动下载，服务器需要能够访问 GitHub

## 系统要求

- Debian / Ubuntu / RHEL 系，或 Alpine（OpenRC）；init 系统自动识别
- root 权限
- 建议使用支持 UTF-8 的终端
- 安装脚本会自动安装 `curl`、`jq`、`wget`、`qrencode`、`bash` 等依赖

## 各发行版差异

| 项目 | Debian / Ubuntu / RHEL | Alpine |
| --- | --- | --- |
| 服务管理 | systemd (`systemctl`)，`Restart=on-failure` | OpenRC (`rc-service` / `rc-update`)，服务文件 `/etc/init.d/sing-box`；由 `supervise-daemon` 托管，进程崩溃/被 OOM 杀掉后 10s 内自动拉起（v3.4.8+） |
| 官方二进制 | 直接可用 | 需 `gcompat` + `libc6-compat`（脚本实测不能跑就自动装）；备选 `apk add sing-box`（musl 原生，版本略旧） |
| 日志 | `journalctl -u sing-box` | `/var/log/sing-box.log` |
| 包管理 | `apt` / `yum` | `apk`（二维码在 `libqrencode-tools`，需 community 仓库） |
| 防火墙 | ufw / firewalld | 默认无防火墙；若自建了 DROP 规则，添加节点时会用 `iptables` 放行 |
| BBR 切换 | 支持 | 支持（首次自动 `apk add iproute2` 拿到 `tc`） |
| BBRv3 内核安装 | 支持（deb） | 不支持，用官方内核：`apk add linux-lts` 等 |
| 无 init 的容器 | — | 自动降级为 `nohup` 托管，重启后需手动拉起 |

## 更新

重新执行一键安装命令即可更新脚本：

```bash
bash <(curl -sL https://raw.githubusercontent.com/3922510-creator/singbox/main/install.sh)
```

## 项目文件

- `singbox.sh`：主管理脚本（需要 bash；systemd / OpenRC 兼容）
- `install.sh`：一键安装与更新脚本（POSIX sh，Alpine 可直接用 `sh` 跑）

## 免责声明

本项目仅用于合法的服务器运维和网络测试。请遵守所在地区法律法规以及服务提供商的使用条款。

## 节点备注

- 添加 VLESS-Reality / AnyTLS-Reality / SS2022 节点时可输入备注（最多 80 字），支持中文、空格及特殊符号；分享链接的名称会自动 URL 编码。
- 已有节点：`sb → 节点管理 → 2 修改节点备注`，留空恢复默认名称。
- 列表、分享链接及二维码同步使用备注；已经导入客户端的名称不会自动变化，需重新导入或在客户端手动修改。
- 备注保存在 `/etc/sing-box/.meta/node-names.json`（权限 600），不修改节点内部 tag、端口、认证或路由，修改备注无需重启服务；原有节点未设置备注时继续显示 tag。

备注功能回归测试（隔离临时目录，不操作生产配置/服务）：

```bash
python3 -m unittest discover -s tests -v
```

## Swap 管理

入口：`sb → 8 检测与运维 → 5 Swap 虚拟内存`。

- 查看系统全部 Swap 和内存状态；自定义 128–65536 MiB 创建 Swap，并写入 `/etc/fstab` 开机启用。
- 只创建和删除 `/var/lib/sb-swap/swapfile`，使用独立标记识别归属，不接管已有 `/swapfile`、Swap 分区或 zram；目录已存在时拒绝覆盖。
- 添加、删除都需输入 `确认`；删除前检查可用内存，`swapoff` 失败不会删文件或持久化条目。
- 修改 fstab 前保留 `/etc/fstab.sb-swap.bak.*` 备份，以同目录临时文件原子替换；不修改其他条目。持久化失败会尝试撤销创建/恢复启用，失败则保留文件并提示人工处理。
- 当前仅提供普通磁盘文件系统上的通用 Swap 文件流程；拒绝 Btrfs/ZFS、内存文件系统、NFS 和 overlay。容器没有 `swapon` 权限时会报错并清理本次创建文件，不改 fstab。
- 调整容量请先删除再添加；不会调整 swappiness，也不会重启 sing-box 或服务器。面板卸载 sing-box 不会删除 Swap。

## NAT 服务器 Cloudflare DDNS（独立脚本）

适合共享公网 IPv4 会变化、商家映射端口固定的 NAT 服务器。独立安装，**不依赖、不修改、不重启 sing-box**。

```sh
curl -fSL https://raw.githubusercontent.com/3922510-creator/singbox/main/install-ddns.sh -o /tmp/install-cloudflare-ddns.sh && sudo sh /tmp/install-cloudflare-ddns.sh
```

已经是 root 时可以去掉 `sudo`。支持 Debian / Ubuntu / RHEL 系（systemd）与 Alpine（OpenRC）；仅依赖 `sh`、`curl`、`jq` 和 CA 证书，不需要 Python。

安装过程中输入：

1. Cloudflare **API Token**：权限 `Zone / DNS / Edit` 和 `Zone / Zone / Read`，资源限制为对应域名，不用 Global API Key。
2. **Zone ID**：Cloudflare 域名概述页面可查看。
3. 目标完整域名，例如 `nat.example.com`。

IP 来源固定为三个免费 HTTPS 接口，无需选择：

- ip.sb：`https://api.ip.sb/ip`
- ipify：`https://api4.ipify.org`
- icanhazip：`https://ipv4.icanhazip.com`

**三个接口必须全部返回相同且有效的公网 IPv4 才更新**，不是二比一多数投票。任一个超时、失败、返回无效内容或结果不一致，都保留原 DNS，等待下次检查。查询强制 IPv4，绕过环境代理；不读取本地网卡、不查询商家域名、不接受自定义来源。

**注意：接口获取的是公网出口 IPv4。** 三方一致不代表能验证 NAT 入站映射，使用前仍应核实出口与入站映射 IP 相同。

脚本每 60 秒检查一次，变化后更新 A 记录并设为**仅 DNS（灰云）**、TTL 60 秒。首次写 DNS 前展示地址并要求确认；无变化不写入，获取失败保留原 DNS；已有 Shell 安装会进入确认升级流程，未知同名文件拒绝覆盖，遇到同名 CNAME 或多条 A 记录会拒绝。域名生效速度受 DNS 缓存影响，不保证一分钟内全球生效。不会改 AAAA，若目标域名已有 AAAA，请自行核对，避免客户端优先连接错误 IPv6。

访问仍需带商家分配的**外部端口**，例如：

```sh
ssh -p 30001 root@nat.example.com
```

### SSH 终端管理菜单

安装或升级后，以 root 执行：

```sh
ddns
```

**首页直接显示目标域名、三接口校验策略、开机自启状态、自动更新运行状态、当前 Cloudflare A 记录和灰云状态**，无需进入子菜单。首页只读查询，不更新 DNS、不执行三接口 IP 检测；选 `1` 刷新状态。菜单另有三接口检测、立即更新 DNS、查看查询接口、最近 10 条换 IP 记录、开启/关闭自动更新、Bark 配置（`8`）和测试通知（`9`）。它是 SSH 终端菜单，**不开放 Web 端口，不改 SSH 服务**。状态展示使用中文，不输出 Token；菜单自动清屏，操作结果按回车返回，不再反复堆叠。所有 DDNS 确认统一使用 `[y/N]`：`y` / `Y` 执行，`n` 或直接回车取消。

**已安装 Shell 版**：重新运行上面的一键安装命令，输入 `y` 后升级，原 Token、域名和自启设置保留，不用重新填写，IP 来源统一切换为三个接口交叉验证。升级前自动备份旧脚本到 `/usr/local/lib/cloudflare-ddns.sh.bak.*`，校验新脚本并原子替换；systemd 同时备份并精确更新 DDNS service（`--scheduled` 静默运行、`StateDirectory=cloudflare-ddns` 可写目录），校验并 reload，下次运行加载新版本，不改变 timer 的开关；OpenRC 会在确认后重启 DDNS 服务。旧配置中的 `source_mode` / `source` 字段不再读取，不需要手动清理；无论旧版选过哪种来源，升级后均只走三个固定接口。

Token 仅在本机隐藏输入，存放于 `/etc/cloudflare-ddns/config.json`（目录 700、文件 600），不要发给别人或提交到 Git。安装后手动检查：

```sh
sh /usr/local/lib/cloudflare-ddns.sh --once
```

### 换 IP 日志：只保留最近 10 条

菜单 `5` 读取 `/var/lib/cloudflare-ddns/changes.log`（目录 700、文件 600），格式：

```text
2026-11-04 13:00:00 +0800  nat.example.com  1.1.1.1 -> 8.8.8.8
```

只有**已有 A 记录的 IP 改变且 Cloudflare 更新成功**才记一条；无变化、首次创建、仅灰云设置变化、查询失败或 DNS 更新失败均不写记录。每次原子替换，仅保留最新 10 条，时间为服务器本地时间并附 UTC 偏移。更新加锁，避免手动更新和定时任务同时写日志或重复推送。

后台正常轮询不再输出接口 IP 或“无变化”；系统 journal 自身的服务启停消息不属于这 10 条记录。升级不删除历史 journal、旧 OpenRC 日志或备份，也不会把旧调试日志导入新的换 IP 记录。

### Bark Webhook（支持自建）

在菜单 `8` 只填写一条基础推送链接，隐藏输入并保存到现有的私有配置文件：

```text
https://api.day.app/你的设备Key
http://192.168.1.3:8080/你的设备Key
https://bark.example.com/反代前缀/你的设备Key
https://用户名:密码@bark.example.com/你的设备Key
```

支持 HTTP / HTTPS、自建端口、反代前缀和 URL 内的 **HTTP Basic Auth（`用户名:密码@`）**，无需再填写鉴权字段。用户名或密码包含 `@`、`/`、`#` 等保留字符时须使用 URL 百分号编码。**不要附推送标题、正文或查询参数**。HTTP 会明文传输设备 Key，跨公网建议 HTTPS；URL 不出现在进程参数、换 IP 日志或首页。菜单 `8` 留空后确认可以关闭通知。

成功换 IP 后以 JSON POST 发送域名和 `原 IP -> 现 IP`，不变更 DNS 时不推送。菜单 `9` 发送测试通知，严格检查 HTTP 成功和 Bark JSON `code=200`，不修改 DNS、不写换 IP 日志。显示成功只代表 Bark 服务端确认接收，手机是否实际收到还需自行核对。通知失败不会回滚已成功的 DNS 更新，也不自动重复推送，可用菜单 `9` 检查连接。

systemd 管理：

```sh
systemctl status cloudflare-ddns.timer
journalctl -u cloudflare-ddns.service -n 30 --no-pager
# 停用自动更新
systemctl disable --now cloudflare-ddns.timer
```

Alpine / OpenRC 管理：

```sh
rc-service cloudflare-ddns status
cat /var/lib/cloudflare-ddns/changes.log
# 停用自动更新
rc-service cloudflare-ddns stop
rc-update del cloudflare-ddns default
```

修改配置前先备份；systemd / OpenRC 均会在下次检查时重新读取配置。此安装器不会覆盖旧版 Python 安装，已装旧版的机器需先停用旧服务并备份、迁移，不会自动卸载系统 Python。新的换 IP 日志自动保留 10 条，无需 logrotate。离线测试（不会访问 Cloudflare、不会通知真实设备，也不会操作宿主服务；Webhook 测试仅在本地随机空闲端口运行模拟服务器）：

```sh
python3 -m unittest discover -s tests -p 'test_ddns.py' -v
```

### 多出口与节点专属分流

- `出口与分流 → 7 / 8`：按名称新增多个 SOCKS5 / SS 出口，或选已有出口更新、单独测试 IP、删除。原有 `socks5`、`isp-ss` 标签和规则无需迁移；新增出口不改变默认路由。
- `出口与分流 → 9`：选择入站节点、条件（AI／流媒体／自定义域名）、再选出口。不同入站可将同一条件分到不同出口；同一入站的同一条件再次保存会更新出口。
- 节点专属规则优先于面板的全局规则和节点全流量规则；重叠条件按规则顺序先匹配者优先。`4` 可设整节点兜底出口，`5` 可查看和删除规则。
