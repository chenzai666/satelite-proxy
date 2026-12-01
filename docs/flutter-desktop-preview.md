# Satelite Flutter 桌面预览

预览版用 Dart 和 Flutter 绘制 Windows 窗口，覆盖概览、节点页和侧栏。概览将出口 IP、节点名称、代理启停与流量接管集中在状态卡，下面显示实时流量与内核运行信息。点击出口左侧的国家代码或地球图标可刷新出口。节点页支持搜索、选择、单点测速与粘贴导入。侧栏采用滑动选中背景。代理运行时，启停按钮周围显示环形动效，系统减少动效或窗口收进托盘时暂停。

Flutter 通过子进程的标准输入和输出调用现有 Rust 应用状态。Rust 负责订阅解析、节点排序、选点、配置生成、内核启停和测速。预览可执行文件旁的 `preview-data` 保存独立的数据，默认混合端口 `42080`，管理端口 `42090`。

关闭窗口会收进托盘。托盘菜单可以显示窗口及退出。概览的系统代理、TUN 和关闭三个选项互斥。停止代理或退出时，后端先恢复拥有的系统代理配置，再停止内核。TUN 使用 Windows 管理员授权。运行期间可将测试客户端指向预览的本机混合端口。比较两版时，每次只让一个客户端接管系统代理或 TUN。

## 构建与对照

Windows GitHub Actions 生成 Flutter 桌面程序和带 `flutter-preview` 特性的 Rust 后端。从 0.2.1 起，独立 Flutter 预发布版提供 Windows x64 安装 EXE、便携 ZIP 及实测报告。安装包安装到当前用户目录，提供开始菜单入口，卸载保留 `preview-data`。便携包解压后运行 `satelite_flutter.exe`。

对照使用独立合成订阅和本机 SOCKS 转发负载。基线固定为已发布的 Satelite 1.0.46（`cff1205`），两版在同一台 Windows runner 上交叉运行。记录概览、节点页的完整进程树私有提交和工作集，包含代理内核。系统代理配置恢复和 TUN 网卡、接管路由及退出清理单独验证。

代码参考了 FlClash 的布局和交互思路，界面样式与组件独立实现。Flutter Windows 构建方式见[官方桌面文档](https://docs.flutter.dev/platform-integration/windows/building)。
