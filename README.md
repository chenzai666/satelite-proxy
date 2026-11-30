# Satelite

Windows Flutter 预览与现有版本的内存对照见[Flutter 桌面预览说明](docs/flutter-desktop-preview.md)。

## 本分支 1.0.46

节点网格的更多操作使用独立小号图标按钮，协议标签与按钮分开排列；列数按实际内容宽度调整，避免侧栏或缩放挤压卡片。SOCKS/SOCKS5 链接兼容普通凭据和 Base64 编码的用户名／密码组合，支持标准与 URL-safe Base64；百分号仅在 URI 组件边界解码一次，保留密码内的加号、冒号与字面百分号。

订阅更新恢复源节点顺序，同时保留本地追加节点。手动节点后来被同一订阅收录时，连接参数唯一匹配后自动转为订阅节点并归位，保留本地编辑及引用；参数不同或无法唯一确认时继续独立保留。

已选择性整合上游正式版至 1.0.46：保留既有智能选路、Xray XHTTP 兼容、原生 Mihomo 策略组、节点拖拽/右键编辑分享、UWP 回环和 IPv4/DNS。新增分组测速、独立订阅列与 OpenVPN 原文委托支持；同版本修复订阅刷新顺序、本地编辑保留及 Delete 删除。安装包和便携包见[本分支发布页](https://github.com/chenzai666/satelite-proxy/releases)，更新说明见 [1.0.46 发布说明](docs/release-1.0.46.md)。同版本修复请核对发布说明中的构建提交与时间，而不只看版本号。

当前发布流程仅验证 Windows x64，默认内置 sing-box，其余内核按需下载；没有改成强制捆绑三内核。上游另有 Linux AppImage 与独立的 Android 项目 [Interstellar](https://github.com/zn0wii/interstellar)，它们不属于本分支的已验证发布包。本分支已接入 Linux DMA-BUF 兼容修复，但尚未补齐和验证 Linux 打包流程。

### 卡片式概览仪表盘

概览“更多”菜单会根据窗口与滚动区域自动调整位置；“指定配置”子菜单选择有空间的一侧展开，支持界面缩放和 Esc 关闭。切换内核统一使用左下角菜单，移除概览内重复入口。

2026-11-08 补充：专业模式采用真实左侧导航，窄窗口默认收为图标栏，可手动展开；简洁模式保持原布局。概览缩小卡片留白，修正底部列宽，首页图形重新使用设置中的粒子、经典或笑脸样式。

状态卡增加出口 IP 信息：组织名称完整换行、可复制，并可打开详情查看运营商、ASN、网络类型、风险分和来源。参照 FlClash 采用多源分批回退，通过 HTTPS 查询 ident.me、IPQuery、IPLocate、ipapi.is、proxycheck.io；不接入其免费明文 HTTP 的 ip-api.com，不发送订阅、UUID、密码等节点凭据。家宽、商业、机房、移动、ISP 网络分别按同一 IP 的明确类型展示，信息不足保持未知。质量沿用 FlClash 分级：家宽/移动/商业为优、机房为普通、Tor或滥用标记为风险，未知类型保持未知。IPQuery 的0–100风险分及本地阈值留在详情里单独展示（0–20低、21–50中、51–100高），不作为网速评价。

首页显示家宽、移动、商业、机房四种类型标签；机房质量显示“普通”，Tor或滥用风险优先提示。状态卡将出口信息放在上半部，节点名称、协议延迟及切换操作放在下半部。

出口 IP 使用大号字体完整显示，前面的国家代码按钮随实际查询结果变化；点击可重新获取出口信息，查询期间保留地址并禁用重复点击。IPv6 自动换行，类型、质量和完整组织名仍保留在下方。

首页出口探测采用 FlClash 的八个固定 HTTPS 来源和顺序：Cloudflare trace、IP.SB、IPinfo、IPWho、GeoJS、Country.is、IPQuery、ident.me。首个来源慢时每 800 毫秒增加一路，失败立即尝试后续来源，最多并发三路、总计六秒。IP 详情分开显示出口检测接口、检测时间和组织／类型的资料来源。同一路线返回概览时可复用 30 秒出口结果，国家代码按钮仍强制实测；资料查询独立按 IP 缓存，切换路线重新验证出口。

服务检测参照 FlClash 的分工：Google/GitHub 测连通性，其余服务检查各自的公开只读响应，区分可用、地区不支持、访问拦截、仅自制内容等状态；地区来自服务响应。Claude 使用自己的 trace 端点，普通 HTTP 403 单独显示请求受限，详情保留响应码。Disney+ 使用只读页面信号，不创建设备或交换访客令牌；缺少明确标记时显示无法判定。

服务详情显示主请求的出口 IP、命中规则和策略路径，辅助地区查询单独列出。sing-box/Mihomo 生成配置按实际连接的来源端口、目标域名和端口唯一关联，再沿该连接已确认的出站复测出口；服务接口自身回显 IP 时优先采用。结果不套用首页出口，成功复测按会话、出站及地址族缓存30秒。诊断端口冲突时停用辅助通道，正常代理仍可启动；出口补查超时保留已取得的服务状态和地区。自写配置不自动改写，完整出口复测要求应用生成的认证诊断入口；Xray 当前提供服务检查及接口自报IP，缺少连接证据时明确标注能力范围。

“服务状态”卡默认展示 Google 和 GitHub，点击可展开13项服务，支持单项重测、全部检测和选择1–4个常用展示项。全部展示项在开启/关闭代理、切换检测路径时自动重测，新加入卡片的服务立即补测；页面可见且在线时每五分钟复测，切回窗口复用未过期结果；超时和连接失败按30/60/120/300秒退避，内核切换调用失败仅首次快速确认一次，隐藏或离线暂停自动检测。卡片显示状态点、服务地区与延迟，详情保留检测类型、HTTP码及检测时间。运行中请求经过当前内核 HTTP/mixed 入口并遵循规则，停止时直连；每项暂态超时/连接失败会沿同一路径重试一次，HTTP受限不快速重试，自写配置只有 SOCKS 入站时提示不支持。检测有并发、正文大小和超时限制，跨路径旧结果按版本丢弃；未知响应或压缩编码不兼容时显示无法判定，账号和会员权限仍以实际账户为准。

概览按状态、实时速率、快捷控制、详细信息和分类流量分层展示。顶部上传/下载卡片显示当前速率、本次累计及最近最多60个页面采样中的峰值，折线使用轻量SVG；近期峰值不代表整个内核运行期间的峰值。停止后速率归零，重启或切换内核会重置页面趋势。

代理、直连、未分类和合计仍在下方分别展示，保留原有统计口径。出站模式、选点方式和接管方式复用原控制流程；接管方式继续单选，系统代理与TUN不会因界面重排而同时打开。配置、内核状态、网络探测、局域网和连接趋势均保留。卡片跟随浅深色主题和主题色，支持窄窗口；Mihomo策略组仍通过原节点页入口管理。

### 直接选择自定义配置

在“配置”页直接点击自定义配置卡片即可使用，也支持键盘 Enter 或空格选择。完整 sing-box JSON、Xray JSON 和 Mihomo YAML 按各自内核及原文启动；代理已运行时切换会加载新配置，停止时只保存选择，待开启代理后生效。运行中切换会先检查目标内核是否已安装，缺少时提示安装并保留原选择。

点击普通订阅卡片可切回应用生成配置，并恢复该订阅的节点选择。混合模式下，自定义配置独立运行，不合并进订阅池；切回已启用的普通订阅时保留原有勾选。卡片选中状态按实际保存的运行来源展示，自定义配置中的节点仍按原文管理。

### 协议默认内核与节点单独指定

设置里的“协议默认内核”决定每类节点通常使用的内核；在新增或编辑节点时，还可以为这个节点单独选择内核。优先级为“节点单独指定 → 协议默认 → 自动兼容选择”。节点选择“自动”时跟随协议设置，无须每次切点再手动切内核。

以 Xray 为首选时，自动选择会把 Hysteria2、TUIC、AnyTLS 交给 sing-box；切回适合 Xray 的 VLESS 节点时恢复首选 Xray。选核会检查节点实际参数，保留订阅或用户明确设置的 TLS 策略，不以忽略混淆或全局关闭证书校验来实现兼容。单节点偏好是本地设置，不进入分享链接，订阅刷新保留仍可匹配节点的偏好。

这与原有“多核委托”分别设置：多核委托仍由 sing-box 主核把指定协议转发给副核；自写配置和 Mihomo 原生策略组保持各自的运行方式。后台智能选点继续在当前内核范围内处理。

### 三内核更新的文件占用处理

sing-box、Xray、Mihomo 共用更新保护：Windows 文件共享冲突（错误 32/33）按 100 毫秒间隔重试，每次文件操作最多等待 5 秒；持续占用时返回错误并恢复旧内核。同一内核的安装和恢复内置版本互斥，启动解析等待文件交换结束，避免把交换间隙当成首次启动。

版本文件和下载包中的 DLL/dat 依赖先写同目录临时文件，再替换目标，写入失败时保留原文件。激活或版本提交失败会尝试回滚；回滚失败会明确列出保留的旧内核路径。存在尚未恢复的唯一 `.previous` 旧内核时，后续更新会停止覆盖并提示恢复，启动解析会先尝试恢复它；旧、新文件同时存在时，后续更新先把旧备份保留到独立的 `recovery` 路径。正常更新无需关闭安全软件；相关文件锁回归在 GitHub Actions 的临时目录执行。

<p align="center">
  <strong>卫星飞天，连接无限。</strong><br/>
  轻量、好看的 sing-box / Xray / mihomo 桌面客户端<br/>
</p>

<p align="center">
  <a href="https://github.com/chenzai666/satelite-proxy/stargazers"><img src="https://img.shields.io/github/stars/chenzai666/satelite-proxy?style=social" alt="Stars" /></a>
  &nbsp;
  <img src="https://img.shields.io/badge/macOS-Apple%20Silicon%20%7C%20Intel-111111?logo=apple&logoColor=white" alt="macOS" />
  <img src="https://img.shields.io/badge/Windows-x64-0078D4?logo=windows&logoColor=white" alt="Windows" />
  <img src="https://img.shields.io/badge/Tauri-2-24C8DB?logo=tauri&logoColor=white" alt="Tauri" />
  <img src="https://img.shields.io/badge/Rust-%23000000?logo=rust&logoColor=white" alt="Rust" />
  <img src="https://img.shields.io/badge/License-Apache%202.0-green.svg" alt="License" />
</p>

导入订阅、三内核切换、规则分流、代理链、智能 DNS、系统代理 / TUN、托盘常驻——日常该有的都有。
它**足够轻、足够稳、也足够好看**。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./assets/banner-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="./assets/banner-light.png">
    <img src="./assets/banner-light.png" alt="Banner">
  </picture>
</p>

## 为什么是 Satelite

代理客户端已经够多了。Satelite 不想再做一个「功能清单更长」的壳，而是把 **sing-box / Xray / mihomo** 三颗内核，收成一颗真正能放在桌面上的卫星：

| 你真正在意的 | Satelite 怎么做 |
| --- | --- |
| **体积与内存** | Tauri 2 + Rust，不是 Chromium 全家桶。开着托盘就该被忘掉，而不是占掉半条内存。关到托盘还可选「低内存模式」，把界面卸掉。 |
| **不想被一颗内核绑死** | sing-box（默认）、Xray、mihomo（Clash Meta）可在设置页下载、更新与切换。可选多核模式保持 sing-box 主监听，由 Xray 副进程处理指定协议。 |
| **节点会挂** | 三种选路：手动、内核 urltest、应用侧智能切换。智能模式靠连接日志被动感知 + 按需探测，自动避障，而不是一直狂扫全表。 |
| **不想被配置淹没** | 「简洁模式」只留连接 / 节点 / 流量；「专业模式」打开规则、DNS、Hosts、日志。同一套内核，两套节奏。 |
| **界面也是功能** | 玻璃拟态、浅色 / 深色、多种主题色与自定义取色、首页动效三选一（粒子 / 经典 / 笑脸）。打开窗口的那一秒，就该知道这不是 2018 年的后台面板。 |
| **开箱即用** | 内核自动下载更新并在意外退出后恢复；Clash 订阅、V2rayN Base64、sing-box JSON、分享链接、`clash://` / `sing-box://` / `singbox://` 浏览器一键导入。 |

> 卫星绕着你转，而不是你围着 YAML 转。

---

## 它能做什么

- **订阅与配置**：Clash 订阅、V2rayN Base64、sing-box JSON、节点分享链接；链接 / 文件 / 浏览器深链导入；订阅可定时更新。解析后的订阅节点可逐项编辑，刷新时会继续套用本地修改。也可以把一份完整 sing-box 配置直接当运行时。
- **订阅刷新与删除**：刷新以本次订阅返回的可解析节点为准，并恢复订阅原顺序。删除订阅节点只影响当前列表；下一次成功刷新后，服务器仍提供的节点会重新出现。旧版持久删除标记在对应配置刷新时自动清理。手动追加节点独立保留，删除后不会因刷新而重建；未删除节点的本地改名和参数编辑继续按已有覆盖规则保留。普通订阅的格式标签随实际响应自动识别为 Clash YAML、sing-box JSON、URI 或 Base64 URI，不代表当前运行内核。
- **三内核与协议**：sing-box（默认）· Xray · mihomo（Clash Meta）可自由切换；支持 SS、VMess、VLESS、Trojan、Hysteria2、TUIC、AnyTLS、WireGuard、SOCKS5 等。Xray 手动选中 AnyTLS/TUIC 时会条件性切回 sing-box，避免静默跳过已选节点。
- **代理链**：节点池 + 多跳链式分流（入口 → 中转 → 落地）；仅真正写入当前内核配置的规则才会占用链路引用。
- **智能选路与测速**：手动 · 应用智能避障 · 内核 urltest；TCP Ping 测可达性、真实延迟测整条链路，批量测速结果逐节点回传。
- **节点管理**：按订阅 / 协议 / 国家分组，搜索与排序；可编辑、删除、右键分享链接或二维码。默认平铺显示，只有点击节点前的圆点才切换节点。
- **规则分流**：多规则集（本地 / 远程 sing-box JSON、`.srs`、Clash `.list`），拖拽优先级；策略可整组指定节点、关键词过滤或指向代理链；内置国内站点 / 国内 IP / 海外规则；兜底出口代理 / 直连 / 屏蔽。规则 / 全局 / 直连一键切换。
- **DNS 与 Hosts**：DoH / DoT / FakeIP，DNS 规则集、系统 Hosts、默认解析器与解析诊断；可按需要选择仅 IPv4 或双栈策略。
- **系统代理 / TUN**：系统代理一键接管；TUN（system / gvisor / mixed）；绕过局域网、可选 TUN IPv6、可拦 QUIC
- **端口**：mixed / Clash API、多监听、允许局域网
- **连接与流量**：活跃连接、已关闭、失败请求、流量走向，自动解析进程名；切换节点可自动中断旧连接，流量页也可手动关闭全部连接
- **流量列表布局**：三类列表表头保持单行，窄窗口或放大显示时在表格内横向滚动，保留目标、节点等列的阅读空间。
- **专业模式外观**：统一左侧导航、概览卡片、表格、配置和弹窗的视觉层次，保留主题色、字体颜色、磨砂及首页动效自定义；简洁模式独立保留。
- **状态卡排版**：按内容自然决定高度，右侧展示服务增加时不拉高左侧；节点名称完整换行，切换节点与更多操作位于下方独立一行。
- **界面动效**：侧栏选中背景平滑移动，图标在实心与线框间切换；页面、页签、菜单与弹窗使用统一过渡。“设置 → 外观 → 界面动效”可选标准、跟随系统、减少，默认标准，仅作用于本应用，不修改 Windows 设置。后台轮询不会反复触发选中动画。
- **托盘常驻**：关窗进托盘，开机启动、静默启动、可选托盘图标；内核在后台，窗口可消失
- **多内核**：支持 sing-box、Mihomo 与 Xray；可在设置中切换，也可开启可选的 sing-box + Xray 协作模式。
- **内核自管**：三颗内核可自动拉取和更新，启动会确认端口就绪；意外退出会记录原因并尝试恢复，不用自己找二进制、对版本。
- **中英双语文案**，浅色 / 深色，多种主题色

### 概览的分类流量统计

“流量统计”分别显示**代理、直连、合计**的实时上传/下载速度和本次内核运行期间累计值；存在未识别流量时另列“未分类”。只统计进入 Satelite 内核的流量，完整绕过客户端的连接不纳入。停止后实时速度为零，新一轮启动或更换内核后重新累计；不从网卡总流量或订阅额度反推。

- **Xray**：读取同一次 `/debug/vars` 响应中的各出站计数，`node-*` 归代理、`direct` 归直连，其余辅助或未知出站保留在未分类。保持原有核心计数口径，不额外叠加副内核流量。TLS 分片等辅助层的核心计数可能与节点层重叠，合计是核心报告值，不作为机场计费依据。
- **sing-box / Mihomo**：根据连接快照里的实际出站路径累计已观察到的增量，界面标注“连接采样”。两次快照之间结束的短连接、缺少实际出站信息、超过跟踪上限或不一致的计数留在未分类，避免把漏采流量算作代理。
- 分类累计在后端保留，不依赖概览页是否打开或连接历史的3000条展示上限；每个方向均满足代理＋直连＋未分类＝合计。自写配置缺少可靠出站类型映射时显示分类不可用，保留合计，不按自定义标签名称猜测。

<p align="center">
  <img src="assets/1.png" alt="Windows 概览" width="760" />
  &nbsp;
  <img src="assets/3.png" alt="规则分流" width="760" />
</p>
<p align="center">
  <img src="assets/2.png" alt="应用设置" width="760" />
</p>

## 🖥 平台支持

| 平台            | 状态   |
| --------------- | ------ |
| macOS Apple 芯片 | ✅ 支持 |
| macOS Intel     | ✅ 支持 |
| Windows         | ✅ 支持 |
| Linux           | 🚧 计划中 |

> Satelite Proxy 仍在持续开发中，升级前请备份重要的配置文件。

## 🛠 技术栈

- **代理内核**：[sing-box](https://github.com/SagerNet/sing-box)、[Mihomo](https://github.com/MetaCubeX/mihomo)、[Xray](https://github.com/XTLS/Xray-core)
- **桌面框架**：[Tauri 2](https://tauri.app/)
- **前端**：React + TypeScript + Vite
- **后端**：Rust

## 📦 开发

```bash
# 安装依赖
pnpm install

# 启动开发模式（缺内核或内置规则集时，应用会自行下载）
pnpm tauri dev
```

打包脚本默认拉取对应平台的官方 sing-box 与内置远程规则集（`.srs`）；加 `--all-cores` / `-AllCores` 会把 Xray 与 mihomo（含 geodata）一并打包。未随安装包装入的内核也能从应用设置页在线下载。也可以先手动放进 `src-tauri/resources/`：

```bash
# macOS Apple Silicon / Intel
./scripts/fetch-bundled-core-darwin-arm64.sh    # 或 fetch-bundled-core-darwin-amd64.sh
./scripts/fetch-bundled-xray-darwin-arm64.sh    # Xray（另有 amd64 版）
./scripts/fetch-bundled-mihomo-darwin-arm64.sh  # mihomo（另有 amd64 版）
./scripts/fetch-bundled-rule-sets.sh
```

```powershell
# Windows x64
pwsh scripts/fetch-bundled-core-windows-amd64.ps1
pwsh scripts/fetch-bundled-xray-windows-amd64.ps1
pwsh scripts/fetch-bundled-mihomo-windows-amd64.ps1
# 规则集由 build-windows.ps1 一并拉取
```

### macOS DMG

在 **macOS** 上执行（不必在本机对应架构上编：Apple 芯片可交叉编 Intel）：

```bash
# 按本机架构打包
./scripts/build-dmg.sh

# Apple Silicon
./scripts/build-dmg.sh --arch arm64

# Intel（x86_64）
./scripts/build-dmg.sh --arch intel
# 等价：
./scripts/build-dmg-intel.sh
```

脚本会拉取对应架构的官方 sing-box 内核并打进安装包；加 `--all-cores` 会额外打包 Xray 与 mihomo。产物在：

`src-tauri/target/<aarch64|x86_64>-apple-darwin/release/bundle/dmg/`

### Windows 安装包

```powershell
pwsh scripts/build-windows.ps1                    # NSIS 安装包（默认，仅 sing-box）
pwsh scripts/build-windows.ps1 -Bundle msi        # MSI
pwsh scripts/build-windows.ps1 -AllCores          # 额外打包 Xray + mihomo
pwsh scripts/build-windows.ps1 -Bundle portable   # 解压即用的便携版
```

产物在 `src-tauri/target/release/bundle/nsis/` 或 `.../msi/`；便携版在 `.../portable/`。

也可以直接推送到 `main` 分支，GitHub Actions 会自动构建 Windows NSIS 安装包。构建完成后进入仓库的 **Actions → Windows 构建**，在任务页面底部下载 `Satelite-Windows-*` 构建产物；云端产物保留 14 天，也支持在 Actions 页面手动触发构建。

当前应用版本为 `1.0.46`。工作流会校验 `package.json`、`Cargo.toml` 和 `Cargo.lock` 三处版本一致，正式 Release 使用对应的 `v1.0.46` 标签；后续版本变更时需要同步更新这三处、版本校验脚本和 Actions 标签条件。同版本修复先完成 Actions 构建与测试，再将标签指向验证通过的提交，通过“发布已验证的 Windows 构建”工作流覆盖安装包和便携包；仅推送 main 不等于 Release 已更新。构建通过 Git 提交 SHA 和 GitHub Actions 构建时间区分。

### 局域网代理

开启“允许局域网连接”后，主 mixed 入站会监听 `0.0.0.0:2080`（端口以应用设置为准）。局域网设备应把 HTTP/SOCKS 代理地址设置为 Satelite 所在电脑的局域网 IPv4 和该端口。Windows 用户还需要在防火墙提示中仅允许 `sing-box.exe` 访问专用网络；不要向公用网络或互联网开放该端口。

### Windows 系统代理与 Clash 规则

Windows 系统代理会同时更新注册表、当前 LAN 连接以及已有拨号/VPN 连接，并在规则模式重启内核后重新通知系统应用，减少浏览器、ChatGPT 和软件下载器继续使用旧代理的情况。

规则模式不内置私人反代域名、旧地址别名或对应的后台探测地址。反代域名与普通网站一样，按当前生效的规则与兜底出口分流；未匹配规则不代表一定直连。需要特殊处理时，在“规则”页面添加自己的域名规则并选择出口，将其放在可能命中的宽泛规则之前。更换域名后编辑这条规则即可，无需升级客户端；旧域名是否保留由用户决定。使用原生 Mihomo 订阅策略时，应修改其实际生效的订阅规则或自写配置。

选择“直连”或“代理”是固定出口策略，不等于“直连失败自动代理”。此前 sing-box 专用的固定域名探测/回退特例已移除，不会再覆盖用户规则，也不会无条件定时访问私人反代。若需要自动回退，应在支持该能力的内核配置中显式配置策略组及可编辑的健康检查地址。

远程规则集可直接填写 sing-box source JSON、二进制 `.srs` 或 Clash classical `.list` / `payload:` YAML；Clash 列表会在本地转换为 sing-box source JSON。列表里的第三列策略不会被信任，实际出口仍以 Satelite 中该规则集选择的“代理 / 直连 / 屏蔽”为准。

### 编辑订阅节点

在“配置”页面打开订阅卡片右上角菜单，选择“编辑节点”，即可修改解析后的节点名称、服务器、端口、协议、认证、TLS / REALITY 与传输参数；节点页右键也可编辑。修改只保存在本机，不会写回远程订阅。1.0.46 同版本修复后的新编辑仅保留实际手改字段，其他字段随订阅更新；旧编辑记录缺少原始基线时保守保留完整覆盖。同配置、同协议且源名称唯一时，服务端轮换参数仍可保留节点 ID；重名歧义不强行匹配。

更新订阅会按新订阅原顺序替换该配置的订阅节点，其他配置不受影响；手动添加或粘贴的节点（包括 clone）保留在订阅节点之后。手动拖拽可临时调整排序，下次更新恢复订阅顺序。

节点页选中节点后，Ctrl+C 复制分享链接，Ctrl+V 追加到当前明确的配置，重复节点名称追加 `-clone` 后缀；修改名称也同步到分享链接。Delete 删除已选节点，Ctrl+A 可全选当前可见节点再删除，均需确认；输入框、弹窗及只读自写配置不触发删除。

### 二维码导入与 UUID 生成

配置页的“扫描二维码”菜单支持“扫描屏幕上的二维码（Ctrl+S）”和“扫描图片中的二维码”。屏幕扫描目前适用于 Windows，覆盖各显示器组成的虚拟桌面；扫描时短暂隐藏主窗口并在完成或失败后恢复。截图仅在内存中识别，不保存、不上传，也不修改剪贴板。其他平台可使用本地图片入口。

识别到节点分享链接或 HTTP/HTTPS 订阅地址后，会预填现有导入表单，点击确认才保存。输入框、弹窗内的 Ctrl+S 不触发扫描。支持 PNG/JPEG/WebP/BMP/GIF（16MB、3200万像素上限），使用本机后台 Worker 识别；二维码过小时可放大后重试。

VLESS、VMess、TUIC 的 UUID 输入框旁提供“生成”按钮，点击后生成安全随机 UUID v4。导入已有服务器时应保留服务端分配的 UUID；新生成的值需要服务端同步配置。

### Xray 节点真实延迟测试

Xray 模式的节点页支持单点、分组及批量“测真实延迟”，专业与简洁模式均可使用，主代理未启动时也可测试。客户端按节点创建独立测速进程：Xray 可完整处理的节点使用 Xray；TUIC、AnyTLS、带混淆的 Hysteria2，以及需要保留 `skip-cert-verify` 的节点委托给 sing-box。测速复用现有“UDP 节点兼容模式”：TUIC 缺省补充 h3，显式开启兼容后为 Hysteria2/TUIC 应用跳过证书校验；开关不会降低 AnyTLS 的证书校验要求。经仅本机、带认证的临时 HTTP 入口访问设置中的测速网址，不切换当前节点、不重启主内核，也不修改系统代理、TUN 或活动配置。最多同时测 4 个节点，同一时刻只允许一轮 Xray 模式测速，结果逐节点返回。

测速只使用已安装或随包提供的 Xray/sing-box，不自动下载内核；缺失、配置错误、协议不支持、TLS 错误、连接失败、HTTP 异常响应与真实超时分别显示。连续探测两次，优先报告第二次延迟，第二次失败时保留第一次成功值；仅 2xx 响应视为成功，不跟随重定向、不回退直连或 TCP Ping。临时配置经标准输入传递，不落盘；测速进程结束后回收，异常退出时 Windows Job Object 负责终止子进程。已运行的请求受超时限制，切页不会改变主代理。`xray_http`/`singbox_http` 结果及脱敏错误持久化，切页或重开后可查看；后续 TCP Ping 不覆盖真实延迟的成功或失败结果。测速验证单节点到测试网址的 HTTP 路径。

### Mihomo 策略组与自定义规则

节点管理的圆点和高亮会联动各策略组的实际选择，节点下方显示“选中组”。嵌套组会沿实时选择解析到最终节点；多个组分别使用不同节点时可同时标记多个节点，不再以旧 `current_node_id` 冒充唯一出口。自动组切点会在页面可见时轮询更新，停止代理、直连模式或读取失败时不显示旧选点。它只表示组选择，不代表该节点此刻已有流量；批量操作的勾选状态仍独立。

Mihomo 模式下，“节点”页面默认显示策略组，在组内选择节点或其他策略组；可拖动组卡片空白处排序，顺序保存到本机并在页面切换和重启后恢复。排序只影响展示，不改变规则优先级。规则模式显示实际规则组，全局模式仅显示 GLOBAL，直连模式没有选点组；“节点管理”标签仍可编辑、分享、测速、删除和整理节点，但不直接切换代理节点。简洁模式的节点页面也采用相同入口。

新加入的普通订阅（链接、文件、粘贴和单节点）默认采用本分支的用户 INI 模板，节点参数仍来自订阅，策略组与规则不使用原订阅版本。模板默认来源为 [new_config.ini](https://raw.githubusercontent.com/chenzai666/sub-ini/refs/heads/main/new_config.ini)，随程序带有可离线使用的快照，规则列表由 Mihomo 按规则提供者缓存和更新。INI 定义的选择组、自动组、节点过滤、探测间隔、规则顺序及 FINAL 出口都会保留，不把 FINAL 偷换回主代理组。混合启用多个订阅时，只要其中一个启用自定义模板，全部启用节点共用该模板。

已有订阅保持原有行为。在“节点 → 策略组 → 规则模板与基础覆写”勾选“当前启用配置使用此模板”并保存，即可显式切换。模板 URL、INI 和基础覆写 YAML 都可编辑；“拉取 INI”只更新待保存内容，保存后才应用。下载或解析失败不会替换已有规则。取消勾选并保存可恢复原订阅策略。自写的完整内核配置不参与此覆写。

基础覆写沿用 mixed 2080 入口，不增加 7890/7891；实际端口仍跟随应用端口设置。模式、TUN、控制接口和认证由应用管理。DNS 按用户模板完整覆写：国内/直连解析、FakeIP、过滤列表、IPv4、海外 DoH fallback 等均可编辑。海外 fallback 的 `#proxy` 指定经代理组访问；切到全局时使用 GLOBAL，直连模式移除此代理标记。模板启用时，应在此 YAML 修改 Mihomo DNS，而非本地 sing-box DNS 页。

默认覆写包含 `allow-lan: true` 和 DNS `0.0.0.0:7874`，启用后会开放局域网监听；不需要共享时改为 `allow-lan: false`，DNS listen 改为 `127.0.0.1:7874`，防火墙仅允许可信专用网络。控制接口始终保持本地监听。

### SudoKu 协议

支持 Clash YAML 的 `type: sudoku`、官方 Base64URL JSON 格式的 `sudoku://` 链接，以及包含这些链接的 Base64 订阅。可手动添加、右键编辑、Ctrl+C 分享和 Ctrl+V 追加到当前配置。密钥单独填写；高级参数 JSON 使用 Mihomo 字段名，保留加密方式、填充、自定义表、下行模式、HTTPMask 与复用。

SudoKu 由 Mihomo 处理：先在设置中下载 Mihomo，手动选择 SudoKu 节点时，若当前内核不能处理且没有有效副内核委托，会自动切换到 Mihomo。也可以在 sing-box 主内核下开启“设置 → 多核模式”，将 SudoKu 指定为 Mihomo，此时选择节点保留 sing-box 主监听。后台智能选路不会自动改变主内核。官方项目要求 Mihomo 高于 1.19.21，本项目下载脚本默认 1.19.30；不把 Xray 的同名传输混淆当作兼容协议。

分享链接采用官方短链字段；名称、填充率、UDP 开关及独立复用设置通过附加 JSON 字段在 Satelite 间保留。其他客户端对这些扩展的支持不同，官方客户端会忽略扩展并使用其填充默认值。加密及 HTTPMask 参数必须与服务器一致；导入明确指定的 `none` 会保持原样，新建节点默认 ChaCha20-Poly1305。

### UDP 节点兼容模式

TUIC 节点在订阅未提供 ALPN 时会自动补充标准的 `h3`。如果可信订阅中的 Hysteria2/TUIC 节点仍提示“证书不受信任”，可在“设置 → 端口与网络”开启“UDP 节点兼容模式”。该模式仅对这两类协议设置 `insecure=true`，不会改动 VLESS、Shadowsocks 等其他节点。

> 此模式会跳过服务器证书验证，存在中间人攻击风险。应优先要求节点服务商修复证书链，并且不要对来源不明的订阅启用。

---

用着顺手的话，点一颗 [Star](https://github.com/chenzai666/satelite-proxy)，卫星会飞得更稳一点。

## 友情链接

- **佬友聚集地** [linux.do](https://linux.do/)
