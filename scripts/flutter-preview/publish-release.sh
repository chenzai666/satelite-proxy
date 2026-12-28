#!/usr/bin/env bash
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF_NAME:-}" == flutter-preview ]]
[[ "${RELEASE_RUN:-}" =~ ^[0-9]+$ ]]

stage="$(mktemp -d "$RUNNER_TEMP/satelite-preview-publish.XXXXXX")"
run="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RELEASE_RUN")"
jq -e --arg repo "$GITHUB_REPOSITORY" '
  .head_repository.full_name == $repo and .head_branch == "flutter-preview" and
  .status == "completed" and .conclusion == "success" and
  (.path == ".github/workflows/flutter-preview.yml" or .path == ".github/workflows/build-windows.yml") and
  (.head_sha | test("^[0-9a-f]{40}$"))' <<< "$run" >/dev/null
test_sha="$(jq -r .head_sha <<< "$run")"
jobs="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$RELEASE_RUN/jobs")"
jq -e '
  any(.jobs[]; .conclusion == "success" and
    any(.steps[]; .name == "采集可见桌面窗口的真实进程内存" and .conclusion == "success") and
    any(.steps[]; .name == "验证 Windows 系统代理、TUN 和退出恢复" and .conclusion == "success") and
    any(.steps[]; .name == "构建并验证 Flutter Windows 安装包" and .conclusion == "success"))
' <<< "$jobs" >/dev/null

gh run download "$RELEASE_RUN" --repo "$GITHUB_REPOSITORY" \
  --name "satelite-flutter-windows-x64-$test_sha" --dir "$stage/package"
gh run download "$RELEASE_RUN" --repo "$GITHUB_REPOSITORY" \
  --name "satelite-flutter-memory-$test_sha" --dir "$stage/report"

cd "$stage"
cmp package/build.json report/build.json
version="$(jq -er '.preview_version | select(test("^[0-9]{1,4}\\.[0-9]{1,4}\\.[0-9]{1,4}$"))' package/build.json)"
tag="flutter-preview-v$version"
sha="$(jq -er --arg version "$version" '
  select(.flutter_exe == "satelite_flutter.exe" and .preview_version == $version)
  | .source_commit | select(test("^[0-9a-f]{40}$"))
' package/build.json)"
if [[ "$version" == 0.2.3 || "$version" == 0.2.4 || "$version" == 0.2.5 || "$version" == 0.2.6 || "$version" == 0.3.0 || "$version" == 0.3.1 || "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
  jq -e '.service_status_verified == true' package/build.json >/dev/null
  jq -e '.service_selection == true and .service_request_validation == true' report/backend-smoke.json >/dev/null
fi
if [[ "$version" == 0.2.4 || "$version" == 0.2.5 || "$version" == 0.2.6 || "$version" == 0.3.0 || "$version" == 0.3.1 || "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
  jq -e '.ip_request_validation and .node_batch and .file_refresh and .live_profile_apply' \
    report/backend-smoke.json >/dev/null
fi
if [[ "$version" == 0.2.5 || "$version" == 0.2.6 || "$version" == 0.3.0 || "$version" == 0.3.1 || "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
  jq -e '.dashboard_cards and .network_settings and .dns_hosts_settings and .rules_chains_settings and .core_settings' \
    report/backend-smoke.json >/dev/null
fi
if [[ "$version" == 0.2.6 || "$version" == 0.3.0 || "$version" == 0.3.1 || "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
  jq -e '.desktop_mode_persisted and .node_editor and .diagnostics_bridge' \
    report/backend-smoke.json >/dev/null
  jq -e '.portable and .installed and .source_unchanged and .locked_source_refused
    and .external_path_rolled_back and .existing_preview_preserved and .normal_backend_read
    and .live_preview_refused' report/migration.json >/dev/null
fi
if [[ "$version" == 0.4.4 || "$version" == 0.4.5 || "$version" == 0.4.6 || "$version" == 0.4.7 || "$version" == 0.4.8 || "$version" == 0.4.9 ]]; then
  jq -e '.service_status_verified == true' package/build.json >/dev/null
  jq -e '.application_logs_survived_start_stop and .application_logs_restored_after_reopen
    and .application_logs_clear_persisted and .service_selection and .service_request_validation
    and .ip_request_validation and .node_batch and .file_refresh and .live_profile_apply
    and .dashboard_cards and .network_settings and .dns_hosts_settings and .rules_chains_settings and .core_settings
    and .desktop_mode_persisted and .node_editor and .diagnostics_bridge' report/backend-smoke.json >/dev/null
  jq -e '.portable and .installed and .source_unchanged and .locked_source_refused
    and .external_path_rolled_back and .existing_preview_preserved and .normal_backend_read
    and .live_preview_refused' report/migration.json >/dev/null
fi
if [[ "$version" == 0.4.5 || "$version" == 0.4.6 || "$version" == 0.4.7 || "$version" == 0.4.8 || "$version" == 0.4.9 ]]; then
  jq -e 'any(.jobs[]; .conclusion == "success" and any(.steps[];
    .name == "验证 Mihomo 地理数据库路径" and .conclusion == "success"))' <<< "$jobs" >/dev/null
  jq -e --arg backend "$(jq -er .backend_exe_sha256 package/build.json)" '
    .passed and .started and .geoip_cn_loaded and .backend_exited and .core_exited
    and .windows_proxy_unchanged and .backend_sha256 == $backend
  ' report/mihomo-path-smoke.json >/dev/null
fi
if [[ "$version" == 0.4.6 || "$version" == 0.4.7 || "$version" == 0.4.8 || "$version" == 0.4.9 ]]; then
  jq -e 'any(.jobs[]; .conclusion == "success" and any(.steps[];
    .name == "验证订阅辅助端口自动避让" and .conclusion == "success"))' <<< "$jobs" >/dev/null
  jq -e --arg backend "$(jq -er .backend_exe_sha256 package/build.json)" '
    .passed and .backend_sha256 == $backend and .mixed_port == 2080 and .api_port == 2090
    and .original_subscription_port == 50186
    and (.chosen_subscription_port | type == "number" and . > 0 and . <= 65535 and (IN(2080, 2090, 50186) | not))
    and .mixed_socks_usable and .api_authenticated
    and .profiles_import_url and .profiles_refresh and .subscription_rejects_unauthenticated
    and .held_listener_untouched and .windows_proxy_unchanged and .backend_exited and .core_exited
  ' report/subscription-port-smoke.json >/dev/null
fi
if [[ "$version" == 0.4.7 || "$version" == 0.4.8 || "$version" == 0.4.9 ]]; then
  jq -e '.xray_compat_version == "26.12.22"' package/build.json >/dev/null
fi
if [[ "$version" == 0.4.8 || "$version" == 0.4.9 ]]; then
  jq -e '.profiles_auto_refresh and .auto_backend_exited
    and .auto_subscription_revision_before == 0
    and .auto_subscription_revision_after == 1' report/subscription-port-smoke.json >/dev/null
fi
if [[ "$sha" != "$test_sha" ]]; then
  git -C "$GITHUB_WORKSPACE" fetch --no-tags --depth=1 origin "$sha" "$test_sha"
  git -C "$GITHUB_WORKSPACE" diff --exit-code "$sha" "$test_sha" -- flutter_ui src-tauri src index.html \
    package.json pnpm-lock.yaml vite.config.ts
fi
jq -e '.core_running == true and .test_traffic == true and .tray_hide_verified == true and .windows_proxy_unchanged == true' \
  report/environment.json >/dev/null
jq -e 'all(.overview, .nodes; .status == "page_verified" and .traffic.verified == true)' \
  report/comparison.json >/dev/null
jq -e '.system_proxy_applied and .system_proxy_restored and .tun_started and .tun_stopped and .exit_restored and .backend_exit_code == 0' \
  report/capture-smoke.json >/dev/null
for binary in satelite_flutter.exe satelite-proxy.exe; do
  if [[ "$binary" == satelite_flutter.exe ]]; then field=flutter_exe_sha256; else field=backend_exe_sha256; fi
  expected="$(jq -r --arg field "$field" '.[$field]' package/build.json)"
  printf '%s  %s\n' "$expected" "package/Satelite-Flutter-Preview/$binary" | sha256sum -c -
done

installer="Satelite_Flutter_${version}_Windows_x64_setup.exe"
portable="Satelite_Flutter_${version}_Windows_x64_portable.zip"
evidence="Satelite_Flutter_${version}_Windows_x64_memory.zip"
installer_sha="$(jq -er --arg sha "$sha" --arg version "$version" --arg filename "$installer" '
  select(.schema_version == 1 and .passed == true and .source_commit == $sha and .architecture == "x64"
    and .version == $version and .installer_asset == $filename and .install_exit_code == 0 and .uninstall_exit_code == 0
    and .checks.preview_data_retained == true and .checks.installed_payload_hashes == true
    and .checks.proxy_settings_unchanged == true)
  | .installer_sha256 | select(test("^[0-9a-f]{64}$"))
' report/installer-smoke.json)"
printf '%s  %s\n' "$installer_sha" "package/$installer" | sha256sum -c -
mv "package/$installer" "$installer"
find package report -type f -exec touch -t 202612010000.00 {} +
(cd package && find Satelite-Flutter-Preview build.json -type f | LC_ALL=C sort | zip -q -X "../$portable" -@)
(cd report && find . -type f | LC_ALL=C sort | zip -q -X "../$evidence" -@)
sha256sum "$installer" "$portable" "$evidence" > SHA256SUMS.txt
{
  cat <<'EOF'
Windows x64 Flutter 预览版提供安装 EXE 和便携 ZIP。安装包使用当前用户范围，安装后可从开始菜单打开。解压便携包后运行 `satelite_flutter.exe`，请保留整套文件。两种形式均使用各自程序目录中的 `preview-data`。

- 概览重新布局。出口 IP、节点名称、启停动效同卡呈现，实时流量与运行信息紧凑排布。
- 恢复粒子、经典、笑脸三种首页动效，提供标准、跟随系统、减少三个档位。
- 概览可切换规则、全局、直连。原生日志页支持应用与内核日志、级别、搜索和复制。
- 窗口关闭后收进托盘。点击托盘图标恢复界面，从托盘菜单退出并恢复 Windows 接管设置。
- 在概览选择关闭、系统代理或 TUN。TUN 需要 Windows 管理员授权。
- 代理配置、选点、内核启动与停止继续由 Rust 处理。
- 如需与旧版并排比较，请在任一时刻只让一个客户端接管系统代理或 TUN。

Windows CI 已检查安装、卸载及数据保留，另检查关窗后继续转发、系统代理和 TUN 的切换与退出恢复。

EOF
  if [[ "$version" == 0.2.2 || "$version" == 0.2.3 ]]; then
    cat <<'EOF'
配置可浏览、查看详情及在停核时选用，流量可过滤实时、历史和失败记录。侧栏有六个页面。外观提供深浅主题、强调色和独立辉光色。节点支持列表／网格、排序、收藏和复制分享链接。

EOF
  fi
  if [[ "$version" == 0.2.3 || "$version" == 0.2.4 ]]; then
    cat <<'EOF'
服务卡接入正式版同一套 Rust 检测。展开可查看 13 项服务，可重测单项或全部，也可选 1–4 项放在概览。每项按请求显示出口 IP、命中规则、策略链和证据来源。主请求与辅助请求各自显示结果。页面或窗口不可见时暂停自动复测，回到窗口后复用有效结果。

EOF
  fi
  if [[ "$version" == 0.2.4 ]]; then
    cat <<'EOF'
本轮继续迁移正式版交互。概览可查看完整 IP 信息，代理停止时查询直连出口，切换路线自动刷新。节点支持多选、批量测速、复制、删除和拖动排序。配置支持链接、文件和文本导入、单项刷新或刷新全部、混合模式和在线启用。配置变更通过正式版 Rust 逻辑生效，保留原配置来源及自动更新策略。

这仍是独立预览版。正式版的高级设置、节点编辑和旧版数据迁移继续按验收表核对。

EOF
  fi
  if [[ "$version" == 0.2.5 ]]; then
    cat <<'EOF'
概览恢复宽屏卡片布局，包括独立上传和下载、服务状态、接管与路由控制、内核、网络探测、启用订阅、系统端口、分类流量和活动。卡片读取实际运行数据。

设置恢复应用、端口、规则、链式代理、多内核、DNS、Hosts 和内核分区。配置继续用正式版 Rust 数据格式、校验和应用流程。Windows CI 验证运行中的网络设置保存及重启、DNS/Hosts、规则与节点池，以及安装包与便携包。

EOF
  fi
  if [[ "$version" == 0.2.6 ]]; then
    cat <<'EOF'
恢复简洁模式及独立窗口尺寸，节点表单使用正式版草稿结构和保存路径。补齐菜单、分段控件和页面的动效档位。内核路径使用常规 Windows 路径显示。

空预览目录首次启动可迁移正式安装版或便携版资料。正式版作为迁移来源，Flutter 使用独立副本。迁移前请从托盘退出旧版。

EOF
  fi
  if [[ "$version" == 0.3.0 || "$version" == 0.3.1 || "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
本轮全面对标 FlClash 重构 Material 3 视觉体系，并补齐正式版 1.0.46 剩余功能：

- 视觉升级：引入 `ColorScheme.fromSeed` Tonal 色阶与克制细描边卡片，新增深色纯黑（OLED）模式开关，重构紧凑侧栏、概览卡片、紧凑节点网格与双列配置卡，简洁模式同步升级。
- 专业节点页：新增按订阅 / 协议 / 地区分组与折叠记忆、独立 TCP Ping 与真实延迟测速、Mihomo 策略组入口、节点二维码分享及 `Ctrl+V` 剪贴板追加节点。
- 配置页：新增本地图片二维码扫描与 Windows 屏幕二维码扫描（离线解码并预填确认）、逐内核（sing-box / Mihomo / Xray）兼容报告。
- 概览、流量、日志与设置：概览快捷菜单支持直接指定自写配置；流量页支持失败连接一键加规则（记忆上次规则集）、清空记录及跳转内核日志；日志页接入 Flutter 错误自动归档；设置页支持全局中英文切换与端口编辑失焦/离页自动保存。
- Windows 桌面集成：托盘菜单补齐重启代理、流量接管切换、路由模式切换、复制环境变量与低内存模式开关；新增本地回环单实例唤醒与 `clash://` / `sing-box://` 深链交接，不抢占正式版协议关联。

EOF
  fi
  if [[ "$version" == 0.3.1 || "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.1 界面精细打磨：

- 重构深色无边框 Tonal 卡片层级与 seed 协调色调（22px 大圆角卡片、`StadiumBorder` 全圆角胶囊按钮与实色高亮分段控件），精简侧栏选中态（柔和底色 + 左侧 3px 主题指示条）。
- 修复出口 IP 质量标签（`质量 优` 改为独立醒目的语义翠绿、`质量 风险` 改为语义正红，不再随粉/紫等强调色褪色），统一 `IP 信息` 胶囊尺寸并与属性标签对齐；同步优化延迟徽章、速率卡、服务卡与代理状态胶囊配色。
- 移除常规运行时窗口标题栏的 `· 概览 · <节点数>` 调试后缀，还原简洁的 `Satelite` 标题（仅在 CI 验证环境下保留页面及节点计数以便自动化核对）。

EOF
  fi
  if [[ "$version" == 0.3.2 || "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.2 布局对齐、节点追加与配置卡精简：

- 概览网格等高对齐：所有双列卡片统一按 50% / 50% 中线与行内等高排版，消除左右状态区与服务状态卡、信息卡（如系统连接与配置订阅）以及流量统计与趋势卡的底部高低差。
- 节点 `Ctrl+V` 与「导入节点」修复：修复切换页面未点击列表时 `Ctrl+V` / `Ctrl+A` / `Ctrl+C` / `Delete` 无响应的问题；顶部「导入节点」弹窗新增「追加到当前订阅 / 新建配置」切换（有节点时默认追加到当前启用订阅，代理运行中即可直接粘贴追加，且追加节点带 `appended_node_ids` 标记，不受订阅刷新覆盖）。
- 配置页精简重构：精简顶部工具栏为轻量图标与单一主按钮，卡片改用紧凑 3/2/1 列等高排版，常用操作收进卡片右上角菜单，当前已启用配置以翠绿「已启用」胶囊标识。
- 新增 **设置 → 应用 → 关联 `clash://` 与 `sing-box://` 协议** 一键开关（写入当前用户 `HKCU\Software\Classes` 协议关联）。

EOF
  fi
  if [[ "$version" == 0.3.3 || "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.3 内核进度条、软件版本检查、节点右键、DNS 诊断与安装器自选目录升级：

- 精简 **设置 → 内核**：移除多余的 `查看 GeoData` / `更新 GeoData` 入口（`sing-box` 无需 GeoData，Xray/mihomo 在下载与启动时自动准备，手动刷新保留在规则页）；接入下载/恢复实时进度推送，展示阶段文案、精确百分比、已下载/总字节数及 `经代理` 标识。
- 新增 **软件版本** 卡片：支持在 Flutter 预览通道直接检查 GitHub Releases 最新版本（区分正式版标签，保留本地 6 小时结果缓存与失败退避）、展示版本状态胶囊并一键跳转下载页。
- 优化 **节点页** 鼠标交互：左键点击节点行/卡片仅选中，不误触切换运行节点；左侧新增正式版同款圆形切换点用于切节点，并支持在节点行/卡片任意位置右键弹出完整操作菜单（选用、测速、编辑、收藏、二维码、复制与删除）。
- 优化 **设置 → DNS**：DNS 诊断改为同行输入框与测试按钮，诊断结果重绘为高对比度语义高亮状态卡（`成功` / `失败` 胶囊、内核路径高亮并过滤 `; EDNS:` 伪记录）；「远程 DNS 服务器」弹窗补齐 DoH 示例占位与说明文案。
- 修复 **Windows 安装包**：向导补齐「选择安装位置」页面（支持自由选择 D/E 等任意盘符与目录），自动记住已选目录以便后续就地升级，并在安装完成页支持勾选直接启动。

EOF
  fi
  if [[ "$version" == 0.3.4 || "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.4 退出体验优化：

- 退出软件时主窗口立即隐藏，代理恢复、内核停止等清理改为后台完成（清理失败才会重新弹出窗口提示），不再出现窗口卡住等待的感觉；关闭到托盘改为先隐藏窗口再暂停界面动画，消除掉帧。
- Rust 后端连接日志线程改为 25 毫秒粒度可中断等待，退出时不再被最长 500 毫秒的空闲/重连等待拖慢。

EOF
  fi
  if [[ "$version" == 0.3.5 || "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.5 延迟测速流式体验与节点切换文案对齐正式版：

- **非阻塞测速**：将 `test_node` / `test_nodes` / `ping_nodes` / `test_custom_nodes_latency` 与 `smart_switch_now` 迁至 Rust 后台异步任务并移出 Flutter 全局 `_run` 锁，测速或智能切换检测期间不再禁用「启动/停止代理」、切节点或切换路由/接管模式。
- **逐节点实时回显**：测速结果通过无 `id` 的 `latency_result` IPC 事件实时逐条推送到前端，节点每测完一个立即刷新延迟数字并消隐该节点的加载环，不再干等整批测完。
- **持久化和状态同步对齐正式版**：同步序列化 `latency_at` 并接入后台智能选点的 `node_latency_changed` 推送，补齐真延迟保护与细分失败原因标签；中途取消或退出软件时自动落盘已测完节点的结果，重启软件后无需反复重测，并在代理启动切换路由时自动检测当前节点延迟。
- **概览文案对齐正式版**：快捷控制中的 `自动选择`（`关闭 / 内核 / 智能`）同步改为正式版 `节点切换`（`手动 / 自动 / 智能`）。

EOF
  fi
  if [[ "$version" == 0.3.6 || "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.6 软件内一键静默更新：

- **应用内下载与 SHA-256 校验**：设置 → 内核 → 「软件版本」检测到新版本后提供 **一键更新**，自动复用运行中的代理或系统代理拉取对应版本 `SHA256SUMS.txt` 与安装/便携包，推送实时百分比、字节数与 `经代理` 进度条，并强制校验 SHA-256。
- **安装版 / 便携版自动识别就地静默升级**：安装版通过 `Uninstall.exe` 识别，主程序优雅停代理退出后自动拉起 NSIS 静默升级（保留安装目录与 `preview-data`）；便携版安全解压覆盖文件（跳过 `preview-data` 并校验目录边界），升级完成后均自动重启应用；同时保留 `前往发布页` 备用入口。

EOF
  fi
  if [[ "$version" == 0.3.7 || "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.7 窗口居中启动与尺寸位置持久化对齐正式版：

- **默认屏幕居中启动**：修补 Win32 Runner 初始化默认位置与 `WindowLayout.apply`，消除首次启动在屏幕左上角 `(10, 10)` 打开及首帧跳变的问题；无有效历史坐标时与正式版一致按主屏幕工作区居中打开 `960×720`。
- **完整记住手动拉伸与拖动位置**：Rust 偏好结构（`flutter_ui_preferences.rs`）与 Flutter `WindowLayout` 同步扩展可选 `x` / `y` 坐标（兼容旧版 `flutter_ui.json` 与正式版 `window_size_*` 迁移）；同时监听 `onWindowResize`、`onWindowResized`、`onWindowMove`、`onWindowMoved`、`onWindowUnmaximize` 及 `didChangeMetrics`，并在隐藏到托盘、切换完整/简洁模式与退出软件前强制即时落盘，确保最后一次手动调整稳定保留。
- **多屏可达与工作区保护**：恢复坐标前通过 `screen_retriever` 检查所有显示器工作区，标题栏不可达（如外接显示器已拔出）时自动回退居中，并限制窗口不超出当前工作区可用宽高。

EOF
  fi
  if [[ "$version" == 0.3.8 || "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.8 修复软件内一键静默更新进程启动失败：

- **修复脱离控制台标志冲突**：移除 `flutter_app_update.rs` 中与 `CREATE_NO_WINDOW` 互斥的 `DETACHED_PROCESS`（改用 `CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP` 并定位系统 `powershell.exe`），解决 Windows PowerShell 5.1 `ConsoleHost` 因无控制台上下文直接静默退出、导致只拉起旧版窗口未安装更新的故障。
- **升级脚本健壮性与日志**：补全 DLL/Uninstall 文件锁等待列表、安装器工作目录改用临时目录、失败重试 3 次并在 `preview-data/logs/app-update.log` 落盘升级阶段日志，新增真实 `powershell.exe` 后台脚本执行单测回归保护。

EOF
  fi
  if [[ "$version" == 0.3.9 || "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.9 节点列表与编辑器清晰显示多内核 / 协议实际生效内核：

- **节点编辑器实时解析生效内核**：添加/编辑单节点及切换协议时，「优先内核」的默认项从笼统的 `跟随协议默认` 升级为 `跟随协议默认（副内核委托：Xray）` / `跟随协议默认（协议指定：Xray）` / `跟随协议默认（主内核：sing-box）`，与 Rust `core_selection.rs` 优先级完全对齐（底层仍保留 `'auto'`）。
- **节点列表 / 卡片展示生效内核徽章**：对齐正式版，非自写配置下凡命中副内核委托、协议指定默认或节点单独指定的节点，均在协议标签旁展示紧凑内核徽章（附来源提示），并在保存单节点修改后同步刷新设置缓存。

EOF
  fi
  if [[ "$version" == 0.3.10 || "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.10 消除冷启动窗口闪烁与跳变：

- **隐藏创建，一次到位显窗**：移除 `Build-Preview.ps1` 中 `flutter_window.cpp` 首帧自动 `this->Show()`，改为在隐藏状态下同步连接后端、恢复已保存的窗口尺寸与位置、应用真实深浅主题及 Windows DWM 标题栏明暗，待首帧渲染完再调用 `windowManager.show()`（并配备 3 秒兜底超时防止异常卡死，开启静默启动时则直接进托盘 0 闪烁）。
- **跳过已初始化目录的迁移子进程**：新增 `shouldCheckLegacyMigration`，仅当 `preview-data` 不存在或为空时才拉起 `--flutter-migrate` 检查进程，日常冷启动直接秒连主后端，不再被额外子进程拉长启动空白期。

EOF
  fi
  if [[ "$version" == 0.3.11 || "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.3.11 彻底根治深色模式下启动首帧白闪：

- **启动同步预读用户主题与纯黑配置**：新增 `StartupThemeHint`，在 `runApp()` 与首帧渲染前同步读取 `store.json` 与 `flutter_ui.json` 中的 `theme` / `accent` / `pure_black` / `mode` / `locale`，直接以真实深色/纯黑底色渲染首帧，不再先画亮色再切换。
- **Win32 原生背景刷与 `WM_ERASEBKGND` 同步**：`main()` 在显窗前调用 `windowManager.setBrightness` 与 `windowManager.setBackgroundColor`，配合 `Build-Preview.ps1` 修补 `win32_window.cpp` 拦截 `WM_ERASEBKGND` 按当前窗口背景刷填充（并在隐藏渲染两个帧周期后再显窗），消除 Win32 映射瞬间的最后 1 帧白闪。

EOF
  fi
  if [[ "$version" == 0.4.0 || "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.4.0 同步正式版 v1.0.47–v1.0.48 全部上游能力：

- **订阅池规则分流与复合条件**：Rust 核心路由生成器与 Flutter 规则页同步接入 `subscription` 订阅池分流目标（规则集整体分流与混合策略单条规则均支持）；选定订阅后支持叠加可选白名单 / 黑名单关键字二次收窄，并实时统计订阅及关键词筛选后匹配节点数，禁用了的订阅也会给出温和回退提示。
- **节点页「定位当前节点」与首页所属订阅显示**：节点页搜索栏新增 `定位当前` 按钮，自动清除搜索/收藏筛选、展开所在折叠分组并滚动高亮当前正在使用的节点；概览状态卡与简洁连接页按正式版统一 `名字(id:末4位)` 格式展示当前节点所属订阅，区分同名订阅。
- **统一延迟与节点域名 DNS 解析**：同步 v1.0.47 统一真实延迟探测、`probe-in` 自检连接过滤与订阅节点服务器域名独立 DNS 解析，继续完整保留 Flutter Preview 0.3.x 全部定制（流式无锁测速、多核生效内核解析、窗口居中记忆与零白闪启动、应用内静默更新及包内 1.0.48 核心同步）。

EOF
  fi
  if [[ "$version" == 0.4.1 || "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.4.1 节点页对齐正式版表格/网格布局与整行拖动排序：

- **取消 6 点独立拖动图标，改用整行/整卡直接拖动排序**：新增带 6px 位移阈值的 `NodeDraggable`，左键点击节点照常选中，按住左键拖动超过 6px 即可在列表或网格中直接排序；打开「编辑节点」、测速或删除期间仅停用拖动手势，行内元素零消失、零水平错位。
- **对齐正式版节点页布局**：列表视图改为表头 + 固定对齐列（名称、订阅、协议/生效内核标签、主机、端口、延迟与操作菜单），窄窗口自动隐藏次要列并支持按主机搜索；网格视图升级为正式版同款三段式卡片排版，Rust 后端与 `ProxyNode` 同步导出 `server` / `port` 字段。

EOF
  fi
  if [[ "$version" == 0.4.2 || "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.4.2 修复独立测速下含订阅专属 DNS 的节点报「内核异常」：

- **补齐 `build_singbox_probe_config` 的 `server_dns` DNS 注入**：为单节点 sing-box 独立测速配置调用 `add_server_dns`（以 `probe-local` 为 bootstrap），修复设置协议默认/单节点指定内核后对含订阅独立 DNS（`domain_resolver: dns-node-*`）的 Hysteria2/TUIC 等节点测速时因找不到对应 DNS 服务而闪退报「内核异常」的问题；同步在 `xray_latency.rs` 诊断日志匹配中补充 `domain resolver not found` 归类。

EOF
  fi
  if [[ "$version" == 0.4.3 ]]; then
    cat <<'EOF'
0.4.3 规则页双栏布局重构、节点密码明文显示及 SS2022 密钥兼容：

- **规则页对齐正式版双栏布局与明细表**：宽屏采用左侧 `300px` 规则集侧栏（新建/恢复内置、「未匹配流量」分段选择、拖动调整优先级、多级嵌套 `MenuAnchor` 快速切 DNS 与分流目标）+ 右侧策略工具栏与 6 列本地规则表 / 3 列远程规则表（窄屏自动堆叠），支持多字段过滤与右键菜单。
- **节点编辑器密码明文显示与切换**：对齐正式版，打开编辑/添加节点时密码、Auth、PSK、私钥等字段默认明文展示，并在输入框右侧提供一键隐藏/显示眼睛切换按钮。
- **SS2022 百分号转义密钥兼容**：Clash YAML 导入或刷新时兼容带百分号转义的 Shadowsocks 2022 密钥，解码后校验标准 Base64 与长度并保留订阅原文。

EOF
  fi
  if [[ "$sha" == 52fd7e8d1433bf536e3621b92a33b7aa2d90e1c3 ]]; then
    printf '%s\n\n' '同版本更新：Clash YAML 导入或刷新时兼容带百分号转义的 SS2022 密钥。解码一次后校验标准 Base64 及密钥长度，保留订阅原文。'
  fi
  if [[ "$version" == 0.4.9 ]]; then
    printf '%s\n\n' '0.4.9 分别显示 ChatGPT 网页和合规接口的状态。Netflix、哔哩哔哩分别显示所测片目，Spotify、Claude、Gemini 和 YouTube 按检测范围报告。详情保留各请求的 HTTP 响应与分流证据。0.4.8 用户可在「设置 → 内核 → 软件版本」一键更新。'
  elif [[ "$version" == 0.4.8 ]]; then
    printf '%s\n\n' '0.4.8 修复后台刷新订阅后节点和配置页仍显示旧数据的问题。节点更名、列表顺序和旧节点移除遵循正式版订阅合并规则。0.4.7 用户可在「设置 → 内核 → 软件版本」一键更新。'
  elif [[ "$version" == 0.4.7 ]]; then
    printf '%s\n\n' '0.4.7 修复新版 Xray 拒绝 VLESS 和 VMess 旧式出站配置的问题。Windows CI 使用 Xray 26.12.22 验证正常代理和独立测速。0.4.6 用户可在「设置 → 内核 → 软件版本」检查并一键更新。'
  elif [[ "$version" == 0.4.6 ]]; then
    printf '%s\n\n' '0.4.6 修复 Windows Flutter Dev 的订阅辅助端口冲突。Satelite 在启动生成式 sing-box 配置时为被占用的订阅辅助端口分配可用的本机端口，订阅导入及更新使用实际端口。Mixed、Clash API 及其他用户配置的端口保留原值。0.4.5 用户可在「设置 → 内核 → 软件版本」检查并一键更新。'
  elif [[ "$version" == 0.4.5 ]]; then
    printf '%s\n\n' '0.4.5 修复 Windows 下 Mihomo 在 Flutter 预览目录中读取 GeoIP 数据库时的路径错误。已有配置与数据沿用原目录。0.4.4 用户可在「设置 → 内核 → 软件版本」检查并一键更新。'
  elif [[ "$version" == 0.4.4 ]]; then
    printf '%s\n\n' '0.4.4 修复 Windows 辅助端口冲突并补充启动失败详情。应用日志和内核日志跨重启保留，按 7 天及每份数据目录 1 GiB 预算轮转。0.4.3 用户可从设置的「内核 → 软件版本」检查并一键更新。'
  elif [[ "$sha" == d10ca78f858e8a573784cf1551ceb78b92d94965 ]]; then
    printf '%s\n\n' '同版本更新：Windows 自动避让被占用的可选诊断端口，启动失败可查看详情。日志跨重启保留，按最近 7 天和每份数据目录 1 GiB 预算轮转。'
  fi
  cat report/comparison.md
  printf '\n构建提交 `%s`。验证任务 https://github.com/%s/actions/runs/%s 。\n' "$sha" "$GITHUB_REPOSITORY" "$RELEASE_RUN"
  if [[ "$sha" != "$test_sha" ]]; then
    printf '验证提交 `%s` 复用相同客户端源码的构建产物。\n' "$test_sha"
  fi
} > release-notes.md

if [[ "${PREPARE_ONLY:-false}" == true ]]; then
  mkdir release-files
  mv -- "$installer" "$portable" "$evidence" SHA256SUMS.txt release-notes.md release-files/
  printf '%s\n%s\n' "$tag" "$test_sha" > release-files/release-target.txt
  printf 'release_files=%s\n' "$stage/release-files" >> "$GITHUB_OUTPUT"
  exit 0
fi

replace_sha="${REPLACE_RELEASE_SHA:-}"
if [[ -n "$replace_sha" ]]; then
  [[ "$replace_sha" =~ ^[0-9a-f]{40}$ && "$replace_sha" != "$test_sha" ]]
  [[ "$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" --jq .object.sha)" == "$test_sha" ]]
elif ! gh release view "$tag" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
  gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "$test_sha" --draft \
    --prerelease --latest=false --title "Satelite Flutter $version 预览版" --notes-file release-notes.md
fi
release="$(gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json databaseId,isDraft,isPrerelease,targetCommitish)"
jq -e --arg sha "$test_sha" --arg replace "$replace_sha" '
  .isPrerelease and
  (if $replace == "" then .isDraft and .targetCommitish == $sha
   else (.isDraft | not) and (.targetCommitish == $replace or .targetCommitish == $sha) end)
' <<< "$release" >/dev/null
release_id="$(jq -er .databaseId <<< "$release")"
for file in "$installer" "$portable" "$evidence" SHA256SUMS.txt; do
  expect="sha256:$(sha256sum "$file" | cut -d' ' -f1)"
  current="$(gh api "repos/$GITHUB_REPOSITORY/releases/$release_id" |
    jq -r --arg name "$file" '.assets[] | select(.name == $name) | .digest')"
  if [[ -z "$current" ]]; then
    gh release upload "$tag" "$file" --repo "$GITHUB_REPOSITORY"
  elif [[ "$current" != "$expect" ]]; then
    if [[ -z "$replace_sha" ]]; then
      printf '现有 Release 资产摘要不同：%s\n' "$file" >&2
      exit 1
    fi
    # If the upload response is interrupted, only the digest check below can
    # confirm that GitHub received the correct replacement.
    gh release upload "$tag" "$file" --repo "$GITHUB_REPOSITORY" --clobber ||
      printf '上传返回错误，核对同名资产摘要：%s\n' "$file" >&2
  fi
  gh api "repos/$GITHUB_REPOSITORY/releases/$release_id?verify=$(date +%s%N)" |
    jq -e --arg name "$file" --arg digest "$expect" '
      [.assets[]|select(.name == $name)] | length == 1 and .[0].digest == $digest and .[0].state == "uploaded"
    ' >/dev/null
done
if [[ -n "$replace_sha" ]]; then
  [[ "$(gh api "repos/$GITHUB_REPOSITORY/git/ref/tags/$tag" --jq .object.sha)" == "$test_sha" ]]
  gh release edit "$tag" --repo "$GITHUB_REPOSITORY" --notes-file release-notes.md
else
  gh release edit "$tag" --repo "$GITHUB_REPOSITORY" --draft=false --prerelease --latest=false \
    --notes-file release-notes.md
fi
[[ "$(gh api "repos/$GITHUB_REPOSITORY/commits/$tag" --jq .sha)" == "$test_sha" ]]
