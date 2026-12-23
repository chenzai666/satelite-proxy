# AGENTS.md — Satelite Proxy 项目地图

Windows Flutter Dev 的生成式 sing-box 优先使用原订阅辅助端口，遇到占用或与当前生成配置的监听冲突时选用系统分配的回环 TCP 端口。订阅下载凭据与端口来自已成功启动的 Rust 运行会话。回归需真占用原辅助端口并验证 Mixed、Clash API 和订阅下载。

Flutter 预览数据目录使用规范路径完成隔离检查，再转换为指向同一位置的常规 Windows 路径（可转换时）。Mihomo 会为 GeoIP 文件拼接正斜杠，传入扩展路径前缀会让 Windows 拒绝读取。真实内核回归覆盖含中文和空格的隔离路径、现有地理数据库及 GEOIP 规则。

Windows 并行运行正式版和 Flutter 预览时，生成配置的服务诊断入站使用实际回环 TCP 绑定检查。默认诊断端口被占用时省略诊断入站和其专用策略组，保留业务端口和分流规则。回归测试持有临时回环监听来验证冲突处理。

Clash YAML 的 SS2022 密钥兼容由共享订阅解析处理。仅对带百分号转义的已知 SS2022 方法解码一次，逐段验证标准 Base64 和方法对应密钥长度。归一化结果用于模型和 Mihomo 节点条目，保留订阅原文和其他原生字段。校验失败沿用订阅跳过报告。

Flutter 0.4.3 预览：`rule_settings_page.dart` 重构为正式版双栏分流工作台（`300px` 规则集侧栏、分段未匹配策略、拖动调序、多级嵌套 `MenuAnchor` 快速切分流/DNS、6 列本地与 3 列远程明细表），补充 `rule_settings_page_test.dart`；`node_editor.dart` 修复密码/密钥默认掩码问题，改为默认明文并附眼睛切换按钮（`node_editor_test.dart` 覆盖）；包含 Clash YAML 百分号转义 SS2022 密钥兼容。

Flutter 0.4.2 预览：修复 `build_singbox_probe_config` 未注入 `server_dns` 导致含订阅独立 DNS 节点在 sing-box 独立测速路径报 `FATAL: domain resolver not found`（「内核异常」）的问题，同步补齐 `xray_latency.rs` `domain resolver not found` 诊断匹配及 `builder.rs` 单元测试，并将该 Rust 修复合入 `main`。

Flutter 0.4.1 预览：对齐正式版 `NodesPage` 列表与网格布局及直接拖动交互。移除 `nodes.dart` 左侧 6 点独立拖动图标，在 `node_reorder.dart` 新增带 6px 阈值的 `NodeDraggable`（`_SlopDraggable` / `_SlopMultiDragGestureRecognizer`）实现列表行与网格卡直接拖动重排，编辑/测速/删除禁用拖动时界面零错位；`flutter_backend.rs` 的 `NodeRow` 与 `backend.dart` 的 `ProxyNode` 导出可选 `server` / `port` 字段，列表视图改为表头 + 对齐列（名称、订阅、协议/生效内核标签、主机、端口、延迟与操作菜单），网格视图改用三段式卡片，并补充 `node_reorder_test.dart` 与 `flclash_parity_test.dart` 回归测试。

Flutter 0.4.0 预览：整合正式版 `v1.0.47`–`v1.0.48` 全部上游改动（`6308c3e`、`52b43bc`、`81a29f6`，核心版本对齐 `1.0.48`）。适配 `commands/rules.rs` `*_for_state` 与 `flutter_rule_settings.rs`（`SetRoute`/`CreateSet` 新增 `subscription_id`，新增 `"rules_subscriptions"` 桥接接口，`rule_owns_its_pool` 统一支持 `RuleTarget::Subscription`）；Flutter 端 `_rule_settings_editors.dart` / `rule_settings_page.dart` 补齐 `订阅` 分流目标、禁/空订阅提示与可选黑白名单关键字复合收窄，`nodes.dart` 工具栏新增「定位当前」按钮（清除筛选、展开所在分组并滚动高亮），`backend.dart` / `dashboard.dart` / `simple_connect.dart` 按 `名字(id:末4位)` 展示所属订阅并保持概览 `(486, 148)` 启停坐标不变，新增 `upstream_v1048_parity_test.dart`。保留 `Build-Preview.ps1` `cff1205` 基线、`0.3.5` 流式测速及 `0.3.7`–`0.3.11` 全部改进。

Flutter 0.3.11 预览：新增 `startup_theme.dart`（`StartupThemeHint.load`）在 `runApp()` 前同步预读 `store.json` / `flutter_ui.json` 的主题、纯黑、语言、动效与窗口模式，`main.dart` 首帧前同步 `windowManager.setBrightness` 与 `setBackgroundColor` 并用真实主题构造 `MaterialApp` 与 `PreviewController`，`Build-Preview.ps1` 修补 `win32_window.cpp` 拦截 `WM_ERASEBKGND` 使用 `GCLP_HBRBACKGROUND` 填充，配合显窗前双帧等待彻底消除深色启动首帧白闪。

Flutter 0.3.10 预览：`Build-Preview.ps1` 移除 `flutter_window.cpp` 首帧自动 `Show()`，`main.dart` 改在窗口隐藏阶段通过 `scheduleMicrotask` 连接后端、应用保存模式与尺寸位置、同步深浅主题与 `windowManager.setBrightness`（原生 DWM 标题栏），待首帧完成再一次性显窗（静默启动直接不显窗，并保留 3 秒显窗兜底定时器）；`legacy_migration.dart` 新增 `shouldCheckLegacyMigration` 在 `preview-data` 已非空时跳过 `--flutter-migrate` 子进程；`window_layout.dart` 将 `apply()` 防抖屏蔽期放宽到 400ms。

Flutter 0.3.9 预览：`node_editor.dart` 新增与 Rust `core_selection.rs` 对齐的 `resolveProtocolDefaultCore` / `resolveEffectiveNodeCore` 解析逻辑，使「优先内核」在添加/编辑节点与切换协议时动态展示 `跟随协议默认（副内核委托 / 协议指定 / 主内核：…）`；`nodes.dart` 节点卡片与列表为命中副内核委托、协议默认或单节点指定的节点展示紧凑内核徽章与来源提示，`simple_import.dart` / `simple_servers.dart` 透传设置并在 `preview_controller.dart` 单节点保存后同步刷新设置。

Flutter 0.3.8 预览：修复 `flutter_app_update.rs` 脱离更新进程标志冲突（移除与 `CREATE_NO_WINDOW` 互斥的 `DETACHED_PROCESS`，改用 `CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP` 并显式定位系统 `powershell.exe`），解决 Windows PowerShell 5.1 启动即静默退出导致未执行安装包就拉起旧窗口的问题；补齐 DLL/`Uninstall.exe` 锁等待、安装失败重试、`app-update.log` 阶段日志与真实 PowerShell 启动单测。

Flutter 0.3.7 预览：修补 Win32 Runner 初始化居中创建并升级 `WindowLayout` 与 `flutter_ui_preferences.rs`（支持可选 `x` / `y` 坐标与正式版 4-token 迁移），补齐 `onWindowResized` / `onWindowMoved` / `onWindowUnmaximize` / `didChangeMetrics` 监听与隐藏托盘、切模式、退出前的 `flush()` 强刷落盘，新增 `screen_retriever` 多显示器标题栏可达与工作区尺寸夹紧校验（不可达时自动居中回退）。

Flutter 0.3.6 预览：新增软件内一键静默更新（`flutter_app_update.rs` + `core_app_download` / `core_app_apply`），自动区分安装版（`Uninstall.exe` → `setup.exe /S`）与便携版（`portable.zip` 防穿越解压），拉取对应 `SHA256SUMS.txt` 强制校验并通过 `core_download_progress`（`kind: "app"`）推送下载/校验/解压进度，主程序优雅停代理退出后脱离进程树就地覆盖升级（保留 `preview-data`）并自动重启。

Flutter 0.3.5 预览：测速（`test_node` / `test_nodes` / `ping_nodes` / `test_custom_nodes_latency`）与 `smart_switch_now` 全面改为 Rust `BackgroundRequest` 非阻塞后台任务并移出 Flutter 全局 `_run` 锁，测速不再禁用启停代理与切节点按钮；接入 `latency_result` 与 `node_latency_changed` 推送帧实现逐节点实时刷新及智能切换同步；节点列表补齐 `latency_at` 持久化恢复、`PartialLatencyFlush` 中断落盘、真延迟防降级保护及概览运行后自动探测当前节点；概览 `自动选择`（`关闭 / 内核 / 智能`）同步改为正式版 `节点切换`（`手动 / 自动 / 智能`）。

Flutter 0.3.4 预览：退出时 `WindowsTray.exit()` 先 `windowManager.hide()` 再后台完成 `shutdown()`，`_setWindowVisible(false)` 改为先隐藏再回调可见性；`conn_journal.rs` 新增 25ms 切片的 `pause()` 使连接日志线程在退出时可及时中断，WebSocket 读超时降为 50ms。

Flutter 0.3.3 预览：设置 → 内核移除多余 GeoData 按钮并接入 Rust `core_download_progress` 实时事件帧与确定进度条，同步新增「软件版本」检查更新卡（`core_app_update`，仅匹配 `flutter-preview-v*` 标签并复用本地缓存）；节点页改为左键单击仅选中、左侧圆点切换节点、支持 `onSecondaryTapDown` 右键弹出节点菜单；DNS 诊断卡片重绘为高对比度语义高亮状态卡（过滤 `; EDNS:` 伪记录）且「远程 DNS 服务器」弹窗补齐 DoH 示例占位符与引导文案；NSIS 安装器补齐 `MUI_PAGE_DIRECTORY`、`InstallDirRegKey` 与 `MUI_FINISHPAGE_RUN` 及无 `/D=` 就地升级冒烟断言。

Flutter 0.3.2 预览：概览全部双列区块统一 50/50 中线与 `IntrinsicHeight` 行内等高对齐；修复节点页未点选列表时 `Ctrl+V` 等快捷键不生效的问题，并将顶部「导入节点」改为默认支持运行中追加到当前启用订阅（沿用 `appended_node_ids` 刷新保留）；重绘精简配置页工具栏与紧凑 3/2/1 列等高配置卡；设置 → 应用新增可选的 Windows `HKCU` `clash://`/`sing-box://` 协议关联开关。

Flutter 0.3.1 预览：在 0.3.0 基础上完成 Material 3 Expressive 无边框暗色 Tonal 视觉打磨（22px 卡片、`StadiumBorder` 全圆角胶囊按钮与实色高亮分段控件、侧栏 3px 主题指示条），修复出口 IP 质量标签与延迟徽章为独立高对比语义翠绿/正红配色、统一 `IP 信息` 紧凑胶囊高度，并将常规桌面窗口标题简化为 `Satelite`（仅 CI 验证保留调试标题格式）。

Flutter 0.3.0 预览：全面对标 FlClash 重构 Material 3 视觉体系（`ColorScheme.fromSeed` tonal 表面、OLED 纯黑深色、紧凑侧栏、紧凑节点网格、双列配置卡及同步升级的简洁模式）并补齐正式版 1.0.46 剩余功能：专业节点页分组与折叠记忆、独立 TCP Ping、Mihomo 策略组入口、二维码分享与 `Ctrl+V` 追加节点；配置页图片/屏幕二维码扫描与逐内核兼容报告；概览快捷菜单指定自写配置；流量页失败连接加规则（记忆规则集）与内核日志跳转；Flutter 错误归档至应用日志；全局中英文切换与端口编辑离页保存；托盘补齐重启/接管/路由/复制环境变量/低内存开关，以及不修改协议注册表的本地回环单实例唤醒与深链交接。

Flutter 0.2.0 预览：托盘关闭窗口时保留 Rust 与核心，显式退出等待后端恢复系统代理和释放核心。系统代理、TUN、关闭互斥，TUN 沿用 Windows 授权助手；预览端口占用不终止其他进程。流量对照需确认两版真实内核、同一合成 SOCKS 负载和前台页面。单独测试代理恢复与 TUN 路由，全部通过后复用该任务产物发布独立 Windows x64 便携预发布 ZIP；正式 v1.0.46 资产保留。

2026-12-01 Flutter 桌面预览 0.2.1：概览状态卡集中出口、节点、启停和接管，流量与内核运行信息独立排布。启停环形动效遵循系统减少动效，收进托盘时暂停。Flutter 预发布同时提供当前用户安装包、便携包和实测报告，安装包在 GitHub 托管 Windows runner 全程验证，卸载保留预览数据。

Flutter 正式版迁移以 `docs/flutter-desktop-preview.md` 的验收表为准。日志复用现有 Rust 读取和清空逻辑，所有请求限制来源及内容长度。动效沿用正式版的三个首页样式和三个过渡档位。概览路由模式由共享 AppState 事务处理。

Flutter 0.2.3 服务卡使用正式版同一 Rust 检测入口、固定 13 项服务和独立请求证据。只保存选显 ID。Flutter 按连接会话作废旧结果，隐藏页面暂停自动检查。主请求的卡片摘要只使用其自身出口。发布需要通过 Flutter 组件、调度与 Windows CONNECT 归属回归，并验证同一构建的安装包与便携包。

Flutter 0.2.4 将正式版出口查询、节点批量操作和订阅流程接入原生界面。保持业务规则、数据格式和 Rust 路径，以同样的会话、缓存、节点排序、订阅刷新和应用事务为准。在线生效复用正式版重建工作队列，自动更新复用正式版刷新调度。Windows 发布需要核验真实进程树、文件配置刷新及运行中的配置切换，并交付同一构建的安装包和便携包。

Flutter 0.2.5 按正式版专业模式恢复概览卡片排布和八个设置分区。配置应用继续使用共享 Rust 的校验、持久化和内核重建，Flutter 预览启动不得重置用户已保存的网络、出站和选点设置。Windows 登录启动项与正式版分开管理。发包需核验运行时卡片、在线端口设置、DNS/Hosts 与规则/链式配置。

Flutter 0.2.6 接入简洁模式、节点编辑和正式版数据迁移。简洁与专业模式分别保存窗口尺寸。迁移只读取明确选择的正式版数据源，只向空的预览目录写入，并拒绝正在使用的数据目录。设置中按 Windows 常规格式显示盘符和 UNC 路径。发包需通过迁移夹具及原有的运行、安装与卸载验证。

2026-11-30 Flutter 桌面预览：`flutter_ui/` 使用 Dart/Flutter 做概览、节点页和侧栏；Windows Actions 生成标准 runner。Rust 通过 `flutter-preview` 特性和 `--flutter-backend` 启用子进程，分流入口、解析、存储、测速与运行状态复用既有实现；IPC 只走父子进程标准输入输出，数据目录和端口独立，端口占用即失败。基准与正式 v1.0.46 的固定构建比较，使用合成配置、同机同场景，分别保留私有提交与工作集。预览分支及 Actions 产物单独交付。

2026-11-13 节点网格与SOCKS导入：更多按钮必须使用icon-btn并参与卡片头部布局，不能被全局主按钮规则染色或绝对定位盖协议。网格列数按实际容器宽度计算并同步虚拟行，不再仅按window断点猜测。SOCKS的URI先分离userinfo再解析地址，兼容含/的标准Base64；有显式冒号按组件解码一次，无冒号仅对有效UTF-8且含冒号的Base64凭据对解码，内部凭据不再percent decode；普通用户名及空认证保留。SS2022本轮已取消，不夹带修改。新增合成导入/导出回归与真实节点网格浏览器检查，Rust/浏览器/打包仅Actions，版本1.0.46。

2026-11-13 订阅收录手动节点：upsert_subscription在源ID稳定匹配后，根据完整protocol/server/port/config/TLS/transport/UDP及编辑前baseline匹配同订阅appended；完整快照双向唯一才接管，采用手动ID放回源位置、清appended、保留本地编辑及其他手动节点。旧版已有远端副本时迁移选点/收藏/选核/规则/池/链引用，池成员去重后同步单点。未知协议、歧义、源副本已有独立编辑、明确clone、链同时使用双方时保持独立。Rust测试仅Actions，保持1.0.46，本轮不直接修改活动store。

2026-11-12 概览更多菜单：移除重复切换内核入口和其专用状态/handler，统一使用左下角。useDashboardMenuPosition沿DOM裁剪祖先计算可见矩形，主菜单上下夹紧、指定配置子菜单优先向右否则向左，absolute坐标按实测缩放换算；滚动/resize/ResizeObserver仅开菜单时监听并卸载回收。保留原DOM主题/外点行为，菜单仅透明度入场避免transform干扰测量；Esc关闭全层并还焦触发按钮。云端dashboard回归覆盖两级菜单边界与缩放，本机仅tsc/Node，版本1.0.46。

2026-11-11 首页出口 IP（取代旧四路并行）：exit_ip按FlClash的八个固定HTTPS来源依次错峰，先Cloudflare trace，慢则800ms补一路，失败立即补位，最多三路并发，6s/4KiB硬上限。只接受有效公网地址，首个有效响应后取消其余请求，带实际source及Unix毫秒checkedAt；详情与ip_metadata的资料来源分开。保留现有mixed/实际规则、路由快照检查、30s会话缓存及资料缓存。测试仅Actions运行Rust/浏览器，不本机构建。

服务诊断稳定性补充：Runtime仅对生成配置预检私有诊断端口；被占用时完整移除私有入站/选择组/对应规则并停用诊断标记，不阻止业务代理启动、不处理custom。服务业务结果与出口证据补查分阶段，整批截止仍保留已完成HTTP/地区结果。CONNECT隔离测试保留有界退出诊断，证书文件相对专属cwd使用，Rust仍仅Actions。

服务诊断路由必须在 TUN 副核防回环保护之后、订阅及普通分流之前；不要以固定下标插入而挤占保护规则位置。service-diagnostics-tests先执行全部lib单测，再验证真实CONNECT。

2026-11-09 服务出口/地区修复：YouTube/Netflix/Disney正文允许至8MiB仍硬限制；ChatGPT trace与合规查询独立并发、共享主检查剩余预算，单项慢不丢其他已完成地区。reason/regionReason为固定白名单，failed文案“无法判定”。service_route利用reqwest HttpInfo本机源socket精确匹配当前Clash API连接，保留主/辅请求分工；按观测到的唯一叶子出站经独立service-diag-in/service-diag认证loopback入口复测出口，30s缓存按epoch+配置指纹+tag+地址族，不碰用户selector，不套首页IP。builder/mihomo生成专用入口并预留动态端口，隐藏仅限生成配置内部组，custom同名组保留。Xray无Clash连接API时路由证据unsupported，仍接受服务自身回显IP。CI专用CONNECT测试用本机openssl自签服务与假API，无公网DNS/真实内核，本机禁止Cargo/浏览器；service-diagnostics-tests加速定位，发布仍要求完整Windows任务通过。版本保持1.0.46。

2026-11-09 IP顺滑与服务语义：ip_metadata query_with以1s错峰追加来源，首个明确同IP类型返回并取消剩余Future，合并当前已完成风险，不等慢兄弟/串行回退；exit_ip加入固定HTTPS Cloudflare trace。ipLookupCache仅内存：出口按会话路线30s/8项，手动刷新绕缓存，同路线合并在途；metadata按IP300s/64项、unknown/isp30s，跨路线在途不混用，旧回包不覆盖缓存。IpInfoPanel刷新保留同IP数据，新IP立即隐藏旧详情；后端旧epoch查询取消释放许可。服务Google/GitHub连通性，其余固定只读服务规则，region/checkKind可选契约兼容旧响应；普通403仅请求受限，挑战/地区/服务封禁分开，不自动判断代理损坏。Rust/浏览器仅Actions，版本1.0.46。

NSIS构建恢复（2026-11-09）：ci-fetch-nsis.sh仅Actions Windows运行，通过官方资产API下载CLI2.11.4匹配的NSIS3.11及插件0.5.3，固定资产ID/SHA256，有限重试并在编译前失败；暂存两个文件EXIT精确清理，完整工具保留runner缓存路径供Tauri自身再次验证。CLI升级需同步该脚本，禁止绕过摘要或使用第三方镜像。

2026-11-09 国家按钮与大号出口IP：Dashboard以实际countryCode显示两位国家码，缺失/非法用占位，不写死地区；46px SVG按钮复用onProbeExitIp且busy禁连点，IPv4/IPv6大号完整换行，避让启停按钮。类型/质量与完整组织仍用IpInfoPanel，运行时长下移节点区；不增加自动IP查询频率。dashboard真实组件回归验证刷新单次IPC、键盘、国家变化及长IP边界。

2026-11-09 服务频率收敛（取代旧一分钟/焦点补测）：正常结果5min，network_error/timeout按30/60/120/300s退避；IPC失败仅首轮允许2s快速确认，后续慢退避。monitor保存绝对nextDueAt，focus及visibility恢复只续剩余时间，不刷新结果、不推迟期限、不绕过失败退避；隐藏期间完成仍记录期限。online显式一次补测且5s限频。路径变化/新增项/手动操作仍及时，新增加项已在pending时复用请求。Node虚拟时钟和真实组件回归覆盖。

2026-11-09 状态卡自然高度：dashboard-top-grid > dash-hero align-self:start，不随右侧服务项数量拉伸；节点信息占满第4行，切换节点/更多操作独立第5行。专业首页节点名完整换行，移除旧useSingleLineFit及其resize监听，不做截断/缩小字号。2/4服务及短组织IPv4、长名称IPv6截图回归验证hero自身不被拉高，子区域仍独立布局。构建仅Actions，版本1.0.46。

2026-11-09 统一交互动效：uiMotion.ts存储设备本地satelite.uiMotion三档standard/system/reduced，用户要求默认standard且不改Windows设置。root data-ui-motion及data-motion-reduced为唯一归一化结果，系统模式监听matchMedia，storage跨窗口同步。ProMotion.css统一页面/弹层/按钮/手动GlassSeg过渡，保留no-anim避免轮询触发动效，不在页面根长期加transform。SideNav共享200ms指示器以offset坐标吸附，首次/resize/折叠不飞入，六图标activePath实心/非active线框；ResizeObserver/MutationObserver均卸载清理。设置外观提供三档，专业主题/字体/磨砂/首页动效保留。浏览器回归验证标准模式独立OS减少动态、减少模式无动画、六项图标及指示器过渡。

2026-11-09 服务状态刷新修复：serviceStatus monitor 自动检测全部1–4展示项，新选择项入去重队列；路由/代理状态换会话清旧回包，页面可见且在线时60s周期，IPC/timeout/network_error按2/8/30/60s退避，403等不快速重试。隐藏/离线暂停、恢复补测、focus限频5s，stop清timer/队列；Clock注入供Node虚拟时钟测试。服务卡使用内嵌圆角行、状态点/耗时/检测进度，详情保留HTTP语义。后端批次最多8s等旧批次，仅1排队者，取得许可后重采snapshot并核epoch；单服务暂态同路线重试1次，各4s、总8s，间隔250ms，整批25s。不会跨路线直连回退，不按国家预设GitHub状态。本机仅Node/tsc/rustfmt，Rust与真实组件回归及构建走Actions，版本1.0.46，成功后覆盖同版本两包。

首页IP标签约束（用户最终修正）：展示residential/mobile/business/datacenter，normal中文为普通；isp/unknown隐藏主卡类型和unknown质量badge，详情仍显示真实数据。risky始终可见。状态卡出口信息在上、节点信息在下，启停入口保留。ipQuality缺字段兼容unknown，测试等待metadata真实mock完成后断言隐藏/显示。

2026-11-08 IP多源查询（取代下方旧双来源说明）：按FlClash查询组织/类型字段，HTTPS五源ident.me/IPQuery/IPLocate/ipapi.is/proxycheck.io分批回退；不使用ip-api.com免费HTTP，不复制GPL实现。严格同IP匹配、未知不推测家宽、ISP独立。ipQuality独立于旧quality风险字段：Tor/abuse优先risky，家宽/移动/商业good，机房normal，其他unknown；前端主卡显示质量，风险分留详情，缺字段兼容unknown。仅Actions执行Rust/网络仿真及浏览器测试。

2026-11-08 专业视觉统一：ProAppearance.css 仅以pro-shell限定，App.tsx及概览/流量/配置/选核夹具加载。中性分层材质、侧栏左条选中态、页面间距、表格表头、配置卡和弹窗圆角统一；全部色彩复用现有token，不覆盖主题/字体色/磨砂设置、不新增持久设置，简洁模式保持原样。DashboardPage.css/DashboardRateCard.css精修主次和启停动效，无新增网络或图表库，测试/客户端构建仍走Actions。

2026-11-08 流量表头修复：conn-table 最小宽960px，table-wrap内部横向滚动；目标列明确conn-th-dest并分配剩余宽度，表头不换行。连接中/已关闭/失败复用样式，虚拟行仍35px，不改变轮询/筛选/连接操作。traffic-table真实组件夹具在Actions检查中英、窗口与缩放下表头文字边界和表体对齐，客户端构建仅Actions，版本1.0.46。

分类与动效修正：IPQuery的非机房/非移动标记不推导家宽；同时查询固定HTTPS proxycheck.io/v3/<ip>，仅匹配同一IP的明确network.type（Residential/Business/Hosting/Wireless/ISP）映射家宽/商业/机房/移动/ISP，否则unknown。residential_inferred保兼容但恒false，不把ISP名称当家宽。两请求并行且各7s/64KiB，明确数据源。状态卡背景仅运行时CSS慢速流动，减少动态效果时停用；HeroVisual仍跟随用户选择。

2026-11-08 侧栏/网络信息：ProShell用SideNav（6项、折叠、ThemeSwitch/UiModeMenu），简洁模式保持；fixture必须同一真实侧栏，禁止空aside。Dashboard恢复HeroVisual在启停按钮内部展示，保hero_style三分支；compact样式底部用.dashboard-bento .dashboard-bottom-grid明确优先级。IpInfoPanel组织完整换行复制，原生dialog详情；services/ip_metadata查询固定IPQuery和proxycheck.io HTTPS已验证公网IP，64KiB/7s/单并发/300s最多64缓存，类型以明确字段为准，缺字段unknown，风险阈值说明。ServiceStatusCard/serviceStatus.ts固定13项，自动仅常用项，详情手动/全量检查，epoch防陈旧，localStorage只存展示ID。后端network_probe显式no_proxy、运行走实际HTTP入口(含direct规则模式)、停核直连；custom无HTTP入口报不支持，无失败fallback/无redirect。service_status仅取header，4并发/6s单项/25s整批，固定catalog不可传URL。AppState::probe_snapshot用真实runtime/store try锁不走UIcache，core transition事务起止递增probe_route_epoch，命令(含IP缓存返回)复核版本；所有核心事务(包括串行读取)保守使旧检测失效。网络/路径/分类测试仅Actions；本机Node/tsc/rustfmt，版本1.0.46。

2026-11-08 概览卡片布局（首轮，动效已在上方补充修正）：DashboardPage.css只作用dashboard-bento，不改共享简洁模式；顶部状态/圆形启停与DashboardRateCard双方向速率，独立三组GlassSeg保原动作和capture单选，中部四信息卡，下部TrafficStatsCard与SimpleTrafficSpark。bottom保留instrument-grid类以复用趋势expanded样式，禁止对根加container-type/transform而困住fixed全屏与modal。速率卡仅消费现有snapshot/spark，最多60点的近期峰值不标会话峰值，不增加请求；停止0速率，新core_started_at/core_type/profile会话重置趋势。分类统计口径不改，Mihomo仍原节点页管理策略组。新增dashboard-tests.yml和全构建browser回归，测试仅合成IPC数据；本机只tsc/Node检查，客户端/Rust/浏览器仅Actions，版本1.0.46不变。

2026-11-07 配置卡激活：storage.activate_subscription统一选择运行来源，custom选singbox:<id>且不改普通订阅池/节点；generated切回generated，混合模式离开custom时点击已启用成员只切回、不取消勾选。commands/subscription异步等待AppState::activate_subscription，后者持同一个core_transition守卫完成运行判断、候选预检、保存和restart_proxy_inner；忙碌在提交前拒绝，运行中空generated池和缺失目标内核在停核前拒绝。普通rule_apply的restart_if_running会跳过custom，不能替代显式来源切换；停止时仅保存。来源不变的普通订阅仍按原enabled标记排队重建。ConfigPage所有卡可选择，保存/切换期间防连点，成功和失败均同步真实设置，卡内部操作不冒泡；完整原文仍独立管理。新增config-activation浏览器夹具，在完整Windows构建与独立前端工作流运行；Rust/浏览器/客户端仍仅Actions。版本保持1.0.46。

2026-11-04 发布幂等：publish-windows.yml对已验证构建的每个资产先算SHA-256，再用带唯一参数的Release-ID资产查询校验digest/state；相同摘要跳过上传，不同才按确切同名ID替换。CLI上传报422但服务端摘要已匹配时接受成功，摘要缺失/不符必须失败；两个资产核对通过后才更新发布说明及构建SHA。说明走临时notes文件并trap清理。仅发布流程修改可[skip ci]，客户端标签仍指向真实验证过的构建提交，不为发布脚本改动重编客户端。

2026-11-04 协议/节点选核：AppSettings.protocol_core_defaults为协议默认，node_core_overrides按稳定节点ID保存单点覆盖，preferred_core_type记用户显式首选而非自动临时切换；原protocol_cores继续仅代表sing-box副核委托，禁止混用两种语义。ManualNodeDraft.preferredCore仅本地元数据，get_node_draft回auto或内核名；旧调用缺字段保留设置，auto显式清除，新增/编辑共用。只改偏好不得重建ProxyNode/raw或改变分享链接。手动选点与启动统一按节点覆盖→协议默认→兼容自动选择，Xray首选下HY2/TUIC/AnyTLS默认sing-box，回适配VLESS恢复首选；参数不兼容的显式覆盖须报错，不忽略TLS/混淆。Mihomo策略组、自写配置、有效副核委托与后台智能范围保持。所有新持久字段必须从宽容store_from_json读回；刷新保稳定ID偏好，删除清失效引用。Rust/真实内核/浏览器测试仅Actions，本机只Node/tsc/rustfmt；完整构建成功后覆盖v1.0.46两包，不替换当前本地客户端。

重置/权限恢复补充：reset退役文件也使用唯一recovery路径，不复用安装的previous，避免resolve撤销恢复内置版本。macOS元数据提交失败后若新dest为setuid，由restore_previous_setuid_core授权恢复旧版并重设root:admin/setuid；该异常恢复可能另需一次授权，正常升级仍复用单次授权。

更新恢复补充（2026-11-04）：已存在的previous不能因dest存在就删除，须轮换到唯一recovery文件并记录路径；resolve发现目标缺失且previous存在先恢复旧版，恢复失败不得stage bundled掩盖现场。macOS特权替换在同一次授权shell内执行失败回滚并恢复root:admin/setuid，错误须列目标及备份路径。回归包括下一次更新仍保留上次未提交旧备份。

2026-11-04 三内核更新保护：core/update.rs 统一提供按kind的安装/重置互斥、启动解析协调、Windows os32/33 每100ms有限重试（每个文件操作5s）及同目录临时文件替换。文件事务不得获取runtime/store锁；resolve_core_bin可持runtime锁等待文件事务，禁止反向取锁。download.rs 激活和版本提交失败必须处理回滚，失败同时报原始错误/回滚错误/恢复路径；dest缺失且previous存在时保护唯一恢复副本。版本文本及ZIP附带DLL/dat采用临时文件完整写入再替换，不做全依赖事务回滚。cleanup失败记warn，macOS setuid授权路径及Unix执行权限保留。core/update_tests.rs 只操作隔离临时文件，Rust/Windows共享冲突回归与客户端构建仍只在Actions运行；版本保持1.0.46，验证成功覆盖Release两包，不改当前用户代理。

2026-10-08：整合上游正式版 **1.0.46**，详见 docs/upstream-integration-1.0.46.md 与 docs/release-1.0.46.md。OpenVPN 加入 MIHOMO_UNMODELED_TYPES，与 SSR/Mieru 同为 Unknown+raw；不生成不完整的 sing-box/Xray 出站。多核表 unknown 行可钉选 Mihomo。选点与智能池通过 delegated_node_ids 使用实际 compute_sidecar_plan 的成员（含端口保留、链路排除及上限），不得仅凭协议钉选放行。Mihomo 副核原文 dialer-proxy 同步重写原始名称引用，悬空/重名/循环拒绝生成。节点分组测速复用 onTestNodes，仅更新本轮节点的不支持标记；节点列表新增独立订阅列，保留列宽最小值、横向滚动及原有交互。首页仪表字段单行、订阅名至多两行。本轮仅上游 macOS icns 变更，Windows 图标不变；本机不构建、不替换运行中客户端。

2026-09-25（1.0.45 同版本修复）：AppStore.selected_nodes_by_subscription 按配置 ID 保存最后有效节点 ID，宽容读取器 store_from_json 必须恢复该字段。activate_subscription 切走前记忆，ensure_current_node_valid 优先保留有效当前节点，再恢复已启用配置的记忆，最后首节点兜底；无节点清空。手动/智能选点与内核自动选择同步记忆，不修改自动选择模式。删除、刷新清理失效引用；内核选择异步回包不得写入已禁用配置的节点。回归覆盖往返、序列化、改名、混合模式、刷新、删除及旧数据。

2026-09-25：本轮整合上游 **1.0.45**，详见 docs/upstream-integration-1.0.45.md 与 docs/release-1.0.45.md。ProxyNode.raw 保存 Clash 原文，Mihomo 发射原文但改写内部 tag；表单编辑清除原文，改名保留原始名称用于组/代理链引用。Unknown 仅供 SSR/mieru 原文透传，不支持表单编辑。SubscriptionSource::Custom{content,kind} 替代 Singbox，旧存储兼容；运行时 RuntimeSource::Singbox 标记保持。新增 add_subscription_custom、get_subscription_raw_config、get_subscription_core_support 命令及 services/core_support.rs。原文存入 subscriptions/<id>.txt，列表 IPC 移除 raw。自定义 SOCKS-only 入站不设置 HTTP 系统代理。保留 fork 节点 ID、追加副本、编辑覆盖及原生 Mihomo 规则。以下版本记录为历史。

面向 AI agent 的项目速查文档。读完本文即可定位绝大多数代码，无需重复探索。
本分支最后核对：2026-09-25。选择性整合上游正式版至 **1.0.44**：Windows 图标采用手调 macOS 源图；窗口大小和位置按模式一起保存，冷启动/托盘重建恢复位置，显示器变化后校验标题栏可达性。当前版本和 Windows 发布标签统一为 1.0.44，详见 docs/upstream-integration-1.0.44.md 与 docs/release-1.0.44.md。保留本分支订阅去重/节点覆盖、剪贴板 clone、改名分享、规则和代理定制；下方旧版本说明为历史记录。

2026-09-24 节点页剪贴板快捷键：Ctrl/Cmd+C 对已选节点调用 `get_node_share_uri`，换行复制 v2rayN 可导入的分享 URI；任一节点不支持分享则整批不覆盖剪贴板。Ctrl/Cmd+V 经 `append_clipboard_nodes`（commands/subscription.rs → lib.rs → api.ts）向当前配置追加，不创建新配置：优先选中节点所属的唯一配置，否则当前代理节点所属配置，再否则唯一启用配置；目标不明确时拒绝。重复后端或同名节点保留独立 ID，名称追加 `-clone`、`-clone-2`。`AppStore.appended_node_ids` 持久记录本地追加节点，订阅刷新不覆盖/去重副本，删除节点/配置时清理。存储恢复同步读取本地覆盖和删除标记。只接收分享 URI / base64 URI，8MB 上限，不自动请求订阅 URL；自写配置仍只读，不自动切节点或启用配置，活动配置变更走既有防抖重建。输入框和弹窗不拦截快捷键；剪贴板凭据不输出到日志。
最后核对：2026-09-13（**Xray 传输面修正 + 真内核矩阵测试**：① h2/http 传输已被 Xray v26 配置层移除（`network:"http"` 拒载）——Xray 生成期报错跳过 + `supports_node` 列表过滤，sing-box/mihomo 原生可用；② xhttp `extra` 调优参数接入：分享链 base64url `extra=`（裸 JSON 亦收）与 clash `xhttp-opts.extra` 解析入 `Transport::Xhttp.extra`，原样嵌入 `xhttpSettings.extra`，非法 JSON 丢弃防整配置拒载（v2rayN 对齐，edgetunnel xhttp 场景）；③ 新增真内核 live 验证 `live_share_link_pipeline_validates`（真实分享链接全管线）与 `live_all_protocol_matrix_validates`（全协议×传输×TLS 矩阵 + Valid/GenReject/CoreReject 预期表），见 §8。**智能切换二次重构**：`smart_switch.rs` 新增出口巡检（每 tick 经内核 URL 探测当前出口、快慢双档复核防抖，死出口不依赖用户流量即可发现）+ 恢复扫描（死出口绕过 dwell/cooldown：ping 分批排序 → top3 经内核 delay API 实测验证 → 取最低验证延迟者热切；ping/verify 失败递增弹出 30s→30min），URL 延迟为唯一对比口径、绝不凭 ping 上位，见 §5.1。此前 2026-09-12：**MASQUE 接入 + 三核多副进程**：新增 `Protocol::Masque`（mihomo 独占，usque 式 ECDSA 密钥对；mihomo 主内核原生可用），副进程机制从单一 Xray 泛化为 **Xray + mihomo 双副进程**（`SidecarPlan` 条目带 kind、单一连续端口空间、看门狗按副进程独立跟踪），masque 节点在 sing-box 主核下钉选到 mihomo 副进程经 loopback socks 委托，见 §5.4/§5.6/§9.20。窗口两模式开放自由放大：pro ≥960×720 / simple ≥320×480 无上限，经 `useViewportScale` 等比缩放，尺寸按模式持久化，见 §4/§9.6。此前 v1.0.9，三内核：sing-box / Xray / mihomo；新增首页「网络探测」卡=延迟+出口 IP 竞速探测，见 §5.6/§5.8/§6.3。内核意外退出修复：watchdog 真重启 + `core-status-changed` 事件 + 启动就绪须实测 mixed 端口拨号，见 §5.1/§5.6/§6.2。智能切换被动检测 2026-09 重构：失败判定=≤3s 快死或 ≤15s 零字节（拨号超时带），mihomo 增设内核日志流 `/logs` WS 监听（§5.1 `log_listener.rs`）；同批性能改造=快照流三档变速（需求心跳+TUN 退避）与 passive stats 单趟化，见 §5.1。CI 与本地打包脚本默认改为三内核四平台全打包，Linux 补齐 xray/mihomo 基础设施，mihomo geodata 改为固定快照机制，sing-box 版本号三处统一为 v1.13.18，见 §9.19；mihomo 的 amd64 发行包改用 `-compatible`（GOAMD64=v1）变体，修复 Intel 版应用在 Rosetta 2 / 老 Intel CPU 上安装 mihomo 即 fatal 的问题，见 §9.17⑦。远程加密 DNS 开放用户自定义：`DnsSettings.remote_dns` 非空即整体替换内置池，三生成器+诊断统一走 `effective_remote_pool()`，见 §18①。规则集「指定」支持多选节点池：`RuleSet.node_ids`（2+ 勾选=整组显式池，与 Filter 池同 tag `smart-<集id>`、同生成/维护路径，勾 1 个仍走存量单钉 `node_id`），见 §5.3/§5.4/§5.5）。

## 0. 阅读与维护规则（必读）

2026-10-23 订阅完整刷新：delete_node 仅删除当前存储节点，不新增 deleted_node_ids；此字段保留旧存储兼容读取，upsert_subscription 在成功获取/解析后按当前配置 ID 前缀清除旧标记，不再用其过滤源节点或跳过 ID 匹配。其他配置的旧标记待其自身刷新再清除，不全局清空。保留手动追加、订阅顺序、三方编辑合并、选中状态和跨配置 tag 唯一；手动追加节点删除后不因刷新恢复。persist_import 返回最终 SubscriptionView.node_count，与卡片及实际存储一致。ConfigPage 普通订阅格式标签动态显示 Clash YAML/sing-box JSON/URI/Base64 URI，自写配置仍显示目标内核，支持报告仍列真实内核；默认订阅 UA 不随主核切换。Rust/Node 回归覆盖旧标记、39+1=40、salted ID、编辑与配置隔离；本机不构建客户端、不改活动数据，Actions 验证后继续覆盖 v1.0.46 Release。

2026-10-23 分类流量：traffic_stats.rs 提供会话内TrafficAccounting，ProxyStatus.traffic_breakdown含source(outbound/connections/unavailable)、proxy/direct/unclassified四项速度/累计桶。XrayMetrics.traffic_snapshot一次读所有outbound，同时给原总量和分类；conn_journal→state保持会话校验并调用Runtime.apply_metrics_snapshot。生成配置node-*代理、direct直连，其余辅助未知不猜；TLS分片保留原核心总量口径，不叠加副核。Clash快照仅对实际路径和已观察增量分类，每方向以本帧核心总增量为预算，不一致帧留未知，缺失短连接/路径/超限保留未分类；跟踪上限16384，连接历史裁剪与累计无关。custom类型映射不可信，sourceunavailable不按tag猜。新start清除traffic_prev及分类账本，停止/异常退出显示速度0，禁止改路由/采样轮询频率为统计补漏。TrafficStatsCard与trafficStats.ts替代Dashboard旧合计卡，代理/直连/合计同时可见、未知非零追加行、无分类显示—；Node及CI浏览器回归覆盖窄卡与zoom，Rust只在Actions测试。版本仍1.0.46，先成功验证后覆盖Release两包，不替换本地运行客户端。

二维码交互可单独调度 qr-import-tests.yml 在 Windows runner 运行类型/像素与真实组件浏览器回归，不构建客户端；正式发布仍以完整 build-windows.yml 成功为准。失败日志只输出模拟夹具状态，禁止记录真实扫码图像和订阅凭据。

分类流量UI可调度traffic-stats-tests.yml进行Node/类型/浏览器隔离验证；它和完整Windows构建均调用test-traffic-stats-browser.mjs，使用模拟计数，不读取或变更用户代理。

2026-10-20 二维码导入与UUID生成：保留已有协议/订阅导入界面，不增加重复的协议菜单。ConfigPage 的 QrImportButton 提供屏幕扫描Ctrl+S及图片扫描；qrImport.ts只识别节点链接/HTTP订阅/一键订阅并预填AddConfigModal，显式确认后才导入，不打开或自动请求二维码地址。commands/qr.rs注册capture_qr_screen/read_qr_image；Windows GDI截取虚拟桌面，临时隐藏窗口后RAII恢复，PNG仅内存传递，不落盘/日志/剪贴板；非Windows明确提示用图片。图片16MB、32MP上限，jsQR在可终止Worker做反色/缩放/重叠分块扫描，30s超时，无远程识别服务；禁止输入框/弹窗/重复快捷键误触。NodeDraftFields对VLESS/VMess/TUIC提供显式生成UUID v4，nodeUuid.ts仅Web Crypto，按键不提交表单且禁用态同步。Node单测、隔离浏览器和CI-only真实桌面捕获回归纳入Windows Actions；本机不构建、不扫描用户屏幕、不替换运行客户端。版本继续1.0.46。

2026-10-18 Xray 模式跨内核测速：commands/latency.rs 同时读取 tls_fragment_xray/tls_fragment_singbox/udp_tls_compat，仅读取 inspect_core_bin，不下载/切换主核。services/xray_latency.rs 先对节点副本调用 apply_udp_node_compatibility；TUIC/AnyTLS、HY2 obfs及需要 insecure 的普通TLS节点委托 sing-box，其余支持完整参数的节点用 Xray。config/builder.rs::build_singbox_probe_config 复用单节点生成器，无 direct兜底/主路由/控制器/TUN，认证loopback HTTP，stdin配置。两核共用一轮/并发4/双HTTP探测及子进程回收；stderr固定块排空，仅保留TLS/配置/超时分类，不输出原始凭据日志。StoredNode/ListedNode/NodeLatencyChange 增加可选 latency_error；TCP保护clash_api及*_http结果（成功失败），编辑/刷新保持metadata一致。专业/简洁显示安全错误类型；scripts前端回归和services/xray_latency_live_tests.rs真实HY2/TUIC/AnyTLS测试仅Actions运行。版本仍1.0.46，先验证后覆盖Release，不更新本地运行客户端。

Xray HTTP 认证兼容补充：ureq2.12 的 CONNECT 使用小写 basic，Xray v26.3.27 parseBasicAuth 仅接受 Basic，独立测速改用 reqwest async 客户端并显式 no_proxy+本机认证代理。probe_one 仅在 spawn_blocking/同步测试执行，私有 current-thread Tokio runtime 在该阻塞线程创建/销毁，不在 async worker 嵌套 runtime；Clash API 原 ureq 路径不变。CI-only xray-probe-diagnostic.yml 用模拟参数隔离检查 stdin/认证，真实端到端测试断言不得放宽。Rust 编译缓存允许失败时保存，避免一次测试失败导致依赖重复全编译；不复用失败包发布。

测速复查补充：两核 stdout/stderr 都以固定大小块排空并仅存错误分类；保留最新失败或第二次成功，第一次成功可兜底。重测只显示spinner，旧结果完整保留至新结果被接受，批次失败/可达性回退不会清空旧真延迟。前端与store对legacy QUIC Ping/停核unsupported提示执行同一降级保护，真正的节点参数unsupported结果仍可替换旧值。

2026-10-16 Xray 真实延迟：services/xray_latency.rs 复用 build_xray_sidecar_config 单节点出站，临时入站替换为 loopback HTTP + 每进程认证。配置通过 stdin: 传入、无临时凭据文件、无 active 配置/系统代理/TUN/主核状态更改。全局一轮、spawn_blocking 并发4、启动5s、每请求500–15000ms，双探测优先第二次且只接受2xx；不回退 TCP/direct，不跟随重定向。ProbeChild Drop kill/wait/join feeder，Windows job绑定失败即终止；只终止自己创建的PID，不做外部端口回收。命令 test_nodes_latency 对 generated+core=xray 走新服务，缺内核明确报错，custom 保留旧路径。存储和前端接受 xray_http，TCP不得覆盖其真延迟；专业/简洁恢复单点/分组/批量按钮。CI 新增 Xray 本地SOCKS模拟上游实际HTTP成功/失败与回收测试，浏览器验证主代理运行/停止的入口；本机仅 tsc、rustfmt、Node单测，不本机启动测试内核/构建。历史“Xray只能Ping”说明不再适用。

2026-10-14 Mihomo 节点管理选点联动：useMihomoNodeSelection 在页面可见时读取真实组 now，mihomoNodeSelections 只按 config::outbound_tag 契约匹配节点（不按显示名），解析嵌套组并拒绝循环、悬空、无效 now 及歧义 tag。专业列表/卡片与简洁节点页显示选中组来源，可多节点同时被不同组选中；不用 legacy current_node_id，不改变 selectedIds/存储/路由。停止、direct、读取失败清空高亮，epoch 拒绝生命周期变化前迟到回包。浏览器 CI 覆盖双模式、自动组选点、停止/模式及迟到回包，Node 单测覆盖解析边界。本机仅 tsc/Node 单测，客户端构建及浏览器测试仍走 Actions。

2026-10-14（1.0.46 Mihomo 交互/模板）：节点页（专业及简洁）默认策略组，节点管理标签保留 CRUD/测速/分享，禁用直选；概览仅导航到节点页。复用 useNodeDragSort 的 groupName 属性拖动卡片，后台 reorder_mihomo_groups 只写展示顺序，不改路由、不重启。AppStore 增加 mihomo_group_order、mihomo_template（MihomoTemplate: url/ini/override_yaml）、mihomo_template_subscriptions，宽容读取器显式恢复，默认空 membership 保留旧配置，upsert 新增普通配置时标记、刷新不改标记、删除清理。新配置以 encode_template 私有元数据传入现有 BuildOptions.mihomo_configs，config/mihomo_template.rs 在真实支持节点过滤后编译 INI；不使用原订阅规则，节点 raw/编辑仍由既有路径保留。首次混用模板的启用集合统一采用模板。subconverter 选择/url-test/fallback/load-balance、引用、正则、间隔/超时/容差、classical HTTP text providers 及内联规则受限编译，拒绝循环、悬空及重复 FINAL。自定义 FINAL 保留目标、不走存量 source_rules 的主组兜底改写。基础 DNS 采用显式完整覆写，可设 fallback（用户明确要求，优先于旧默认不写 fallback 约定）；海外 DoH #proxy 随 rule/global/direct 模式转换。mixed2080 仍应用管理，不导入7890/7891；控制器/认证/TUN/模式不能被基础 YAML 覆盖。默认 LAN true 与 DNS0.0.0.0:7874 是用户提供的显式模板，界面及 README 说明优先级与本地监听选项。commands/mihomo_profile.rs get/save/fetch/reorder 经 lib.rs/api.ts 注册；保存请求既有防抖重启，fetch 有超时/大小限制、只返回候选不自动保存。用户模板下关闭应用侧 auto_select，选择由原生策略组处理；手动顺序在 API 回包按持久字段排序，proxy/auto 标签展示使用模板真实名称。resources/mihomo/*.ini|yaml 作为 include_str 源快照，不含凭据。CI 新增真实节点页策略组浏览器测试、Rust 模板/存储回归和 Mihomo rule/global/direct 配置 -t 校验；本机不构建客户端。

2026-10-14（1.0.46 同版本）：加入独立 Protocol::Sudoku/ProtocolConfig::Sudoku{settings}。domain/sudoku.rs 为 Mihomo 参数模型；subscription/sudoku.rs 独立实现官方 Base64URL JSON 短链（h/p/k/a/e/x/t/ts/hd/hm/ht/hh/hx/hy），URI/Base64/Clash YAML 导入、编辑及分享接入。分享 JSON 扩展 n/padding_min/padding_max/u/multiplex 保留本地名称与参数，官方接收端忽略这些扩展（填充采用其默认）。官方 URI 的缺省值与 Mihomo YAML 不同，不能混用：URI 缺 AEAD=none、纯下行=!x、填充=5/15；YAML 默认 AEAD=chacha20-poly1305、纯下行=true、填充=10/30。旧扁平 HTTPMask 字段归一为嵌套对象。ManualNodeDraft.sudoku_options_json（前端 sudokuOptionsJson）编辑可选协议参数 JSON，key 由 password 字段承载，错误不输出凭据。Mihomo 主核/副核发射原文或建模参数；sing-box 无原生出站，按多核 SudoKu→Mihomo 钉选委托，Xray 不支持且不可把 finalmask Sudoku 当作同一协议。列表保留可见以便配置委托，能力报告明确主核不原生支持。CI 新增真实 Mihomo -t 验证导入原文与编辑后主/副配置；README 与发布说明同步。所有客户端/Rust 构建仍只在 Actions。

SudoKu 手动选点补充：manual_node_fallback 对 sing-box/Xray 返回 Mihomo，state 先检查实际 delegated_node_ids，已有效委托则抑制主核切换；切主核后 enforce_multi_core_scope，日志不再限定 Xray。不用于后台自动选点，安装内核仍走现有按需下载入口。

2026-10-12：移除 sing-box 生成器中固定私人反代域名的路由、urltest 出站和周期健康检查；所有反代地址按用户规则和 route.final 分流，不自动注入旧域名别名。普通 Direct/Proxy 策略不承诺直连失败自动回退。README 同步至 1.0.46，说明订阅刷新、手动节点、字段覆盖与快捷键。不得重新引入私人地址特例或把主页 URL 探测等同于 API 可用性。

2026-10-10 **1.0.46 同版本修复**：订阅刷新只替换该配置的订阅节点，按新订阅原顺序重建该配置排序，本地追加节点置于其后且参数不变；其他配置的相对排序不变。手动拖拽仍可用，但下次订阅刷新恢复订阅顺序。匹配优先旧 ID/后端实例，同配置、同协议/source 的唯一原始名称可匹配服务端地址/端口/凭据轮换；两侧重名不猜测，手动 clone 不参与订阅源匹配。`node_override_bases` 保存首次本地编辑前的节点，刷新用三方字段合并，只保留实际手改字段；未编辑字段与原文随订阅更新，显式清除 raw 继续保持清除，协议/传输变体不混拼。新字段由宽容读取器显式恢复并随单节点/配置删除清理；旧覆盖没有 baseline 时保守保留完整编辑，不伪造差异。节点页 Delete 复用确认后的批量删除，输入/弹窗/只读配置/修饰键/长按均不触发，确认前加防重入。新增 Rust 刷新、Node 快捷键及真实 NodesPage 隔离浏览器夹具回归；客户端构建仍仅 Actions。用户授权先验证成功，再移动 v1.0.46 标签并覆盖 Release 两包，不自动替换当前客户端。

2026-09-24 分享链接 URI 编码：fragment 和 userinfo 不能直接使用表单编码的 `+` 表示空格；`share_component` 输出 `%20`，原有加号为 `%2B`，查询参数仍使用表单编码器。CI 名称往返测试曾捕获此错误，保留空格/加号/中文/特殊字符及凭据往返测试，不放宽名称一致性断言。

2026-09-24 节点名称一致性：新改名只写入按配置 ID + 节点 ID 隔离的 `node_overrides`，不再生成跨配置共享的后端名称别名；旧别名兼容读取。`store_from_json` 读取覆盖记录后恢复节点有效内容，列表、编辑器、内核生成与 `get_node_share_uri` 使用同一名称。分享链接普通协议使用编码后的 fragment，VMess 使用 base64 JSON 的 `ps`；二维码直接编码同一链接。配置切换不修改节点名，新增切换/持久化/刷新/分享往返及同后端跨配置隔离测试。

2026-09-24 当前版本更新为 **1.0.43**（下方旧版本条目是历史记录）。同步 package.json、Cargo.toml、Cargo.lock 应用条目、check-fixed-version.ps1 以及两个 Windows 工作流；发布说明为 docs/release-1.0.43.md。本分支发布验证范围仍为 Windows x64 安装包和便携包，默认只内置 sing-box。TLS 分片默认关闭，sing-box 在生成 TLS 出站时设置 `tls.fragment`，Xray 主核及副核通过 freedom `fragment-out` 与 `dialerProxy` 接线；Mihomo 无对应开关。TUN 副核进程优先直连，节点 IP 字面量兜底规则可能同时影响访问相同 IP 的其他应用，改动前须审查此权衡。

1.0.33–37 整合记录见 docs/upstream-integration-1.0.37.md；1.0.38–40 见 docs/upstream-integration-1.0.40.md。规则侧栏使用 useRulesSidebarHeight 限制实际可视高度，工具栏固定、内部 .ruleset-scroll 独立滚动；useRulesSidebarHeight 只能在布局/窗口视口变化时测量，禁止监听 `.main` scroll（sticky top 变化会让外层总高度反馈增长）。useIsolatedScroll 必须消费左栏内的滚轮、触摸与键盘翻页，连到边界也不能把事件交给 `.main`。useRulesetDragSort 自动滚动该内部容器，预览和 FLIP 必须处理根 zoom。RulesetMenu 通过 portal 避免侧栏裁切菜单，滚动/缩放关闭菜单。不要改回 overflow:visible 或只有外层页面滚动。
XHTTP extra/mode 在 URI 分享和 ManualNodeDraft 编辑往返中必须保留；原生 Mihomo 订阅规则优先、预发布内核检查、UWP、DNS/IPv4 和节点交互保留。内核最新版本查询仅由按钮触发，会话快照包含稳定版和预发布版字段。
Windows CI 缓存固定版本内核并退避重试下载；不缓存滚动更新的规则集，不依赖本仓库不存在的 Mihomo geodata 快照。Rust/客户端构建与浏览器侧栏测试在 Actions 执行，禁止本机客户端构建。

本轮整合上游31–32：MASQUE 和 Xray/Mihomo 双副内核、窗口放大及分模式记忆、原生注册表/剪贴板、新图标；Windows 剪贴板使用消息专用隐藏窗口作为所有者，不能把 OpenClipboard 的句柄改回空值。节点拖拽预览坐标必须除以根 zoom，窗口缩放时取消在途拖拽。保留分支原生订阅策略、节点交互、UWP、DNS 和失败回滚。新版模块说明优先于下方历史 Xray 单副内核说明。

2026-09-12 节点排序：`useNodeDragSort` 使用指针事件、5px 阈值、Esc/失焦取消、边缘自动滚动，保留虚拟列表。
`reorder_nodes` 仅保存 `AppStore.node_order`，不重启内核、不改节点/订阅原文；列表、分页和测速 ID 顺序共用 ordered_nodes。
手动拖动切回默认排序；组内移动不改变分类，跨组需默认平铺；自写配置仍只读。
过滤列表按可见节点槽位合并，隐藏节点不丢失；此历史版本刷新保留手动排序的行为已由 2026-10-10 同版本修复调整为按订阅原顺序刷新（其他配置顺序与手动追加节点保留）。

2026-09-12：所有确认操作统一 `await confirmAction(...)`（`src/confirmAction.ts`）。
禁止使用全局/window.confirm：dialog 2.7.2 注入的 shim 调用未注册 confirm 命令，且返回 Promise。
公共 confirm API 走已授权 message 命令；失败视为取消，同一时间只允许一个确认弹窗。
回归脚本 `node --test scripts/test-confirm-action.mjs` 检查等待、取消、异常及全库调用点，并在 Windows CI 执行。

2026-09-11 历史补齐：以 `docs/upstream-integration-audit.md` 为追踪记录。
代理链页面采用上游 xyflow 画布，样式独立在 `src/pages/ChainPage.css`。
Xray 非默认 DNS 池仅作分类；Mihomo 不生成跨池 fallback；旧 leak_protect 字段仅供存储兼容，界面移除开关。
三个生成器的国内解析地址统一使用 domain/dns.rs 常量；保留 sing-box 的 IPv4/direct_resolver 和 Mihomo 订阅原生策略组。
应用仍为 1.0.28；发布更新需记录构建提交。macOS 授权及脚本修复未经本机实机运行验证。

发布入口：`.github/workflows/publish-windows.yml` 可复用成功的 Windows 构建，不重复编译。
手动输入构建任务编号及现有标签；流程核对任务成功、仓库来源、构建工作流路径和标签提交一致后，下载对应 SHA 的两份产物并更新 Release。
发布说明记录真实构建 SHA 和验证任务。仅修改该发布流程时可使用 [skip ci] 避免触发客户端重编译。用户明确要求同版本覆盖时，先完成新提交的 Windows 构建验证，再强制将同名标签移动到该提交并用验证产物 `--clobber` 替换 Release 两个资产；不得把未验证的包上传到既有 Release。

2026-09-11：继续整合上游至 v1.0.28 的订阅自定义 User-Agent、跨页内核下载进度与安装时间、远程 DoH 配置和节点详情。移除 Dashboard 系统代理绕过检测横幅与其后台采样命令；正常 TUN 控制、UWP 回环入口保留。应用及发布版本按用户要求同步到 1.0.28。
- `coreDownload.ts` 和 `components/CoreDownloadToast.tsx` 保存跨页下载状态。
- `components/NodeDetailModal.tsx` 从现有节点右键菜单进入详情。
- `DnsSettings.remote_dns` 为可选远程 HTTPS DNS 列表；空列表使用默认池。


2026-09-08 分支整合上游 v1.0.23 功能，当时应用版本为 1.0.21：
- Windows 设置 → 端口提供“解除 UWP 回环限制”：经现有 UAC 提权链调用系统 `CheckNetIsolation.exe`，为当前用户已安装的 AppContainer 包追加 `LoopbackExempt`；操作幂等、只追加、不改系统代理、不清空既有豁免。
- `AppStore.favorite_nodes` 持久化收藏；`toggle_favorite_node` 经 `commands/config.rs`、`lib.rs`、`api.ts` 注册。删除节点/订阅、刷新订阅后清理失效收藏。
- `ProxyNode` 新标识按后端身份计算；`upsert_subscription` 优先保留旧节点 ID，兼容手选、规则引用、本地覆盖；多订阅重复后端分配独立 ID。旧删除标记仅兼容读取，成功刷新对应配置时按前缀清理，不再参与节点过滤。
- 节点页收藏筛选、右键收藏/单点测速并入原有编辑/删除/分享菜单，卡片角落菜单复用 portal；去除整行单点测速开关，圆点切节点、延迟按钮测速。收藏筛选下批量测速和 Ctrl+A 仅操作可见节点。
- `customNodes.sortNodes` 支持流式测速实时排序；保持 64px 行高及概览信息卡片在策略组上方。

**对 agent 的要求**：在本仓库做任何改动前，先通读本文档——尤其是「§1 快速上手」、§7 修改场景速查表、§9 约定与坑。不要凭猜测探索全库。

**文档同步规则**：项目发生重大变动时，**必须与代码同一次提交同步更新本文档**，包括但不限于：

| 变动类型 | 需更新的章节 |
|---|---|
| 新增 / 删除 / 移动模块或源文件 | §3 目录速览、§5/§6 对应模块详解 |
| 新增 / 改名 command 或 Tauri 事件 | §5.1（注册表）、§5.8、§6.2 |
| 数据模型 / 存储结构 / 磁盘布局变化 | §5.2、§5.3 |
| 配置生成或内核管理方式变化 | §5.4、§5.5 |
| 构建 / 打包 / 测试流程变化 | §1 快速上手、§8 |
| 新的平台分支、新的坑 | §9 |

小改动（文案、bugfix、样式微调）不强制更新；文中行数标注允许过时，以「文件存在性与职责描述」为准，发现明显过时顺手修正并更新文首「最后核对」日期。

## 1. 快速上手：环境 · 编译 · 测试 · 打包

### 环境要求

- **Node + pnpm**（registry 已锁定 npmmirror，见 `.npmrc`；依赖只能用 pnpm 装）
- **Rust stable**：Windows 需 MSVC 工具链（build 脚本用 vswhere 检测）；macOS 需 Xcode CLT
- 平台限制：DMG 只能在 macOS 打，Windows 安装包只能在 Windows 打；Apple Silicon 可交叉编 Intel（脚本自动 `rustup target add x86_64-apple-darwin`）

### 开发调试

```bash
pnpm install        # 安装前端依赖
pnpm tauri dev      # 一键启动 Rust 后端 + WebView（Vite 端口 1420 strictPort）
```

- 前端改动走 HMR；Rust 改动自动重编并重启应用
- **不要用 `pnpm dev` 调 UI**——只起 Vite 没有后端，所有 `invoke` 会失败；UI 调试也用 `pnpm tauri dev`
- 首次 dev 缺 sing-box 内核 / 内置规则集会**自动联网下载**；离线环境先跑下面的「资源预取」
- 深链调试： schemes 为 `clash://` `sing-box://` `singbox://`（Windows/Linux dev 下启动时自动注册）

### 检查与测试

```bash
pnpm build                                        # 前端：tsc 严格类型检查 + vite 产物（提交前必过）
cd src-tauri && cargo check                       # Rust 快速检查
cd src-tauri && cargo test                        # Rust 全部测试（含散落 #[cfg(test)] 单测）
cd src-tauri && cargo test --test parse_subscription          # 只跑订阅解析集成测试
cd src-tauri && cargo test --test download_core_live -- --ignored  # 真网下载 live 测试（慢，慎跑）
cd src-tauri && cargo fmt / cargo clippy          # 标准 Rust 工具链
```

- 前端**没有** ESLint/Prettier 配置，质量门槛 = `tsc` strict + `pnpm build`
- 测试 fixtures 在 `src-tauri/tests/fixtures/`（clash yaml ×2、singbox json ×1）

### 打包发布

```bash
# macOS DMG（产物: src-tauri/target/<aarch64|x86_64>-apple-darwin/release/bundle/dmg/）
./scripts/build-dmg.sh                        # 按本机架构，仅 sing-box 内核（默认）
./scripts/build-dmg.sh --arch arm64
./scripts/build-dmg.sh --arch intel           # 交叉编译；等价 build-dmg-intel.sh
./scripts/build-dmg.sh --all-cores            # 额外打包 Xray + mihomo（缺失自动 fetch）

# Windows（产物: src-tauri/target/release/bundle/nsis/、.../msi/ 或 .../portable/）
pwsh scripts/build-windows.ps1                        # NSIS 安装包，仅 sing-box（默认）
pwsh scripts/build-windows.ps1 -Bundle msi            # MSI
pwsh scripts/build-windows.ps1 -Bundle portable       # 便携版 zip；解压即用，数据留在目录内
pwsh scripts/build-windows.ps1 -AllCores              # 额外打包 Xray + mihomo（缺失自动 fetch）

打包默认只含 sing-box 内核（经 `tauri.singbox-<平台>.conf.json` overlay 瘦身 resources，
否则缺失文件会让 bundler 失败）；`--all-cores`/`-AllCores` 才把 Xray+mihomo（含 geodata）
打进安装包，缺失时自动调 fetch 脚本。三入口切内核 UI 不受影响——未打包的内核可经设置页下载。
```

打包脚本会自动拉取对应平台的官方 sing-box 并打进安装包，无需手动准备。

### 资源预取（可选，离线/加速用）

```bash
scripts/fetch-bundled-core-darwin-arm64.sh        # macOS arm64 sing-box（默认 v1.13.18）
scripts/fetch-bundled-core-darwin-amd64.sh        # macOS Intel
pwsh scripts/fetch-bundled-core-windows-amd64.ps1 # Windows sing-box v1.13.15 + libcronet.dll，支持 -Proxy
scripts/fetch-bundled-xray-darwin-arm64.sh        # macOS arm64 Xray（默认 v26.3.27）+ geosite/geoip.dat
scripts/fetch-bundled-xray-darwin-amd64.sh        # macOS Intel Xray
pwsh scripts/fetch-bundled-xray-windows-amd64.ps1 # Windows Xray + geodata + wintun.dll（TUN 用），支持 -Proxy
scripts/fetch-bundled-mihomo-darwin-arm64.sh       # macOS arm64 mihomo（默认 v1.19.30）+ mihomo-geodata/（mmdb+GeoSite.dat）
scripts/fetch-bundled-mihomo-darwin-amd64.sh       # macOS Intel mihomo
pwsh scripts/fetch-bundled-mihomo-windows-amd64.ps1 # Windows mihomo + mihomo-geodata/（wintun.dll 与 Xray 共用），支持 -Proxy
scripts/fetch-bundled-rule-sets.sh                # 3 条内置 .srs 规则集（校验 SRS 魔数，--force 重下）
scripts/memory-profile/                           # WebView2 内存剖析（CDP 堆采样 + 进程树 RSS，见其 README 与 docs/webview2-memory-optimization-plan.md）
```

- 这些二进制**不入 git**（`.gitignore` 排除 `resources/bin/**/sing-box*`、`xray*`、`mihomo*`、`*.dat`、`wintun.dll`、`mihomo-geodata/`、`libcronet.*`、`resources/rule-sets/*.srs`），本地缺失属正常
- 图标再生成：`python scripts/generate-icons.py`（依赖 Pillow，产出应用图标 + 8 种托盘图标；应用图标不再程序绘制，而是重采样源图 `assets/icon/ic_launcher-web.png`（512px 笑脸砖；该目录其余文件为 Interstellar 安卓素材、.gitignore 排除），icns 为纯 Python 写入、无需 macOS iconutil，Windows 上也能全量再生成）
- 接管模式托盘变体（**已回退，未接线**）：`python scripts/generate-tray-variants.py`（依赖 Pillow；从各 `<style>-on.png` 生成 `<style>-sys.png`（系统代理）/`<style>-tun.png`（TUN）共 16 张，现效果=图标本体换色：彩色像素色相替换为状态色、保留明度与透明度，黑色部分不动；历史迭代过堆叠错位阴影、柔和 elevation 投影两版均被否）。**2026-09 实测接线后回退**——托盘实际观感不理想，TUN/系统代理态仍显示默认 `-on` 图标；脚本与 16 张图保留备用（未被代码引用），重接时把 `tray_png` 恢复三元组签名即可。色值源自 `src/theme/accents.ts` 的 day 深色档：sys=天蓝 #2E86C8、tun=香芋 #8E5BB8；支持 `--preview`、`--only sys|tun`、`--sys-color/--tun-color`

## 2. 项目是什么

**Satelite**（`com.satelite.proxy`）— 轻量级桌面代理客户端，Tauri 2 桌面应用，支持**三内核**。

- **内核**：sing-box（默认）、Xray 与 mihomo（`settings.core_type` 全局切换），均作为 bundled resource 随应用分发（**不是** Tauri sidecar；由应用代码解压/下载/拉起）。Xray 另需 geosite.dat/geoip.dat（v2ray 格式），Windows TUN 需 wintun.dll；mihomo（标准 Clash Meta）自带 Clash REST API，另需 `<data>/mihomo/` 下的 Country.mmdb + GeoSite.dat（MetaCubeX mrs 格式，**与 Xray 的同名 dat 不通用、注意 GeoSite.dat 大小写**）；Windows TUN 用 `bin/wintun.dll`（与 Xray 共用）
- **后端**：Rust（`src-tauri/`），负责订阅解析、三内核配置生成、内核生命周期、系统代理、托盘、规则/DNS/连接数据
- **前端**：React 19 + TS + Vite（`src/`），玻璃拟态 UI，无路由库、无状态管理库、无 CSS 框架
- **平台**：macOS (arm64/amd64) + Windows x64 + Linux (amd64, AppImage)
- **包管理**：pnpm；前端端口 1420（strictPort）
- 语言：UI 中英双语（zh 默认）；代码注释中英混合

## 3. 目录速览

```
satelite-proxy/
├── src/                     # React 前端（~26.5k 行）
│   ├── api.ts               # ★ 前后端唯一桥：全部 invoke 封装（726 行）
│   ├── types.ts             # ★ 前端共享类型（与 Rust domain 对应，538 行）
│   ├── App.tsx              # Provider 栈 + ProShell/SimpleShell 切换
│   ├── pages/               # 专业模式页面（含代理链 / DNS 诊断）
│   ├── ui/simple/           # 简洁模式 UI（独立 shell + 4 页）
│   ├── components/          # 玻璃设计系统 + 3D 首页 + 弹窗表单
│   ├── hooks/               # useVirtualRange / useVisibleInterval / 拖拽排序 / 嵌套滚动隔离等
│   ├── qrImport.ts          # 扫码内容分类、快捷键边界，只预填既有导入表单
│   ├── qrDecode.ts          # jsQR 图像金字塔/分块识别，由 qrDecode.worker.ts 隔离执行
│   ├── nodeUuid.ts          # Web Crypto UUID v4，供现有节点表单显式生成
│   ├── i18n/                # zh/en 扁平文案表（TS 强制双语言键一致）
│   ├── theme/               # aerospace 深色 / day 浅色 + 6 主题色
│   └── App.css              # ★ 全部样式单文件（~7.6k 行，按 /* —— 段落 —— */ 分节）
├── src-tauri/               # Rust 后端（~36k 行）
│   ├── src/lib.rs           # ★ 入口：setup 流程 + 全部 command 注册
│   ├── src/commands/        # Tauri command 分层（含 chain.rs 代理链）
│   ├── src/domain/          # ★ 核心数据模型（node/rule/dns/chain/settings/subscription）
│   ├── src/state.rs         # AppState：全局状态中枢（1321 行）
│   ├── src/storage/store.rs # AppStore 持久化（JSON，含备份/迁移，2666 行）
│   ├── src/config/          # 配置生成：builder.rs（sing-box）+ xray.rs（Xray）+ mihomo.rs（mihomo/Clash YAML）+ dns_build/write/…
│   ├── src/core/            # 内核进程管理：kind.rs（CoreKind 三内核描述）、manager/download/assets/paths/提权/Job Object
│   │   ├── update.rs        # 安装/重置/解析协调、有限共享冲突重试与原子文件替换
│   │   └── update_tests.rs  # 三内核文件锁、元数据与失败回滚回归（Actions）
│   ├── src/runtime.rs       # 编排：config→core→system proxy（~1600 行，含 Xray/mihomo 分支）
│   ├── src/traffic_stats.rs # 会话流量分类/对账，真实出站或保守连接采样，未分类独立保留
│   ├── src/core_selection.rs # 协议默认/节点覆盖、参数兼容、首选记忆及停核前预检
│   ├── src/uwp_loopback.rs  # Windows UWP/AppContainer 回环豁免（CheckNetIsolation + UAC helper）
│   ├── src/api/clash_api.rs # Clash API 客户端（ureq + tungstenite）
│   ├── src/api/xray_metrics.rs # Xray metrics 客户端（/debug/vars 轮询）
│   ├── src/subscription/    # 订阅解析（clash/singbox/uri/manual）
│   ├── src/proxy/           # 系统代理（windows.rs / macos.rs / stub.rs）
│   ├── src/tray.rs          # 托盘
│   └── tauri.conf.json      # 主配置 + windows/macos-intel 覆盖
├── scripts/                 # 构建脚本（拉双内核/规则集、DMG、NSIS/MSI、图标生成）
└── src-tauri/tests/         # 集成测试（订阅解析 fixtures + live 下载测试）
```

## 4. 架构与数据流

```
React UI ──invoke()──▶ commands/* ──▶ AppState ──▶ storage(磁盘 JSON store)
                          │              │
                          │              ├─▶ config/builder.rs (sing-box) / config/xray.rs (Xray) / config/mihomo.rs (mihomo)
                          │              │      按 settings.core_type 生成 ─▶ <data>/config/active.json（JSON 系两内核共用）或 active.yaml（mihomo）
                          │              ├─▶ core/* 拉起内核进程（sing-box/xray: run -c active.json；mihomo: -f active.yaml -d <data>/mihomo）
                          │              └─▶ proxy/* 设置系统代理 (Win registry / macOS networksetup)
                          ▼
       sing-box 模式: api/clash_api.rs ◀──(HTTP/WS, ureq)── clash_api（连接快照/流量/延迟/选节点）
       mihomo 模式:   api/clash_api.rs ◀──(HTTP, ureq)── Clash REST API（同 sing-box 全量复用：热切/连接/测速/智能切换）
       Xray 模式:    api/xray_metrics.rs ◀──(HTTP, ureq)── metrics /debug/vars（仅流量总量；无逐连接/选节点 API，切节点=重启）
                          │
                          ▼
              conn_journal / state 缓存 ──invoke 轮询──▶ React UI
```

关键事实：

- **三内核**：`settings.core_type`（`singbox` 默认 | `xray` | `mihomo`）决定配置生成器与二进制；三套生成器共享 domain 模型、互不依赖（v2rayN 同款模式）。Xray 模式下切节点/切规则 = 重写配置重启进程、连接三页面无数据（前端显示占位提示）；mihomo 模式因 Clash API 兼容而**全功能**（热切节点、连接监控、delay 测速、智能切换均与 sing-box 同款）。
- **前端不直连 Clash API**。`src/` 里零 fetch/WebSocket，全部经 Rust command 中转；实时数据靠 `useVisibleInterval` 轮询 invoke + 5 个 Tauri 事件。
- **单窗口应用**。专业/简洁模式复用同一窗口，尺寸切换（960×720 ↔ 420×720）见 `src/ui/windowLayout.ts` 与 `src-tauri/src/window_ctrl.rs`；两模式均可自由放大（2026-09：pro 下限=设计尺寸 960×720、simple 下限 320×480，均无上限），放大后经 `useViewportScale` CSS zoom 等比放大 UI（简洁模式钉 420 居中，`data-ui-scaled` 任一维超设计即置位），窗口尺寸按模式持久化（localStorage + Rust 侧 `data/window_size_<mode>`，最大化状态不持久化；窗口出生即目标尺寸，见 §9.6）。
- **无路由**。导航是 `App.tsx` 里 `useState<NavKey>` + `TopNav`；次级页面 `React.lazy`（WebView 低内存重建）。
- **关窗进托盘**：`CloseRequested` 被拦截（`lib.rs:322-347`），可销毁 WebView 省内存但保活 Rust/tray/内核；`exit_allowed` 标志控制真正退出。

## 5. 后端模块详解（src-tauri/src/）

### 5.1 入口与生命周期

- `lib.rs` — `run()`：插件注册（opener/dialog/deep-link/single-instance）→ setup（加载 store 失败则弹窗退出）→ 托盘 → 启动 6 个后台任务 → 深链处理 → 静默启动/自动代理恢复；Windows 在 Tauri 初始化前还处理内核提权 helper 与 UWP 回环 helper。**全部 ~80 个 command 在 `lib.rs:348-431` 注册**，实现在 `commands/*.rs`（`commands/mod.rs` re-export）。
- 后台任务（均在 setup 中 spawn）：
  - `conn_journal.rs` — 轮询/WS 订阅 Clash 连接快照（UI 可见时 100ms，托盘时降频），维护活跃+历史连接环形日志
  - `subscription_auto.rs` — 按 `auto_update` 间隔定时刷新订阅（默认 1440 分钟）
  - `remote_rule_auto.rs` — 应用侧下载远程规则集缓存到本地，sing-box 只加载本地文件
  - `smart_switch.rs` — 智能选路（2026-09 二次重构，目标「必须快过手动 ping→试→换」）：**出口巡检**（`patrol_exit`）每 tick 经内核 URL 探测当前出口——快档 2.5s 走探测缓存、失败再以 5s 宽容档复核，抖动/略慢不触发、死出口一个 tick 内即发现且不依赖用户流量 → 死出口（双档均败）**绕过 dwell/cooldown 直入恢复扫描**（旧版切换后 120s 全盲、坏节点踩坑后干等是实战痛点）：候选按评分排序（缓存延迟+被动失败率+弹出惩罚）→ `SCAN_BATCH=8` 分批 `probe_nodes_ranked`（TCP-capable=TCP ping、QUIC-only=URL 兜底）做**排序预筛** → 每批 ping 最低的 `SCAN_VERIFY_TOP=3` 个经 `probe_nodes`（内核 delay API，unified delay）**实测验证**——绝不凭 ping 上位，「TCP 活但代理死」节点在此现形；ping/verify 双层失败均 `eject` 递增弹出（30s→120s→600s→1800s），坏池子多轮扫描严格前向推进，单轮预算 `SCAN_MAX=24` → 取最低验证延迟者 `apply_verified_switch`（Clash API 热切，秒级）。正常路径=被动劣化感知（sing-box=连接日志零字节关闭，mihomo=内核日志拨号失败，见 `log_listener`/`request_looks_failed`；软劣化有「同伴中位带宽」豁免）+ 600s 低频漂移校正，仅当验证候选以容差（50ms 绝对或 25% 相对，`should_prefer`）胜过当前出口 URL 延迟才切换；dwell 120s+cooldown 90s **只约束这类优化切换**（passive_hard 可放行）。**URL 延迟是唯一对比货币**，TCP ping 仅为排序预滤（消除了旧版 URL-vs-TCP 双口径的取舍）。`select_best_now`（开启智能时的 bootstrap）同走验证挑选（`ScanGoal::BestOverall` 扫满预算取最低验证延迟，当前节点参选、胜出即保持）。候选 fail-rate 评级走 `Runtime::passive_stats_for_tags` **单趟扫描**（O(历史+节点数)；逐节点全扫是 O(节点数×3000)，千节点订阅不可接受，2026-09）。**活动日志（2026-09-13）**：全部探测活动以 target=`smart_switch` 写应用日志（Logs→应用日志）——巡检慢档复核/扫描起止（含 reason=recovery|passive …degrade|drift re-probe|bootstrap 与 goal）/逐批 ping+verify 明细/节点弹出（次数+时长）/切换与保持决策均为 **info 级**（默认过滤级别即可见，可搜 `smart_switch`）；常规健康 tick 的信号摘要=debug、单次巡检心跳=trace，避免刷屏。**启动边沿自举（2026-09-13）**：`spawn` 循环以 `RunningEdge` 跟踪内核 Stopped→Running 边沿（停核时轮询加密至 5s；重启的停/起藏在 core transition 窗口内=`None` 无观察样本，读作连续运行**不触发**）——边沿命中且 `auto_select=smart` 时自动跑 `select_best_now` bootstrap，修复「应用重启后带着持久化智能模式启动代理、引擎不接管」（UI 只在切换到智能那一刻调 `smart_switch_now`，此前启动路径完全无 bootstrap）
  - `rule_apply.rs` — 规则变更的 500ms 防抖合并 + 全局串行 apply-and-restart
  - `state.rs::spawn_core_watchdog` — 内核看门狗：running→error 意外退出（非用户停止）经 `rule_apply::request_forced_restart` **真重启**（`restart_after_unexpected_exit`，仅缓存态=Error 的死核可复活；用户主动停止落在 Stopped 永不自动拉起），10 分钟滚动窗口内最多 3 次防配置错误死循环；决策逻辑 `watchdog_should_restart`/`should_revive_dead_core` 纯函数有单测（背景：曾有机静默 exit(1) 的实战事故；**注意普通 `request_restart` 路径对死核是空转**——`restart_if_running` 要求核心在运行，watchdog 必须走 forced 入口）。每次轮询还把 running/状态/副进程的**任何变化边沿** emit 为 `core-status-changed` 事件（payload `{running, core_state, sidecar_running, sidecar_kinds}`，kinds 为存活副内核列表），前端收到即 `refreshProxyStatus()`，消除隐藏窗口/锁忙/captureBusy 跳过轮询时的状态盲区。**同时独立盯全部副进程**（`poll_sidecar` → `Runtime::poll_sidecars`，Xray/mihomo 各自独立边沿/预算跟踪（`SidecarWatch`）；仅主核运行时才触发整体重启）
- `main.rs` — 仅调 `run()`。

### 5.2 状态与存储

- `state.rs` — `AppState`（managed state，`Mutex<AppStore>` + runtime 句柄 + pending 深链 URL + UI 可见标志）。几乎所有 command 走 `state.with_store(...)` / `with_store_mut(...)`。
- `storage/store.rs` — `AppStore`（serde JSON）：`subscriptions`、`nodes`（StoredNode）、`settings`、`dns`、`rule_sets`、`pools`、`chains`、`node_aliases` + 4 组 `retained_*`（**解析不了的新 schema 数据写回而非丢弃**）。含 `store.backup.json` 备份、损坏快照保留、schema 迁移（如 capture_mode/auto_select 迁移）。
- `state.rs` — `AppState`（managed state，`Mutex<AppStore>` + runtime 句柄 + pending 深链 URL + UI 可见标志）。几乎所有 command 走 `state.with_store(...)` / `with_store_mut(...)`。`start_proxy` 失败时会把 `status_cache` 写成 Error+错误文本（`mark_cached_core_error`），失败启动不再在缓存里停留 Starting。
- 磁盘布局（`app_data_dir`）：
  - `store.json` — 主存储；`store.backup.json` — 备份
  - `config/active.json` — JSON 系内核（sing-box/Xray）的运行配置（**两内核共用同一文件，有意为之**：每次启动由当前内核的生成器整体重写，tmp+rename 原子写，带时间戳备份；内容从不跨内核混用）；`config/active.yaml` — mihomo 的 Clash YAML（同款整体重写策略）；`config/xray-sidecar.json` — Xray 副进程配置、`config/mihomo-sidecar.yaml` — mihomo 副进程配置（§9.20，仅对应委托开启时生成）；custom 运行时另有独立文件，**绝不写 active.\***
  - `bin/sing-box(.exe)` + `version.txt` — sing-box 内核；`bin/xray(.exe)` + `xray-version.txt` — Xray 内核；`bin/geosite.dat`/`geoip.dat`/`wintun.dll` — Xray 资产；`bin/mihomo(.exe)` + `mihomo-version.txt`（`core/paths.rs` + `core/assets.rs`）
  - `mihomo/` — mihomo home 目录（`-d` 参数）：`Country.mmdb` + `GeoSite.dat`（MetaCubeX mrs；**不能放 bin/**，与 Xray 的 v2ray 格式 geosite.dat 同名不通用；**GeoSite.dat 大小写敏感**，macOS 下必须精确命名）
  - `logs/` — 应用日志（`app_log.rs`，`log_retention.rs` 清理）
  - 远程规则集缓存（`.srs`）

### 5.3 数据模型（domain/）★ 改功能先看这里

| 文件 | 内容 |
|---|---|
| `domain/node.rs` | `Protocol`（SS/VMess/VLESS/Trojan/Hysteria2/TUIC/AnyTLS/SOCKS5/**Masque**(mihomo 独占)/…）、`ProtocolConfig`、`TlsConfig`、`Transport`、`ProxyNode`、`ParseResult`、`ManualNodeDraft`（表单模型） |
| `domain/settings.rs` | `AppSettings`（~40 字段：端口/TUN/capture_mode/outbound_mode/auto_select/locale/theme/accent/hero_style/tray_icon…）、`OutboundMode`、`CaptureMode`、`AutoSelectMode`、`ExtraInbound`、`RuntimeSource` |
| `domain/rule.rs` | `Rule`、`RuleSet`（本地/远程/内置，ownership/strategy/dns_strategy；strategy 6 值 proxy/direct/block/node/filter/smart，node=整组指定节点、filter=整组关键词过滤池，参数存集级 node_id/smart_include 等字段）、`RuleType`、`RuleTarget`、`BUILTIN_REMOTE_RULE_SETS`（3 条内置远程规则，需与 `scripts/fetch-bundled-rule-sets.sh` 同步） |
| `domain/chain.rs` | `NodePool`（固定节点或关键词动态池）、`ProxyChain`（至少两跳）、`ChainHop`；规则可引用链路作为 sing-box 出口 |
| `domain/dns.rs` | `DnsSettings`、`DnsRule`、`DnsAction`、FakeIP、Hosts 配置 |
| `domain/subscription.rs` | `Subscription`、`SubscriptionSource`（url/file/text/node/singbox）、`SubscriptionView` |

### 5.4 配置生成（config/）★ 三套独立生成器共享 domain 模型

- `builder.rs` — ★ sing-box 生成器：`ProxyNode[] + AppSettings + RuleSets + DnsSettings → sing-box JSON`（`BuildOptions`）。inbounds（mixed/Clash API/多监听/TUN）、outbounds（含 urltest/手动选择 selector）与代理链 detour、route 规则编译都在这里；代理链只在 sing-box 下真正生效，Xray/mihomo 安全回退为普通代理出口。
- `xray.rs` — ★ Xray 生成器（参照 v2rayN `CoreConfig/V2ray/*`）：mixed/tun inbounds + sniffing、vmess/vless(flow)/ss/trojan/socks/http/wireguard outbounds + streamSettings（tls/reality + ws/grpc/http/httpupgrade）、routing（`full:`/`domain:`/关键词/geosite:/geoip:/process 映射、balancer+observatory=kernel 自动选路）、DNS 出口分流（dns-module/direct-dns inboundTag 规则）、stats/metrics（`/debug/vars`）。无 selector 出站——主目标=选中节点 tag 或 balancer，**切节点即重启**。REALITY 仅支持 tcp/grpc 传输（ws 组合在生成期报错跳过）。用户自建远程 `.srs` 集**跳过**（Xray 不识别），内置 3 条映射为 geosite/geoip。`skip-cert-verify` 节点不输出 `allowInsecure`（Xray ≥ 26 已移除该字段，输出会导致整个配置加载失败），证书校验保持开启并记录告警。
- `mihomo.rs` — ★ mihomo 生成器（Clash YAML，`serde_yaml::Mapping` 保序；字段名以自家 `subscription/clash.rs` 解析器为逆向权威）：ss(+obfs/v2ray-plugin)/vmess(全传输)/vless(REALITY+Vision，uTLS 完整)/trojan/hysteria(2)/tuic/wireguard/anytls/snell/socks5/http/ssh。主组 `proxy`（select，选中节点排首位；kernel 模式=全节点 url-test）保持 sing-box 的 Clash API 契约（热切 `PUT /proxies/proxy`）；filter 池与 smart 池均为 select 组、标签 `smart-<id16>`（应用侧智能切换 PUT 维护）；内置 3 条映射 `GEOSITE,cn`/`GEOIP,cn`/`GEOSITE,geolocation-!cn`；bypass_lan 用显式私有 CIDR；block_quic 用 AND 逻辑规则；DNS 双池（远程 DoH `#proxy` 经代理+国内明文）+ nameserver-policy(+.suffix/geosite:cn)+hosts+fake-ip（TUN 强制）+ `proxy-server-nameserver`；`find-process-mode` 接 AppSettings.find_process（strict/off）；extra_inbounds 走 `listeners`。仅 Naive/Tor/独立 ShadowTls 协议与 ss+shadow-tls 组合被过滤。用户自建 `.srs` 集跳过。
- `dns_build.rs` — sing-box 1.12+ `dns` 对象：解析器池、统一规则集选解析器、Hosts predefined server、FakeIP。
- `write.rs` — 原子写 `active.json`（JSON 系两内核共用同一文件）与 `active.yaml`（mihomo）；custom 配置原样持久化。
- `builder.rs` — ★ sing-box 生成器：`ProxyNode[] + AppSettings + RuleSets + DnsSettings → sing-box JSON`（`BuildOptions`，含 pools/chains/**sidecar**）。inbounds（mixed/Clash API/多监听/TUN）、outbounds（含 urltest/手动选择 selector）、route 规则编译都在这里。节点池 → selector（空池跳过）；代理链 → detour 链（**规则指向末跳=出口，hop[i≥1].detour=hop[i-1]，hop0 由客户端直拨**——方向弄反会导致 [美→港] 链显示美国 IP；正向发射满足先定义后引用；**i≥1 的池跳**必须展开为逐成员克隆 + 链内 selector——共享 selector 的成员无法表达"经前一跳拨出"；**i=0 池跳**复用共享 selector 即正确，客户端直拨）。链路诊断专用出口（**仅存在 ≥1 条可解析链路时**生成）：回环 mixed 入口 `diag-in`（**127.0.0.1:26486**，`DIAG_INBOUND_PORT`）+ `chain-diag` selector（成员=各链出口 tag+direct）+ 置于 sniff 后、用户规则前的 `inbound` 路由规则——`diagnose_chain` 经 Clash API 热切该 selector 后从诊断入口抓 ip.sb，实现**零规则、零重启**的真实出口验证；端口冲突会让内核启动失败并报 26486。`BuildOptions.sidecar: Option<SidecarPlan>`（Xray 副进程委托，§9.20）：命中计划的节点**保留原 tag**（`node-<id16>`）但改发 `type:"socks"` 出站指向 `127.0.0.1:<副端口>`——selector 成员/规则钉定/smart 池/Clash 热切/delay 测速全部零改动照常工作。
- `xray.rs` — ★ Xray 生成器（参照 v2rayN `CoreConfig/V2ray/*`）：mixed/tun inbounds + sniffing、vmess/vless(flow)/ss/trojan/socks/http/wireguard outbounds + streamSettings（tls/reality + ws/grpc/http/httpupgrade）、routing（`full:`/`domain:`/关键词/geosite:/geoip:/process 映射、balancer+observatory=kernel 自动选路）、DNS 出口分流（远程 DoH 经主出站，dns-module/direct-dns inboundTag 规则；非 final 池 `skipFallback` 仅作分类，见 §18②）、stats/metrics（`/debug/vars`）。无 selector 出站——主目标=选中节点 tag 或 balancer，**切节点即重启**。REALITY 仅支持 tcp/grpc 传输（ws 组合在生成期报错跳过）。用户自建远程 `.srs` 集**跳过**（Xray 不识别），内置 3 条映射为 geosite/geoip。`skip-cert-verify` 节点不输出 `allowInsecure`（Xray ≥ 26 已移除该字段，输出会导致整个配置加载失败），证书校验保持开启并记录告警。另有 `build_xray_sidecar_config`：**Xray 副进程最小配置**（§9.20）——每委托节点一个 `127.0.0.1:port` mixed 入站（tag `in-sc-<port>`）+ 该节点常规出站（tag 同主配置 `node-<id16>`）+ 1:1 `inboundTag→outboundTag` 路由 + final 兜底；**无** Clash API/TUN/DNS 模块/metrics/geodata 引用（因此启动不需要 geosite.dat/geoip.dat）。
- `mihomo.rs` — ★ mihomo 生成器（Clash YAML，`serde_yaml::Mapping` 保序；字段名以自家 `subscription/clash.rs` 解析器为逆向权威）：ss(+obfs/v2ray-plugin)/vmess(全传输)/vless(REALITY+Vision，uTLS 完整)/trojan/hysteria(2)/tuic/wireguard/anytls/snell/socks5/http/ssh。主组 `proxy`（select，选中节点排首位；kernel 模式=全节点 url-test）保持 sing-box 的 Clash API 契约（热切 `PUT /proxies/proxy`）；filter 池与 smart 池均为 select 组、标签 `smart-<id16>`（应用侧智能切换 PUT 维护）；内置 3 条映射 `GEOSITE,cn`/`GEOIP,cn`/`GEOSITE,geolocation-!cn`；bypass_lan 用显式私有 CIDR；block_quic 用 AND 逻辑规则；DNS 池取自 `domain/dns.rs`（远程池经 `effective_remote_pool()` 可被用户自定义覆盖，见 §18①；`nameserver`=dns_final 池、**不写 `fallback`**，见 §18②）+ nameserver-policy(+.suffix/geosite:cn)+hosts+fake-ip（TUN 强制）+ `proxy-server-nameserver`；`find-process-mode` 接 AppSettings.find_process（strict/off）；extra_inbounds 走 `listeners`。仅 Naive/Tor/独立 ShadowTls 协议与 ss+shadow-tls 组合被过滤。用户自建 `.srs` 集跳过。
- `dns_build.rs` — sing-box 1.12+ `dns` 对象：解析器池（取 `domain/dns.rs` 共享池常量；sing-box 单 tag 无竞速，**两池均只发 pool[0]**，见 §18①）、统一规则集选解析器、Hosts predefined server、FakeIP。
- `write.rs` — 原子写 `active.json`（JSON 系两内核共用同一文件）与 `active.yaml`（mihomo）；`xray-sidecar.json` 与 `mihomo-sidecar.yaml`（两副进程配置，tmp+rename 无备份）；custom 配置原样持久化。
- `rule_files.rs` / `dns_files.rs` — 规则/DNS 落盘为 sing-box 引用的文件。
- `custom.rs` — 自定义 sing-box 配置的检查（`inspect_singbox_config`）。
- `punycode.rs` — 域名 punycode。

### 5.5 内核管理（core/）— 三内核（sing-box / Xray / mihomo）

- `kind.rs` — ★ `CoreKind` 描述符：binary 名、GitHub repo、release 资产命名（**三内核命名规则不同**：sing-box `sing-box-1.13.15-darwin-arm64.tar.gz` vs Xray `Xray-macos-arm64-v8a.zip` vs mihomo `mihomo-darwin-arm64-v1.19.30.gz` 裸 gz 二进制（darwin/linux）/）、版本参数与输出解析（mihomo `-v` → `Mihomo Meta vx.y.z …`）、`check_command_args`/`run_command_args` 完整参数构造（sing-box/Xray `run -c`；mihomo `-f <file> -d <home>`，home 从 config 路径推导）、spawn env（Xray 设 `XRAY_LOCATION_ASSET`；mihomo 无需 env，wintun.dll 放 exe 同目录）、日志前缀、协议支持集（`Protocol::xray_supported`/`mihomo_supported`）。
- `manager.rs` — 进程生命周期（`CoreKind` 参数化）：sing-box `check -c` / Xray `run -test -c` / mihomo `-t -f` 校验 → 启动；**Xray + TUN 跳过预校验**（Xray 的 `-test` 会真建 tun 网卡需管理员，未提权必失败 exit 23；mihomo 的 `-t` 不建网卡可正常预校验）；Windows `CREATE_NO_WINDOW`；CoreState 状态机；优雅停止；TUN 提权链路内核无关（helper 按二进制名推断 kind）。
- `download.rs` — GitHub Releases 下载/更新（按 kind 选 repo/资产/提取目标；Xray zip 额外提取 geodata；mihomo zip 仅含版本化 exe）。
- `update.rs` — 三内核共享文件事务工具。安装/重置拒绝同kind并发，解析等待交换结束；只对Windows共享/锁冲突有限重试，版本/DLL/dat先写临时文件再替换。`update_tests.rs` 经download测试子模块覆盖三种CoreKind的真实文件锁与回滚；不得在用户机器启动测试内核。
- `assets.rs` — Xray 资产：`ensure_geodata`（staged→bundled→Loyalsoldier v2ray-rules-dat 下载）、`ensure_wintun`；mihomo 资产：`ensure_mihomo_geodata`（`<data>/mihomo/` 的 Country.mmdb + **GeoSite.dat**（精确大小写）；staged→bundled→MetaCubeX/meta-rules-dat 下载——缺失时 mihomo 会经未启动的代理自下载而超时，故必须预置）。`prefetch_runtime_assets(kind,…)` 在**内核下载/更新完成后**即时预取该内核的运行时依赖（Xray→geodata、mihomo→geodata、两者 Windows→wintun；走下载代理，失败仅 warn），启动时的 `ensure_*` 降级为兜底（§9.22）。
- `job.rs` — Windows Job Object 绑定子进程，父进程异常退出时内核随之死亡（防端口占用残留）。
- `elevate.rs` / `macos_auth.rs` / `macos_net.rs` — TUN 提权（Windows UAC / macOS 授权）。
- `memory.rs` — 内存占用探测（Windows 用 NT 进程表 RSS）。
- `paths.rs` — 内核二进制/版本文件路径解析（resource 目录 → data 目录 staging；bundled 布局三内核共用 sing-box 式平台目录名，release 资产名才按 kind 区分）。sing-box 保持 `bin/sing-box`+`version.txt` 存量布局；Xray 用 `bin/xray`+`xray-version.txt`；mihomo 用 `bin/mihomo`+`mihomo-version.txt`，home 目录 `mihomo_home_dir` = `<data>/mihomo`。

### 5.6 运行时编排与外部 API

- `core_selection.rs`：统一节点覆盖→协议默认→兼容自动的手动选核，`preferred_core_type`独立于实际临时主核。runtime冷启动/重启与state手动选点复用；停止旧核心前检查目标及实际副核存在。`smart_nodes`按同核/真实委托约束显式偏好，计划每批只生成一次。Xray独立测速携带设置快照复用选择器；Mihomo原生策略组和自写配置保留生命周期。`with_store_mut`先校验和保存候选，再发布内存；保存失败保留旧设置，已热切的选择器尝试恢复前节点。新增`core-selection-tests.yml`仅在Actions用模拟数据验证真实表单与切核时序；完整发布仍以Windows构建全部成功为准。

- `traffic_stats.rs` 与 `Runtime::traffic_accounting`：分类累计独立于连接历史保留，每帧主内核总量给预算，短连接漏采不推测分类；状态序列化始终包含traffic_breakdown，旧前端根总量字段保留。`XrayMetrics::traffic_snapshot`和`Runtime::apply_metrics_snapshot`传递同一响应的分类计数。前端`TrafficStatsCard`复用主状态轮询，不另起高频请求。

- `runtime.rs` — `Runtime`/`ProxyStatus`（含 `core_type`）：按 `settings.core_type` 分支 config 生成 → 写盘 → core 启停 → 系统代理联动；连接视图缓存与 delta（`LiveConnectionBatch` revision 机制）。sing-box 启动前会注入链路诊断 loopback；Xray 分支 `start_xray_proxy`：ensure geodata/wintun → `build_xray_config` → 就绪=进程存活+mixed port，`xray_metrics` 替代 clash_api。mihomo 分支 `start_mihomo_proxy`：ensure mihomo geodata → `build_mihomo_config` → 写 active.yaml → 与 sing-box 同款 ClashApi health 等待（`self.api` 即 clash_api，conn_journal/热切/智能切换全复用）。`build_options()` 为三生成器共享的 BuildOptions 构造器。
- `runtime.rs` — `Runtime`/`ProxyStatus`（含 `core_type`/`sidecar_running`）：按 `settings.core_type` 分支 config 生成 → 写盘 → core 启停 → 系统代理联动；连接视图缓存与 delta（`LiveConnectionBatch` revision 机制）。Xray 分支 `start_xray_proxy`：ensure geodata/wintun → `build_xray_config` → 就绪=进程存活+mixed port，`xray_metrics` 替代 clash_api。mihomo 分支 `start_mihomo_proxy`：ensure mihomo geodata → `build_mihomo_config` → 写 active.yaml → 与 sing-box 同款 ClashApi health 等待（`self.api` 即 clash_api，conn_journal/热切/智能切换全复用）。`build_options()` 为三生成器共享的 BuildOptions 构造器。sing-box 分支支持 **Xray 副进程**（§9.20）：`compute_sidecar_plan`（settings+chains+nodes → 委托计划，commands 预览同款复用）→ 主核 health OK 后 `start_xray_sidecar` 写 `xray-sidecar.json` 并经 `Runtime.sidecar`（第二个 `CoreManager` 实例，结构体无静态状态可直接并存）拉起；停/重启/退出先停副进程，主核启动失败或副进程启动失败均整体回滚。
- `api/clash_api.rs` — Clash 兼容 API 客户端（sing-box 与 mihomo 模式共用；热切需 `Content-Type: application/json`，`send_json` 已带）。**HTTP 用 ureq（非 reqwest::blocking，避免嵌套 Tokio runtime panic，见文件头注释）；WS 用 tungstenite 仅握手**。
- `api/xray_metrics.rs` — Xray 模式 metrics 客户端：轮询 `/debug/vars` 汇总 `stats.outbound[*].uplink/downlink` → TrafficTotals（connections 恒 0；无逐连接 API）。
- `state.rs` `select_current_node_serialized` — sing-box/mihomo 走 clash select_proxy 热切换（组名 `proxy`）；Xray 无 API → 持久化后返回 restart_needed，由 `rule_apply::request_restart` 重启生效；不支持的节点形状直接报错。
- `services/latency.rs` — 测速：TCP 协议直连 server:port（内核无关）；UDP 系协议（hysteria2/tuic）走 Clash delay API（sing-box/mihomo 有此 API；Xray 模式下此类节点本就不被支持）。
- `services/import.rs` — 订阅 URL 去重键、导入文件读取；`services/dns_diag.rs` 和 `services/chain_diag.rs` 分别做 DNS 与链路出口诊断。
- `runtime.rs` — `Runtime`/`ProxyStatus`（含 `core_type`/`sidecar_running`）：按 `settings.core_type` 分支 config 生成 → 写盘 → core 启停 → 系统代理联动；连接视图缓存与 delta（`LiveConnectionBatch` revision 机制）。**启动就绪判定必须实测端口**（2026-08）：sing-box/mihomo health 等待（TUN 10s / 非 TUN 6s）成功条件 = Clash API `/version` 应答 **且** `dial_mixed_ok()`（mixed 端口 TCP 拨号实测，`readiness_failure_detail` 区分「API 未应答」与「API 活但入站未监听」两种失败）；Xray 就绪窗口同为 6/10s、成功条件 = 进程存活 **且** mixed 拨号成功（metrics 命中仅 best-effort warn，不作为就绪条件）；custom 配置路径不拨号（入站形状任意）。失败信息统一附 `core_startup_log_hint` 日志尾并过 `map_tun_permission_hint`（`manager.rs`，pub(crate)）。Xray 分支 `start_xray_proxy`：ensure geodata/wintun → `build_xray_config` → 按上述端口拨号判定就绪，`xray_metrics` 替代 clash_api。mihomo 分支 `start_mihomo_proxy`：ensure mihomo geodata → `build_mihomo_config` → 写 active.yaml → 与 sing-box 同款「ClashApi health + mixed 拨号」等待（`self.api` 即 clash_api，conn_journal/热切/智能切换全复用）。`build_options()` 为三生成器共享的 BuildOptions 构造器。sing-box 分支支持 **Xray 副进程**（§9.20）：`compute_sidecar_plan`（settings+chains+nodes → 委托计划，commands 预览同款复用）→ 主核 health OK 后 `start_xray_sidecar` 写 `xray-sidecar.json` 并经 `Runtime.sidecar`（第二个 `CoreManager` 实例，结构体无静态状态可直接并存）拉起；停/重启/退出先停副进程，主核启动失败或副进程启动失败均整体回滚。
- `api/clash_api.rs` — Clash 兼容 API 客户端（sing-box 与 mihomo 模式共用；热切需 `Content-Type: application/json`，`send_json` 已带）。**HTTP 用 ureq（非 reqwest::blocking，避免嵌套 Tokio runtime panic，见文件头注释）；WS 用 tungstenite 仅握手**。
- `api/xray_metrics.rs` — Xray 模式 metrics 客户端：轮询 `/debug/vars` 汇总 `stats.outbound[*].uplink/downlink` → TrafficTotals（connections 恒 0；无逐连接 API）。
- `state.rs` `select_current_node_serialized` — sing-box/mihomo 走 clash select_proxy 热切换（组名 `proxy`）；Xray 无 API → 持久化后返回 restart_needed，由 `rule_apply::request_restart` 重启生效；不支持的节点形状直接报错。
- `services/latency.rs` — 测速：TCP 协议直连 server:port（内核无关）；UDP 系协议（hysteria2/tuic）走 Clash delay API（sing-box/mihomo 有此 API；Xray 模式下此类节点本就不被支持）。批量探测按输入顺序起测（并发槽空出即从前向后补位）；`probe_nodes_streaming`/`ping_nodes_streaming` 带 `on_result` 回调，每个探测完成即刻回调（commands/latency.rs 据此经 Tauri `Channel<LatencyResult>` 逐节点推给前端）。探测共享结果缓存（成功 30s / 失败 15s，per-key 在途合并；**这也是 smart_switch 后台排序/健康探测读的缓存**）；手动触发的三个测速 command 一律 `use_cache=false`——不读缓存每次真测，结果仍写回缓存供后台复用（2026-08）。
- `services/import.rs` — 订阅 URL 去重键、导入文件读取。
- `services/dns_diag.rs` — ★ 内核级 DNS 诊断（DNS 页「诊断」，command `diagnose_dns`）：双层设计——① 实时查询：sing-box/mihomo 经 `ClashApi::dns_query`（`GET /dns/query?name=&type=A`，sing-box 走完整 DNS 规则链、两内核响应同构且都不返回上游 server）；② 路径推演：`DnsPathAnalyzer` 在应用侧复刻三生成器的决策链（规则集 stored order → Hosts → DNS 页规则 → FakeIP → dns_final，含 §18 分歧点：mihomo 关键词回落 nameserver、Block 集仅 sing-box 拒绝 DNS、xray/mihomo 跳过用户 .srs、内置 geosite 集按本地 .srs 缓存近似判定 approx）。远程集匹配复用 `srs.rs`/source JSON，缓存路径校验同 `list_remote_rule_items`。Xray 无 DNS API → 仅路径推演 + query_note 说明。
- `srs.rs` — `.srs` 二进制规则集结构解析（LOUDS trie），供列表/计数/校验（`list_remote_rule_items` 的后端；固定用 sing-box 二进制 decompile）。
- `smart_switch.rs` / `rule_apply.rs` / `remote_rule_auto.rs` / `builtin_remote_rules.rs` — 见 5.1。smart_switch 在 Xray 模式禁用（依赖连接日志；mihomo 有连接日志不受限）。
- `conn_journal.rs` — 连接日志（活跃快照 + 已关闭请求历史 + 失败请求），`list_connections/list_connection_changes/list_requests/list_request_failures` 的数据源；Xray 模式降级为 metrics 轮询（仅流量）；mihomo 模式与 sing-box 同款全量。

### 5.7 系统集成

- `uwp_loopback.rs` 与 commands/proxy.rs 提供 Windows UWP 回环兼容：列举当前用户 AppContainer 映射中的包 SID，经一次 UAC 提权启动同一 exe helper，逐个调用 `CheckNetIsolation.exe LoopbackExempt -a -p=<SID>`；结果回传设置页，已有豁免不会被清除。

- `proxy/windows.rs|macos.rs|stub.rs` — 系统代理设置（注册表 / networksetup），含 owned-proxy 标记与崩溃残留清理（启动时 `cleanup_stale_system_proxy`）。
- `tray.rs` — 托盘菜单 + 图标状态刷新（8 种托盘图标，`src-tauri/icons/tray/`）。菜单根据 `settings.locale` 选择 `TRAY_LABELS_ZH/EN`，`refresh_icon` 调用 `refresh_labels` 实时更新文案，并保留 Windows 主窗口图标重设。
- `window_ctrl.rs` — 窗口 show/hide/destroy（托盘内存管理）、ui_mode 偏好持久化；尺寸常量与前端 `windowLayout.ts` 对应。
- `url_scheme.rs` — 注册并抢占 `clash://` `sing-box://` `singbox://` 为默认（深链一键导入）。
- `autostart.rs` — 开机启动（macOS LaunchAgent）。
- `app_log.rs` / `log_retention.rs` — 自有日志系统（trace~error 分级、panic hook、滚动保留 7 天、每数据目录 1 GiB 预算）。应用启动恢复有限日志尾部，启停代理和退出均保留历史。清理由启动、定时检查、日志轮转和写入阈值触发，只操作程序管理的日志文件。
- `error.rs` — `AppError`/`AppResult`。

### 5.8 commands/ 分层（前端 invoke 的直接实现）

`qr.rs`：`capture_qr_screen` 在 Windows 用 GDI 内存捕获虚拟桌面并恢复窗口；`read_qr_image` 限量读取本地光栅图片。经 commands/mod.rs、lib.rs 注册，api.ts 对应封装，不写配置或日志。

`config.rs`（订阅 CRUD/激活/mix、`generate/preview_singbox_config` 按 core_type 分发三生成器，mihomo 返回 YAML 文本；节点列表按 `CoreKind::supports_node` 过滤）、`core.rs`（启停/重启/capture_mode/三内核下载更新/`set_core_type` 切内核/`refresh_geodata` 带 kind 参数——xray 刷 Loyalsoldier .dat、mihomo 刷 MetaCubeX mmdb/GeoSite.dat）、`chain.rs`（节点池/代理链 CRUD、链路诊断）、`connections.rs`（连接/请求/失败；`list_connection_changes` 增量协议：带 `lastOrderRevision`，纯计数更新不下发 `order_ids`）、`diagnostics.rs`、`dns.rs`（DNS+hosts+诊断）、`latency.rs`、`logs.rs`、`proxy.rs`（状态/系统代理/TUN/UWP 回环）、`rules.rs`（规则集 CRUD/排序/远程规则，1167 行）、`subscription.rs`（导入各来源）。command 名与 `src/api.ts` 导出一一对应（snake_case）。
`config.rs`（订阅 CRUD/激活/mix、`generate/preview_singbox_config` 按 core_type 分发三生成器，mihomo 返回 YAML 文本；节点列表按 `CoreKind::supports_node` 过滤）、`core.rs`（启停/重启/capture_mode/三内核下载更新/`set_core_type` 切内核/`refresh_geodata` 带 kind 参数——xray 刷 Loyalsoldier .dat、mihomo 刷 MetaCubeX mmdb/GeoSite.dat）、`chain.rs`（节点池/链路 CRUD + `list_chain_usage` 规则集引用计数 + `diagnose_chain` 逐跳诊断（单跳/链前缀探测，仅 sing-box、经 Clash delay API），编辑走防抖重启同 rules）、`connections.rs`（连接/请求/失败；`list_connection_changes` 增量协议：带 `lastOrderRevision`，纯计数更新不下发 `order_ids`）、`diagnostics.rs`、`dns.rs`（DNS+hosts 设置 CRUD、`diagnose_dns` 内核级 DNS 诊断→services/dns_diag）、`latency.rs`、`logs.rs`（`list/clear_app_logs` + `get_core_log_tail(limit, kind)`——按 kind 读对应内核的 `logs/<prefix>-<hour>.log`，多核模式主核/副进程分开，`Runtime::core_log_tail_for`）、`proxy.rs`（状态/系统代理/TUN）、`rules.rs`（规则集 CRUD/排序/远程规则，1167 行）、`subscription.rs`（导入各来源）。command 名与 `src/api.ts` 导出一一对应（snake_case）。

## 6. 前端模块详解（src/）

### 6.1 骨架

- `main.tsx` → `App.tsx`：`ThemeProvider > LocaleProvider > UiModeProvider > ImportIntentProvider > AppShell`。
- `AppShell` 按 `mode` 选 `SimpleShell` / `ProShell`；监听 `config-apply-status` 事件驱动全局 busy 与错误 banner。
- `ProShell`：`useState<NavKey>`（dashboard|config|nodes|traffic|logs|settings）+ `TopNav`；页面 `React.lazy` + `key={nav}` 强制重挂载触发进场动画。
- `UiModeContext.tsx`（`src/ui/`）— localStorage `satelite.uiMode` 先行渲染防闪烁；切模式先调 `set_ui_mode_pref` 让 Rust 调窗口尺寸再换 shell。`UiModeMenu.tsx` — 工具栏 "⋯" 菜单（模式切换/切换内核 sing-box|Xray|mihomo/重启内核/复制代理环境变量）。

### 6.2 桥接层 ★


- `api.ts` — 全部 `invoke()` 封装。要点：
  - `updateSettings` 是 **60ms 批量合并写入器**；
  - `peekSettings/peekProxyStatus + keepSettings/keepProxy` 模块级快照，供页面重挂载时种子状态防闪默认值；
  - 生命周期类调用（start/stop/restart/capture/outbound）包 `trackCoreBusy()` 驱动导航栏 spinner。
- Tauri 事件消费：`config-apply-status`（App.tsx）、`core-status-changed`（App.tsx → `refreshProxyStatus()`；watchdog 发出的生命周期边沿推送，Dashboard/SimpleConnect/TopNav 经 `api.ts::onProxySnapshot` 订阅快照即时重绘）、`deep-link-urls`（ImportIntentContext）、`core-download-progress`（SettingsPage）、`remote-rule-set-status` 与 `rule-set-apply-status`（RulesPage）。
- `types.ts` — 与 Rust `domain/*` 对应的手写类型（注意 `ProxyStatus`、`AppSettings`、`ManualNodeDraft` 46 字段等需两边同步）。

### 6.3 页面（pages/）

| 页面 | 要点 |
|---|---|
| `DashboardPage` (1399 行) | 启停/重启、capture/出站模式快控、节点选择、配置预览弹窗（按内核显示 JSON/YAML）、60 样本迷你图、LAN IP、版本（并行三内核 info）；hero ⋯ 指定内核子菜单（三选项） |
| `ConfigPage` (831) | 订阅卡片（流量配额条）、排他选择/Mix、`AddConfigModal`、深链预填（`useImportIntent`） |
| `NodesPage` (464) | 列表/网格（`useVirtualRange`×2）、搜索排序测速（批量测速按当前排序下发 ids，后端逐节点流式回传、rAF 合帧就地刷新，见 §7 改测速）、改名、custom 配置节点；切节点 `waitForCoreRestart` |
| `TrafficPage` (~70) | 三 tab 容器：实时连接 / 请求历史 / 失败请求；Xray 模式下三 tab 降级为空态，页首提示改指向「日志 → 内核日志」（原内嵌日志视图已移除，避免与 LogsPage 重复） |
| `ConnectionsPage` (215) | 1.5s revision-delta 增量轮询（`list_connection_changes` + `applyConnectionChanges`） |
| `RequestsPage` (258) / `FailuresPage` (510) | 已关闭请求/失败请求日志；Failures 可一键生成封锁规则集 |
| `LogsPage` (207) | 应用日志查看（1.2s 增量，级别过滤+搜索） |
| `SettingsPage` | 7 tab：app/ports/rules/dns/hosts/chain/core；内嵌 Rules/Dns/Hosts/Chain 页；三内核行（各自版本/下载/更新，进度事件按 kind 分流）、更新检查、诊断、托盘图标选择和项目地址 |
| `ChainPage` | 节点池与多跳代理链编辑、规则出口引用、逐跳/出口诊断；仅 sing-box 启用真实链路 |
| `RulesPage` (2145) | ★ 最大页面：规则集侧栏+编辑器、本地/远程集、策略/DNS 策略、route.final、拖拽排序、远程规则项浏览；geodata 内核（Xray/mihomo）下内置 3 条显示为 geodata 卡（来源/文件按内核区分，更新走 `refresh_geodata(kind)`），自建 .srs 置灰 |
| `DnsPage` (329) / `HostsPage` (463) | DNS/Hosts 管理，通常内嵌于 Settings |
| `LogsPage` (~380) | 四 tab：应用日志（1.2s 增量，级别过滤+搜索）/ sing-box / Xray / mihomo 内核日志（tab 带运行绿灯，原始 stdout，1.2s 轮询 `get_core_log_tail(kind)`；多核下主核/副进程各写各的 `logs/<prefix>-<hour>.log`，按 kind 读取，见 `Runtime::core_log_tail_for`）；头部 自动滚动/刷新/清空 与级别过滤、搜索框对所有 tab 统一（清空=app 清库 / kernel 截断当前小时文件 `clear_core_log`） |
| `SettingsPage` (1456) | 8 tab：app/ports/rules/chain/multiCore/dns/hosts/core；内嵌 Rules/Chain/多核模式/Dns/Hosts 页；三内核行（各自版本/下载/更新，进度事件按 kind 分流）、多核模式 tab（启停开关 + 协议→内核 table，§9.20；按协议支持面各选 Xray/mihomo——如 hy2 两者皆可，masque 仅 mihomo 且「auto」显示「未启用」而非「跟随主内核」，因 sing-box 无原生出路）、更新检查、诊断、托盘图标选择、赞助二维码（`DecryptReveal`） |
| `RulesPage` (2145) | ★ 最大页面：规则集侧栏+编辑器、本地/远程集、策略/DNS 策略、route.final、拖拽排序、远程规则项浏览；geodata 内核（Xray/mihomo）下内置 3 条显示为 geodata 卡（来源/文件按内核区分，更新走 `refresh_geodata(kind)`），自建 .srs 置灰；策略可指向 chain（`chain_id`） |
| `ChainPage` (~1700) | 高密度管理列表，内嵌于 Settings：节点池=单容器紧凑行（名称+关键字+模式pill+计数+引用，行尾 `RowMenu` ⋮ 菜单，复用 rule-menu 范式），链卡=头行徽标（跳数/规则引用/⋮）+ 地铁线 stepper；链路编辑器为 xyflow（`@xyflow/react`）画布：侧栏候选拖入/点击追加（WKWebView 无 HTML5 DnD，用指针事件自实现）、`hopsFromGraph` 单线路径校验（连线时 `isValidConnection` 即时拦截分支/环/自环）、图序号徽标 + 实时有效性状态行、整理布局按钮；fitView 仅在打开已有链路且节点完成测量后执行一次（`useNodesInitialized`），否则画布会因未测量节点算出坏视口而看似空白、或投放后视口跳走 |
| `DnsPage` (~640) / `HostsPage` (463) | DNS/Hosts 管理，通常内嵌于 Settings；通用卡（劫持/兜底/缓存/FakeIP/远程加密 DNS——FakeIP 仅启用开关+⋯ 弹窗编辑池/IPv6/bypass，远程加密 DNS ⋯ 弹窗按行编辑 DoH 池，空=内置 1.1.1.1/8.8.8.8，见 §18①）；诊断 = 规则列表风格表格（域名|策略|匹配|DNS 服务器|内核解析，一行一域名，`diagnoseDns` 支持全部诊断与行内单个诊断，自定义域名 localStorage 持久化 `satelite.dnsDiagDomains`，本地/国内路径标红 ⚠ 泄露风险，见 `services/dns_diag.rs`） |

### 6.4 简洁模式（ui/simple/）

`SimpleShell`（4 tab：connect/servers/traffic/settings）+ 各页。复用玻璃设计语言与 `AddConfigModal`；`SimpleTrafficSpark` 为 SVG 迷你流量图。新增面向普通用户的轻量入口时改这里。

### 6.5 组件与 hooks

- 设计系统：`GlassButton`、`GlassSeg`（区分用户点击与状态重绘才做动画）、`GlassSwitch(+Control)`、`SolidSelect`（**自绘下拉：macOS WKWebView 原生 select 无法主题化**，SolidSelect.tsx:26 注释）。
- 首页视觉：`HeroVisual`（按 `heroStyle` 分发）→ `ParticleSphere`（three.js，lazy）/ `FaceMark`（Canvas2D 笑脸）/ 经典轨道。
- 弹窗：`AddConfigModal`（url/file/paste/手动节点/sing-box 五种来源）、`EditLocalNodesModal`、`NodeDraftFields`（16 协议条件字段表单，与 `ManualNodeDraft` 对应）、`AccentColorPickerModal`（自定义主题色取色器；`theme/accents.ts` 支持 `#rrggbb` 自定义 accent，Rust `update_settings` 同步放行）。
- `QrImportButton`：配置页两个扫码入口及 Ctrl+S，复用 RulesetMenu portal；识别只预填 AddConfigModal，迟到结果不覆盖已打开表单。Vite 显式预加载 jsqr，避免首次启动 Worker 时依赖优化造成开发页重载。
- hooks：
  - `useVisibleInterval` — **通用轮询原语**：页面隐藏暂停、回调不重叠、可见即重发；
  - `useVirtualRange` — 基于 `.main` 滚动容器的列表虚拟化（支持网格 itemsPerRow）；
  - `useRulesetDragSort` — 手写指针拖拽排序（Tauri WebView 里 HTML5 DnD 不可靠，见文件头注释）：5px 阈值、LERP 跟随克隆、FLIP 动画、边缘自动滚动、Esc 中止；
  - `useIsolatedScroll` — 规则集左栏的输入级嵌套滚动隔离：消费左栏内的滚轮、触摸和键盘分页，并在边界阻止事件链传给 `.main`；
  - `useCaptureModeSwitch` — 乐观切换 + 单飞排空队列（防内核并发切换报错）。

### 6.6 i18n / 主题 / 其他工具模块

- `i18n/messages.ts` — `en`（`as const`）+ `zh: Record<MessageKey, string>`。**加文案必须两边同加，否则 TS 编译错**。本轮补齐 `modal./nodeDraft./uiMenu./theme./crash.` 等界面键；`translate()` 支持 `{n}` 插值。订阅到期中文习语只在英文显示时翻译，后端原始内容和存储不变。后端错误消息仍可能显示中文。
- `theme/` — `ThemeId = "aerospace"(深,默认) | "day"`；`accents.ts` 6 个主题色，由一个基色派生整个 `--primary*` 变量族（Rec.709 亮度决定 `--on-primary`）。语义色 `--success*` 为固定绿（App.css tokens），**不随主题色**（ok/直连/测速良好语义稳定）；自定义 `#rrggbb` accent 在 `applyAccentToDom` 应用时按主题做亮度钳制（深色提亮 ≥0.5 / 浅色加深 ≤0.6）保证文字对比度，存储仍保留原始 hex。另有独立背景光晕色 `glow_color`（`"accent"`=跟随主题色 / 预设 id / `#rrggbb`），`applyGlowToDom` 下发 `--glow-rgb`（原始色，驱动 `--hero-glow`）与 `--glow-deep-rgb`（按感知亮度归一化的深色变体，驱动 app-shell 大气层，防止亮色光晕把暗色主题洗亮）。
- 独立模块：`customNodes.ts`（custom 节点客户端侧过滤/排序/分页镜像）、`subscriptionUrl.ts`（URL 规范化去重）、`deepLink.ts`（深链解析→ImportPrefill）、`coreBusy.ts`（全局 busy 深度计数 + `waitForCoreRestart`）、`connectionChanges.ts`（delta 合并纯函数）、`trafficFilter.ts`（all/direct/proxy 分类）、`windowLayout.ts`（窗口尺寸/模式）。
- `theme/` — `ThemeId = "day"(浅,Rust `default_theme` 默认) | "aerospace"(深)`；theme/uiMode/heroStyle 三者均镜像到 localStorage（`index.html` 内联脚本 + Provider 初始 `useState` 同步读取）防 WebView 重建首帧闪烁/误挂 three.js hero；`accents.ts` 6 个主题色，由一个基色派生整个 `--primary*` 变量族（Rec.709 亮度决定 `--on-primary`）。语义色 `--success*` 为固定绿（App.css tokens），**不随主题色**（ok/直连/测速良好语义稳定）；自定义 `#rrggbb` accent 在 `applyAccentToDom` 应用时按主题做亮度钳制（深色提亮 ≥0.5 / 浅色加深 ≤0.6）保证文字对比度，存储仍保留原始 hex。另有独立背景光晕色 `glow_color`（`"accent"`=跟随主题色 / 预设 id / `#rrggbb`），`applyGlowToDom` 下发 `--glow-rgb`（原始色，驱动 `--hero-glow`）与 `--glow-deep-rgb`（按感知亮度归一化的深色变体，驱动 app-shell 大气层，防止亮色光晕把暗色主题洗亮）。
- 独立模块：`customNodes.ts`（custom 节点客户端侧过滤/排序/分页镜像）、`latencyStream.ts`（批量测速流式结果 rAF 合帧缓冲，Nodes/SimpleServers 共用）、`subscriptionUrl.ts`（URL 规范化去重）、`deepLink.ts`（深链解析→ImportPrefill）、`coreBusy.ts`（全局 busy 深度计数 + `waitForCoreRestart`）、`connectionChanges.ts`（delta 合并纯函数）、`trafficFilter.ts`（all/direct/proxy 分类）、`coreLog.ts`（内核原始日志行级别推断，LogsPage 内核日志视图使用）、`windowLayout.ts`（窗口尺寸/模式）。
- `App.css` — 单文件 ~7.6k 行，按 `/* —— 段落 —— */` 横幅分节（tokens → shell → topnav → page → nodes → …）；玻璃材质 = 半透明 rgba + `backdrop-filter` + 左上光源 `::after`；专业窗口固定 960px 宽（网格断点据此调）。

## 7. 常见修改场景 → 去哪里改

| 需求 | 位置 |
|---|---|
| 新增设置项 | `domain/settings.rs`（`AppSettings`）→ `storage/store.rs`（迁移如需）→ `config/builder.rs` **和/或 `config/xray.rs` / `config/mihomo.rs`**（生成如需，多内核都要考虑）→ `src/types.ts`（`AppSettings`）→ 页面 UI + `i18n/messages.ts` 双语 |
| 新增 command | `src-tauri/src/commands/<域>.rs` → `commands/mod.rs` re-export → `lib.rs` `generate_handler![]` 注册 → `src/api.ts` 加封装 |
| 修 UWP/微软商店无法访问本机代理 | `commands/proxy.rs::enable_uwp_loopback` + `uwp_loopback.rs`（一次 UAC、逐包 `CheckNetIsolation LoopbackExempt`）；只追加当前用户豁免，不清空、不自动改系统代理 |
| 新增订阅格式/协议解析 | `src-tauri/src/subscription/`（clash/singbox/uri/manual）+ `domain/node.rs`（新协议记得看 `Protocol::xray_supported`/`mihomo_supported` 与 `supports_node`） |
| 改 sing-box 配置生成 | `config/builder.rs`（路由/inbound/outbound）、`config/dns_build.rs`（DNS） |
| 改 Xray 配置生成 | `config/xray.rs`（改动后用 `xray run -test -c` 手工验证，失败退出码 23；副进程配置 `build_xray_sidecar_config` 有专属 live 测试） |
| 改 mihomo 配置生成 | `config/mihomo.rs`（Clash YAML；改动后跑单测 + `cargo test --lib config::mihomo::tests::live_config_validates -- --ignored` 用真 mihomo `-t` 验证） |
| 改副进程委托（多核模式） | `runtime.rs::compute_sidecar_plan`（计划，按 kind 分组）+ `config/builder.rs`（`BuildOptions.sidecar`/`SidecarPlan`/`SidecarPort`）+ `config/xray.rs::build_xray_sidecar_config` / `config/mihomo.rs::build_mihomo_sidecar_config`（两副配置）+ `config/write.rs`（`xray-sidecar.json` / `mihomo-sidecar.yaml`）+ 设置项 `multi_core_*`/`protocol_cores`（`commands/config.rs::update_settings`，core 值限 xray/mihomo）+ UI `SettingsPage` 多核模式 tab；详见 §9.20 |
| 改规则集逻辑 | `domain/rule.rs`（模型）+ `config/builder.rs`（sing-box 编译）+ `config/xray.rs`（Xray 映射）+ `config/mihomo.rs`（mihomo 映射）+ `commands/rules.rs` + `src/pages/RulesPage.tsx` |
| 改代理链 | `domain/chain.rs` + `storage/store.rs` + `config/builder.rs` + `commands/chain.rs` + `services/chain_diag.rs` + `src/pages/ChainPage.tsx`；Xray/mihomo 必须保持安全降级 |
| 改内核启动参数/生命周期 | `core/manager.rs` + `core/kind.rs`（kind 相关差异集中在 kind.rs） |
| 加文案 | `src/i18n/messages.ts` 的 `en` 和 `zh` **都要加** |
| 加页面 | `src/pages/` + `App.tsx` lazy 导入 + `NavKey`（types.ts）+ `TopNav` + i18n `nav.*` |
| 改样式 | `src/App.css` 对应段落；新主题色变体在 `theme/accents.ts` |
| 加托盘功能 | `src-tauri/src/tray.rs` |
| 改测速 | `services/latency.rs` + `src/api.ts`：节点页「测真实延迟」= `test_nodes_latency`（内核运行时走 Clash delay API 经真实代理链路，unified delay 双探测取第二次）；「Ping 测试」= `ping_nodes_latency`（纯 TCP 直连、并发 30、内核运行时也不经内核；QUIC-only 协议报 unsupported）；智能选路的排序预筛 = `probe_nodes_ranked`（TCP ping + QUIC-only 内核兜底，见 §5.1）。TCP 直连只反映可达性，会漏报 REALITY/Vision 这类「TCP 活但代理死」的节点——故智能切换的出口巡检与候选验证一律用内核 URL 探测。**三个批量测速 command 均带必填 `on_result: Channel<LatencyResult>`**（api.ts 用 `@tauri-apps/api/core` 的 `Channel` 封装，调用方没有回调也给静默 channel）：后端每个探测完成即推送，前端（NodesPage/SimpleServersPage）按 rAF 合帧逐节点就地刷新；前端 ids 经 `list_node_ids(query, sort_mode)` 按当前显示排序下发，后端 `load_nodes_in_display_order` 保持该顺序起测；手动测速一律不读缓存（`use_cache=false`，结果仍写回），共享探测缓存 TTL 成功 30s / 失败 15s（2026-08） |
| 改内核下载/资产 | `core/download.rs` + `core/assets.rs` + `scripts/fetch-bundled-*-<平台>` 脚本 + `tauri.*.conf.json` resources 四处联动；给内核新增运行时依赖时记得挂进 `assets.rs::prefetch_runtime_assets`（下载后即时预取，§5.5/§9.22） |
| 打 Windows 便携版 | `scripts/build-windows.ps1 -Bundle portable`（zip 组装逻辑在此脚本；Rust 侧便携行为集中在 `src-tauri/src/portable.rs`，见 §9.19） |
| 重大架构 / 模块 / 流程变动 | **同步更新本文档对应章节**（规则见 §0） |

## 8. 构建细节与产物

- **版本号**：当前应用版本为 `1.0.28`。`scripts/check-fixed-version.ps1` 与 GitHub Actions 同时校验 `package.json`、`Cargo.toml`、`Cargo.lock` 三处一致；发版标签使用 `v1.0.28`，版本变更时必须同步更新这三处、校验脚本和 Actions 标签条件。
- **产物路径**：DMG → `src-tauri/target/<aarch64|x86_64>-apple-darwin/release/bundle/dmg/`；Windows → `src-tauri/target/release/bundle/nsis/`（或 `.../msi/`、`.../portable/Satelite_1.0.28_x64_portable.zip`）。GitHub Actions 会上传安装包与便携版；`v1.0.28` 的 Release 同时附带二者。
- **Rust 测试布局**：集成测试 `src-tauri/tests/parse_subscription.rs`（fixtures 在 `tests/fixtures/`：clash yaml ×2、singbox json ×1）；`download_core_live.rs` 为 `#[ignore]` 真网测试；单测散落各文件 `#[cfg(test)]`。
- **换行符**：`.gitattributes` 规定源码 eol=lf、`.ps1/.bat/.cmd` 为 CRLF。
- **内核版本**：macOS 预取脚本默认 sing-box v1.13.18，Windows v1.13.15，两者独立演进，升级时分别改脚本；Xray 各平台统一 v26.3.27（`scripts/fetch-bundled-xray-*` + `core/kind.rs::fallback_version` 两处同步）；mihomo 各平台统一 v1.19.30（`scripts/fetch-bundled-mihomo-*` + `core/kind.rs::fallback_version` 两处同步）。

## 9. 约定与坑（agent 必读）

新增约定（2026-09-12）：节点排序只更新 `AppStore.node_order`，使用指针事件并保留虚拟列表、隐藏节点槽位，不能触发代理切换；破坏性确认必须 `await confirmAction`，禁止全局 `window.confirm`。规则集 `node_ids` 两个及以上为指定节点池，单节点仍兼容 `node_id`；Mihomo 原生订阅策略优先，仅无原生策略时的远程分类采用本地指定节点池。导入跳过报告仅显示来源类型，不复制订阅地址，发布报告前检查节点名与错误详情。前端确认回归由 `scripts/test-confirm-action.mjs` 执行，Rust 测试及客户端构建只在 GitHub Actions 运行。


新增约定（24）：Windows UWP 回环操作是显式的设置页动作，不绑定系统代理开关。`enable_uwp_loopback` 仅枚举当前用户 AppContainer 映射并追加 `LoopbackExempt`，通过 UAC 启动的同 exe helper 在 Tauri 初始化前执行；不可改成清空豁免，也不要把它误认为分流规则或 TUN。

1. **Clash API 客户端禁用 `reqwest::blocking`** — 嵌套 Tokio runtime 会在 Tauri async worker panic；用 `ureq`（`api/clash_api.rs` 文件头有说明）。reqwest 仅用于异步下载内核。
2. **`resources/bin/**/sing-box*`、`xray*`、`mihomo*`、`*.dat`、`wintun.dll`、`libcronet.dll`、`resources/rule-sets/*.srs`、`mihomo-geodata/` 不入库** — 本地没有属正常，dev 首次运行自动下载。
3. **`BUILTIN_REMOTE_RULE_SETS`（`domain/rule.rs`）与 `scripts/fetch-bundled-rule-sets.sh` 必须同步**；内置 3 条的 Xray geosite 映射在 `config/xray.rs`（`builtin_remote_xray_rule` + DNS 分类处）、mihomo 映射在 `config/mihomo.rs`（`builtin_remote_mihomo_rule` + DNS 分类处），改 id 时多处联动。
4. **i18n 双语强约束** — `messages.ts` 中 `zh` 的类型是 `Record<MessageKey, string>`，漏键编译失败。
5. **前端↔后端类型手工同步** — `src/types.ts` 与 `domain/*` 无代码生成；改 Rust 序列化结构记得同步 TS（部分 invoke 同时发 camelCase+snake_case 参数以兼容，见 `api.ts`）。
6. **单窗口** — 无多窗口 API 用法；窗口可调性（2026-09）：pro 可缩放但下限=设计尺寸 960×720（zoom 只放大不缩小），simple 下限 320×480；两者均可自由放大、无上限，UI 经 `useViewportScale` 等比缩放（拖拽实时生效，首次应用不播过渡动画）。尺寸持久化**双轨**：前端 localStorage（模式切换恢复，`watchWindowSize` 读 Tauri `innerSize` 而非 `innerWidth`——zoom 会扭曲 DOM 测量值）+ Rust 侧 `data/window_size_<mode>`（隐藏进托盘/退出时捕获、最大化跳过；托盘重建 `show_main` 与冷启动 `restore_main_window_size` 据此让窗口**出生即目标尺寸**，避免唤醒/启动后再拉大的动画）。
7. **平台差异** — 系统代理 `proxy/windows.rs|macos.rs`（Linux 用 stub）、TUN 提权 `core/elevate.rs`（Win）与 `core/macos_auth.rs`、进程绑定 `core/job.rs`（仅 Win）。改平台行为时注意 cfg 分支。
8. **HTML5 拖拽在 Tauri WebView 不可靠** — 排序一律用 `useRulesetDragSort` 模式（指针事件手写）。
9. **页面切换 = 重挂载**（`key={nav}`）— 页面自身状态不跨切换保留；跨页面共享靠 `api.ts` 模块级快照（peek/keep）。
10. **规则变更应用是防抖+串行**（`rule_apply.rs` 500ms 合并）— UI 事件 `rule-set-apply-status` 回报结果，不要假设保存即重启完成。
11. **store.json 解析失败会拒启**（防覆盖用户新 schema 数据）；未知字段保留在 `retained_*` 写回。改存储结构时保持向后兼容 + `schema_version` 迁移。
12. **窗口关闭默认进托盘**；真正退出需 `exit_allowed`（`state.is_exit_allowed()`），退出时 `shutdown_runtime()` 停内核清代理。
13. **三内核配置生成相互独立** — `config/builder.rs`（sing-box）/ `config/xray.rs` / `config/mihomo.rs` 不共享生成代码，只共享 domain 模型与 `BuildOptions`；改路由/协议/DNS 语义时**三边都要改**并各跑单测。
14. **Xray 无 Clash API** — 无逐连接数据/热切节点/delay API：切节点与规则变更=重启进程（`select_current_node_serialized` 返回 restart_needed）；连接三页面在 Xray 下为空态；smart_switch 禁用。kernel 自动选路的首页节点同步走 `XrayMetrics::dominant_outbound_tag`（Xray 无选点 API——用 `/debug/vars` 的逐 outbound 计数器增量推断 balancer 当前选中的节点，空闲轮询保持上次选择）。流量统计靠 metrics `/debug/vars`（`api/xray_metrics.rs`）。Xray/mihomo 模式下节点列表**后端过滤**不支持协议的节点（`list_all_nodes`/`list_nodes_page`/`list_node_ids`，协议判定在 `Protocol::xray_supported`/`mihomo_supported`，节点级判定（Xray 的 REALITY 传输组合、mihomo 的 ss+shadow-tls）统一在 `CoreKind::supports_node`），切回 sing-box 即恢复显示；首页"指定配置"的自写 sing-box 配置项在 Xray/mihomo 下置灰。
15. **Xray 资产依赖** — `geosite:`/`geoip:`（含 `geoip:private`）需要 geosite.dat/geoip.dat（bundled 或运行时下载，`core/assets.rs::ensure_geodata`）；Windows TUN 需要 wintun.dll（Xray zip 不带）。缺资产时 Xray 启动会失败，报错要可读。
16. **`.srs` 规则集是 sing-box 专有** — Xray/mihomo 生成器跳过用户自建远程 `.srs` 集（内置 3 条走 geodata 映射）；`srs.rs` decompile 固定用 sing-box 二进制。Xray/mihomo 模式下 RulesPage 的内置 3 条显示为 geodata 来源卡（Xray：matcher + Loyalsoldier dat；mihomo：MetaCubeX mmdb/GeoSite.dat），"更新"走 `refresh_geodata(kind)` 重下 geodata 而非 `.srs`。
17. **mihomo 特有约定** — ① Clash YAML 配置写 `config/active.yaml`（JSON 系共用 active.json，互不混用）；启动参数 `-f <abs> -d <data>/mihomo`（config 必须绝对路径）。② geodata 在 `<data>/mihomo/`：`Country.mmdb`（MaxMind）+ `GeoSite.dat`（MetaCubeX mrs，**精确大小写**）——与 Xray 的 bin/geosite.dat 同名不同格式绝不能共目录；缺失时 mihomo 自带的下载会经由未启动的代理 dial 而超时，GEOIP/GEOSITE 规则直接让内核退出，故启动前必须 `ensure_mihomo_geodata`（下载内核时已由 `prefetch_runtime_assets` 预取，此处为兜底）。③ 协议面：mihomo（标准 Clash Meta + uTLS）支持 REALITY/Vision 全组合与全部 vmess 传输，仅 Naive/Tor/独立 ShadowTls 与 ss+shadow-tls 组合被 `supports_node` 过滤。④ `find-process-mode` 真实生效，已接 `AppSettings.find_process`（strict/off）。⑤ DNS 支持 `system` 解析器（Local 分类与 dns_final=local 直用）；Windows TUN 用 `bin/wintun.dll`（与 Xray 共用）。⑥ Clash API 全兼容：热切节点/连接监控/delay 测速/智能切换与 sing-box 同款复用（组名恒 `proxy`，kernel 模式它就是 url-test 组）。注意 mihomo 的 `/connections` chains 是完整 `[节点, 组]`（state 里的 "proxy"→当前节点名解析对 mihomo 无害）。
18. **三内核 DNS 语义对照（改 DNS 时逐项核对）** — 池与兜底已统一（2026-08 重构）：① **共享解析池**：`domain/dns.rs` 的 `REMOTE_DNS_POOL`（1.1.1.1+8.8.8.8 DoH）/ `DOMESTIC_DNS_POOL`（223.5.5.5+119.29.29.29 明文 UDP）是三生成器唯一真源，切内核不换解析服务器。发射按各内核原生能力：mihomo 并发竞速整池、Xray 池内顺序回退（第二远程条目无 domains=纯池内备援）、sing-box 规则只指向单 tag（无竞速）故只发 pool[0]。② **`dns_final`（DNS 页「默认解析」）是唯一兜底**：mihomo `nameserver`=final 池、**不写 `fallback` 槽**（mihomo fallback-filter 语义会对未分类境外域名发明文直连查询、且偏好其答案——曾构成 DNS 泄露）；Xray 主服务器（index 0）=final 池、其余池全部 `skipFallback`（只应答自己的分类域名，无跨池回落，**永不追加 localhost 系统解析**——原 `leak_protect` 开关和隐式 localhost 逃生通道已移除，字段仅保留存储兼容）；sing-box `dns.final`=final 池（本就无跨池机制）。③ 远程 DNS 经代理出站：三内核均为 **DoH over TCP 经代理**（sing-box `detour:"proxy"` / Xray dns-module 经主出站 / mihomo `#proxy` 尾缀）。**Xray 勿改回明文 UDP**——UDP-less 节点（socks5 无 UDP ASSOCIATE，如 ssh -D）会让远程 DNS 必挂、域名被透传给出口侧解析，测试站判为 DNS 泄露（实战事故）。Direct 出站模式例外，均直连。④ 节点域名解析：sing-box 用 `route.default_domain_resolver`（TUN 下=国内明文，非 TUN=系统）；mihomo 用 `proxy-server-nameserver`（国内明文池）；Xray 无等价物但实测未复现问题，出现「切 Xray 后节点解析失败」再加固。
19. **Windows 便携版约定（`src-tauri/src/portable.rs`）** — exe 旁存在 `portable.flag` 即便携模式：**exe 目录 = 数据根**（`data/`、`config/`、`bin/`、`logs/`、`mihomo/`、`remote-rule-sets/`、`webview/` 全在 exe 旁，不写 AppData）。① **禁止直连 `app.path().app_data_dir()`**——新增代码一律走 `portable::resolve_app_data_dir(&app)`（存量 4 处泄漏已收敛：`remote_rule_auto.rs`×2、`commands/rules.rs`、`lib.rs::set_ui_mode_pref`）；`AppState.app_data_dir` 锚点在 `lib.rs` setup 早已走便携覆盖。② **WebView2 用户目录必须在两条创建路径同时重定向**：配置窗口经 `portable::patch_context`（启动前把 `windows[].create` 置 false，setup 里 `build_main_window` 用 `.data_directory()` 重建——Tauri 配置窗口先于 setup 创建、且 conf 的 `dataDirectory` 只能锚定在 `%LOCALAPPDATA%`，无法走配置）；托盘重建窗口在 `window_ctrl::show_main`。漏一边会出现双 WebView 档案。③ `resource_dir()` Windows 上恒为 exe 目录，便携 zip 的 `resources/` 布局与安装版一致，`core/paths.rs` 候选链零改动。④ 便携与安装版共用 identifier → single-instance 互斥，不可同时运行；深链 HKCU 每次启动用 `current_exe` 重写（移动目录自愈），开机自启动 Run 键是绝对路径（移动目录后需重开）。⑤ zip 组装在 `build-windows.ps1 -Bundle portable`：`tauri build --no-bundle` 出 exe，resources **按当前生效 conf 的 `bundle.resources` 清单自拷**（与安装包内容自同步，勿在脚本里硬编码文件列表）。
20. **副进程委托 / 多核模式（`settings.multi_core_enabled` + `protocol_cores`，2026-08；2026-09 泛化为双副进程并接入 masque）** — sing-box 固定主监听（mixed/TUN/Clash API/诊断全在主核），多核 tab（Settings「多核模式」，位于代理链之后）里把协议钉到 Xray 或 mihomo 的，其节点经 loopback socks 交给对应副进程转发（**三核并存**：vmess→Xray + masque→mihomo 可同时委托）。① **仅生成配置 + `core_type=singbox` 模式生效**；`set_core_type` 切到其他内核时经 `enforce_multi_core_scope()` **自动关闭**（`protocol_cores` 钉选保留，切回 sing-box 重新打开开关即恢复）；`update_settings` 拒绝在非 sing-box 主核下启用（清洗器只放行 `core=="xray"|"mihomo"`）；mihomo/Xray 主模式与 custom 配置一律无副进程。② **tag 不变是设计核心**：委托节点在 sing-box 侧仍是 `node-<id16>` 只是 `type:"socks"` 指向 `127.0.0.1:<基址+i>`——selector/规则钉定/smart 池/Clash 热切/delay 测速零改动照常工作；改这里务必保住该不变量。③ 两副进程每节点一个独立 loopback mixed 入站（`in-sc-<port>`）：Xray 路由按 `inboundTag→outboundTag` 1:1 派发，mihomo 用 listener `proxy:` 字段按监听器钉出站（等价语义，`udp: true`）；**端口为单一连续索引空间**（base+i 对全部候选混排，两副进程不可能撞端口）；上限 1024 个（`SIDECAR_MAX_NODES`），超限/目标内核 `supports_node` 不过（如 REALITY+ws 给 Xray）/被 chain hop 直连钉定/WireGuard/候选端口撞上保留集（mixed/api/extra/DIAG 26486，命中即跳过且**索引照常推进**）的节点**自动回退原生出站**并记告警——masque 回退原生=被过滤（sing-box 无 masque 出站，见 §9.21），日志带「钉到 mihomo 或切内核」指引。④ 启动序=主核 health OK → 按计划中出现的 kind 逐个写副配置（`xray-sidecar.json` / `mihomo-sidecar.yaml`，绝不写 active.\*）→ 起副进程；计划非空时**启动前仅预检对应内核二进制存在**（缺失必须前置报错而非半启动）；副端口**不做逐端口 lsof 预检**，残留占用交给 `start_with_ports` 内的 `ensure_ports_free` 清理，真实 bind 冲突以副进程 FATAL 浮出→整体回滚（停主核+已启动的另一副进程）。停/重启/退出先停全部副进程；watchdog 对每个副进程独立预算（`SidecarWatch`）。⑤ 两份副配置刻意无 DNS/geodata/api/metrics/tun——mihomo 副进程 `-t` 不建网卡可正常预校验、无需 `ensure_mihomo_geodata`；live 验证跑 `cargo test --lib config::xray::tests::live_sidecar_config_validates -- --ignored` 与 `config::mihomo::tests::live_mihomo_sidecar_config_validates -- --ignored`。`protocol_cores` 只存实际委托行（`core=="xray"|"mihomo"`），未列出的协议跟随主内核；**UI 按协议支持面开放目标**——双方都支持的协议（vmess/vless/ss/trojan/hy2/socks5/http）可选 Xray 或 mihomo（如 hy2 钉 mihomo 即经 mihomo 副进程转发，与 masque 同路），masque 仅 mihomo 且其「auto」显示「未启用」（未钉选=节点被过滤，无原生出路）；WireGuard 行维持 Xray 标签以匹配计划行为（endpoint 形态、`compute_sidecar_plan` 一律排除委托）。
21. **未知传输 = 解析期跳过，绝不静默降级；xhttp 是唯一例外（2026-08）** — `Transport` 枚举 = Tcp/Ws/Grpc/Http/HttpUpgrade/**Xhttp{path,host,mode,extra}**；kcp/splithttp(=xhttp 别名) 之外的未知 `network`/`type` 一律报错 → 节点进 `skipped`（原因 `unsupported transport: <name>`）。曾因 `_ => Some(Transport::Tcp)` 兜底，vless+xhttp 被静默降级成 vless+tcp——能进库能生成但永远连不上。**xhttp 的内核语义**：Xray 独有（`streamSettings.network="xhttp"` + `xhttpSettings{path,host,mode,extra}`，mode 缺省 auto；**REALITY+xhttp 合法**；TLS 下 auto 归一为 packet-up=CDN 兼容档，无 alpn 时内核默认注入 `["h2","http/1.1"]`，均经 v26.3.27 源码核实）；`extra` 为 XHTTP 调优 JSON 对象——分享链 `extra=` 按 v2rayN 惯例 base64url 解码（裸 `{...}` 也收），clash `xhttp-opts.extra` 为裸 JSON，解析时必须是合法 JSON 对象否则丢弃（Xray 对坏 extra 整配置拒载，生成器二次校验兜底）。sing-box 无此传输——`node_to_outbound_tagged` 遇 Xhttp 节点报错（带过滤提示），该节点**从本次生成的配置中被过滤**并逐节点记 warn（`build_singbox_config` 的 errors 留痕），节点仍保留在库与列表中（`SingBox.supports_node` 不按传输拒绝）；mihomo 经 `Mihomo.supports_node` 过滤。**h2/http 传输与 xhttp 相反方向：Xray v26 已在配置层移除**（`network:"http"` 拒载），Xray 生成期报错跳过 + `CoreKind::supports_node(Xray)` 列表过滤，sing-box/mihomo 原生可用。**委托与否完全跟随用户的多核协议钉选**——`compute_sidecar_plan` 无 per-transport 特例，vless 钉到 Xray 时 xhttp vless 节点随协议委托，未钉则在纯 sing-box 配置中被过滤。总模型：**导入的节点全部入库保留，生成配置时按当前内核情况过滤不支持的**（masque 协议在 sing-box 下同款：`node_to_outbound_tagged` 报错过滤并指引钉到 mihomo 副进程/切内核，见 §9.20③；sing-box 列表层保持可见——`CoreKind::supports(SingBox)` 恒 true 是有意的，否则用户看不到要钉选什么）。解析面三处（uri.rs vless/vmess/trojan、clash.rs `network: xhttp|splithttp`+xhttp-opts、manual 表单）都收 xhttp（manual 表单无 mode/extra 字段，编辑会回落默认值）；sing-box 自写配置导入不含它。给新传输加解析时同步这些 match。`skip-cert-verify` 在 Xray 侧强制忽略（Xray ≥26 无 allowInsecure，输出即拒载），委托节点证书无效会连不上，属预期。
22. **命令线程模型：主线程禁阻塞（2026-08 卡死事故修复）** — Tauri 2 同步命令跑在主线程（官方文档："Commands without the async keyword are executed on the main thread"），主线程被阻塞 = 事件循环停转 = 窗口「未响应」。而 `state.rs::restart_proxy` 在**整个内核启动期间持有 store+runtime 两把锁**（含 mihomo geodata 首次下载、`-t` 预检、6–10s 健康等待）。实战事故：切 mihomo（首次缺 geodata 直连 GitHub 慢下载）时，LogsPage 每 1.2s 轮询的 `get_core_log_tail` 在主线程阻塞等 `lock_runtime()`，整个 UI 卡死到启动结束。**约定**：① 凡碰 store/runtime 锁或做文件/网络 IO 的 command 一律标 `#[tauri::command(async)]`（同步函数体改跑异步运行时，不占主线程；已转 52 处）；该属性要求返回值是 `Result`（宏编译期检查），非 Result 的命令（`get_lan_ip`/`diagnose_network`）必须保持极轻。② `get_proxy_status` 的 try_lock+缓存回退是另一套防护样板，继续保留。③ 新增 command 默认加 `(async)`；重型异步命令（`set_core_type`/`start_proxy` 等）沿用显式 `async_runtime::spawn_blocking` 模式。④ mihomo geodata 下载超时 30s（曾 120s×2 文件放大持锁窗口，`core/assets.rs`）。⑤ **运行时依赖在内核下载阶段即预取**：`download_core` 安装成功后调 `assets::prefetch_runtime_assets`（Xray→geodata、mihomo→geodata、两者 Windows→wintun；走 `current_download_proxy` 同款代理，失败仅 app_log warn，进度事件 stage=`assets` 前端显示「正在获取运行时资源」），启动时的 `ensure_*` 保留为兜底（bundled/存量安装用户不走下载路径）。
23. **Linux WebKitGTK 渲染器兜底（2026-09 Ubuntu 26.04/Wayland 闪退修复）** — WebKitGTK ≥2.42 的 DMA-BUF 渲染器在部分 Wayland/Mesa/NVIDIA 栈上创建 surfaceless EGL display 得到 `EGL_BAD_ALLOC` 并在 Web 进程直接 abort（应用闪退、stderr 仅剩 `Could not create surfaceless EGL display: EGL_BAD_ALLOC. Aborting...` 一行）。`main.rs::apply_webkitgtk_workarounds` 在一切 GTK/WebKit 初始化**之前**默认设 `WEBKIT_DISABLE_DMABUF_RENDERER=1`（用户显式设置过则不覆盖）；仍闪退的用户可再加 `WEBKIT_DISABLE_COMPOSITING_MODE=1`（强制软渲染）。启动日志里 `libgvfscommon.so: undefined symbol` / `Failed to load module: libgvfsdbus.so` 是 AppImage 打包的 GLib 旧于系统 gvfs 模块所致的**无害警告**（GIO 跳过该模块继续跑），不要误判为崩溃原因。
24. **后台引擎禁止同步阻塞在 async 任务里；超时救不了 mid-poll 阻塞（2026-09-13 智能切换引擎三连冻结事故）** — 事故：smart_switch 引擎三次在同一位置静默死亡（最后一条日志=巡检 trace，此后任何级别日志消失、死出口永不切换），期间 store 锁、内核、UI 全部正常。完整机理有两层：① `app_log::push` 曾在**调用者线程**同步 `eprintln!` 镜像 stderr——Windows ConHost QuickEdit（在控制台点击/选中文字）会暂停管道输出，写满后 `eprintln!` 永久阻塞，冻住恰好执行到日志行的任务；② **tokio 超时只在 await 点生效**——future 在 poll 中途阻塞于同步调用（等锁/挂死的 syscall）时会占死所在 worker，`timeout(...)` 包同一个 future **根本不会触发**（wrapper 无法被重新 poll），因此「加了硬超时」对这类卡死是无效的。**修复与约定（四层防护，缺一不可）**：① stderr 镜像只存在于日志 writer 线程（`WriterMessage::Entry` 分支内、落盘与 ack 之后；ack 先于镜像，调用方最多等自身 `PERSIST_ACK_TIMEOUT`）；② **每轮引擎工作 spawn 为独立子任务再由监督者 await**（`smart_switch::supervise_round`，用 `tokio::spawn` 以便保留句柄）——子任务 mid-poll 阻塞只搁浅子任务自身，监督者的 timer 在别的 worker 上照常触发；超时后 **`handle.abort()`**（在 await 点挂着的子任务可被取消，同步阻塞中的不可取消但也不再无感堆积），放弃该轮并 warn，循环永续；panic 也经 JoinError 浮出；轮次带 `tick timing: gates/patrol/…` 分段计时与 `probe_coalesced` 的 `slow probe: key_wait/permit_wait/probe` 排队诊断（>5s 才记）——下次卡轮可直接定位耗时层；③ **引擎热路径一律 try-lock**（`AppState::try_lock_store/try_lock_runtime/try_with_store_mut`）：锁竞争跳过本轮（60s 限流日志 `round skipped: … lock busy`）而不是排队冻死 worker——卡死的锁持有者最多让引擎降级，不会杀死引擎；锁 guard 一律块作用域包裹（let-else + drop 的写法会让 rustc 认为 guard 跨 await 存活，future !Send 编译失败）；④ **空转原因限流可见**（`engine idle: core transitioning / core not running`，60s 一次）——悬挂的 core_transitioning 标志（守卫持有者阻塞即悬挂）从此与「引擎死了」可区分；`begin_core_transition`/guard Drop 各有一条 debug 日志可追谁拿了没放。新代码要打日志一律走 `app_log::*`，**绝不**在后台任务里直接 eprintln/print；后台循环里的同步锁/IO 要么 try-lock+跳过、要么整体 spawn 成被监督的子任务。
