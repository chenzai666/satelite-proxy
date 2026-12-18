[CmdletBinding()]
param([Parameter(Mandatory)][string]$WorkDir)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
$out = "$work/measurements"
$build = Get-Content -LiteralPath "$out/build.json" -Raw | ConvertFrom-Json
$legacy = "$work/Satelite-Portable"
$preview = "$work/package/Satelite-Flutter-Preview"
$backend = "$preview/satelite-proxy.exe"
$frontend = "$preview/$($build.flutter_exe)"
$core = 'resources/bin/windows-amd64/sing-box.exe'
Assert-Sha256 "$legacy/satelite-proxy.exe" $build.baseline.exe_sha256
Assert-Sha256 $backend $build.backend_exe_sha256
Assert-Sha256 $frontend $build.flutter_exe_sha256
Add-Type -Path "$PSScriptRoot/WindowsNative.cs"
Add-Type -Path "$PSScriptRoot/LoopbackTraffic.cs"
$mixedPort = 42080
$apiPort = 42090
$socksPort = 43001
$originPort = 43101
$warmupSeconds = 15
$intervalSeconds = 2
$sampleCount = 5
$expectedRequests = [LoopbackTraffic]::Lanes * [LoopbackTraffic]::RequestsPerLane
$expectedPayloadBytes = $expectedRequests * [LoopbackTraffic]::PayloadBytes

function Start-Captured([string]$Exe, [string[]]$Arguments, [string]$PreviewDataRoot) {
    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    $start.WorkingDirectory = Split-Path $Exe -Parent
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    if ($PreviewDataRoot) { $start.Environment['SATELITE_PREVIEW_DATA_DIR'] = $PreviewDataRoot }
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    [Diagnostics.Process]::Start($start)
}

function Close-Captured([Diagnostics.Process]$Process) {
    try {
        if (-not $Process.HasExited) {
            try { $Process.Kill($true) } catch [InvalidOperationException] {
                if (-not $Process.HasExited) { throw }
            }
        }
        if (-not $Process.WaitForExit(5000)) { throw "进程 $($Process.Id) 未退出。" }
    } finally { $Process.Dispose() }
}

function Invoke-Captured([string]$Exe, [string[]]$Arguments, [int]$Timeout) {
    $process = Start-Captured $Exe $Arguments
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Close()
        if (-not $process.WaitForExit($Timeout * 1000)) { throw "$Exe 超过 $Timeout 秒未退出。" }
        $errors = $stderr.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw "$Exe 退出码 $($process.ExitCode)：$errors" }
        $stdout.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult()
    } finally { Close-Captured $process }
}

function Install-Fixture([string]$Root, [switch]$CloseToTray) {
    $null = New-Item -ItemType Directory -Path "$Root/data"
    $file = if ($CloseToTray) { 'fixture-flutter.json' } else { 'fixture.json' }
    $hash = if ($CloseToTray) { $flutterFixtureHash } else { $fixtureHash }
    Copy-Item -LiteralPath "$out/$file" -Destination "$Root/data/store.json"
    Assert-Sha256 "$Root/data/store.json" $hash
}

function Invoke-BackendRpc($Process, [int]$Id, [string]$Method, $Params = $null, [switch]$ExpectError, [int]$TimeoutSeconds = 15) {
    $request = @{ id = $Id; method = $Method; params = $Params } | ConvertTo-Json -Depth 64 -Compress
    $Process.StandardInput.WriteLine($request)
    $Process.StandardInput.Flush()
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = [TimeSpan]::FromSeconds($TimeoutSeconds)
    while ($true) {
        $remaining = $deadline - $watch.Elapsed
        if ($remaining -le [TimeSpan]::Zero) { throw "后端 IPC $Method 超时。" }
        $line = $Process.StandardOutput.ReadLineAsync().WaitAsync($remaining).GetAwaiter().GetResult()
        if (-not $line) { throw "后端 IPC $Method 未应答。" }
        $reply = $line | ConvertFrom-Json -AsHashtable
        if ($reply.Contains('event') -and -not $reply.Contains('id')) {
            continue
        }
        if ($ExpectError) {
            if ($reply.id -ne $Id -or -not $reply.Contains('error') -or
                $reply.error -isnot [string] -or $reply.Contains('result')) {
                throw "后端 IPC $Method 未拒绝无效请求。"
            }
            return
        }
        if ($reply.id -ne $Id -or -not $reply.Contains('result')) { throw "后端 IPC $Method 失败：$line" }
        return ,$reply.result
    }
}

function Stop-BackendProcess([Diagnostics.Process]$Process, [int]$Id) {
    $null = Invoke-BackendRpc $Process $Id 'shutdown' -TimeoutSeconds 90
    $Process.StandardInput.Close()
    if (-not $Process.WaitForExit(5000) -or $Process.ExitCode -ne 0) {
        throw "Rust 后端进程 $($Process.Id) 未正常退出。"
    }
}

function Assert-ApplicationLogMarker($Process, [int]$Id, [string]$Marker, [string]$Stage, [switch]$Absent) {
    $logs = Invoke-BackendRpc $Process $Id 'logs_read' @{ source = 'app'; minLevel = 'trace'; query = $Marker }
    $entries = $logs.batch['entries']
    if ($entries -isnot [array]) { throw "${Stage}应用日志批次缺少条目数组。" }
    $match = $entries | Where-Object { $_.message -ceq $Marker } | Select-Object -First 1
    if ($Absent -and $match) { throw "${Stage}仍包含已清空的应用日志标记。" }
    if (-not $Absent -and -not $match) { throw "${Stage}未找到应保留的应用日志标记。" }
}

function Test-ReopenedApplicationLogs([string]$DataRoot, [string]$Marker) {
    # Reuse the existing store and logs. Each reopen stays idle and exits before the next launch.
    foreach ($afterClear in @($false, $true)) {
        $process = Start-Captured $backend @('--flutter-backend') -PreviewDataRoot $DataRoot
        try {
            $null = $process.StandardError.ReadToEndAsync()
            if ($afterClear) {
                Assert-ApplicationLogMarker $process 1 $Marker '清空后重新打开后端' -Absent
            } else {
                Assert-ApplicationLogMarker $process 1 $Marker '关闭并重新打开后端后'
                $null = Invoke-BackendRpc $process 2 'logs_clear' @{ source = 'app' }
                Assert-ApplicationLogMarker $process 3 $Marker '手动清空后' -Absent
                if (Test-Path -LiteralPath "$DataRoot/logs" -PathType Container) {
                    $onDisk = Get-ChildItem -LiteralPath "$DataRoot/logs" -Filter 'app-*.log' -File |
                        Select-String -Pattern $Marker -SimpleMatch -CaseSensitive -List
                    if ($onDisk) { throw '手动清空后，磁盘上的应用日志仍包含测试标记。' }
                }
            }
            Stop-BackendProcess $process 4
        } finally { Close-Captured $process }
    }
}

function Test-Backend {
    $dataRoot = "$work/ipc-smoke"
    Install-Fixture $dataRoot
    $process = Start-Captured $backend @('--flutter-backend') -PreviewDataRoot $dataRoot
    try {
        $stderr = $process.StandardError.ReadToEndAsync()
        $status = Invoke-BackendRpc $process 1 'status'
        $rows = Invoke-BackendRpc $process 2 'nodes'
        if ($status.running -ne $false -or $status.capture_mode -ne 'off' -or
            $status.mixed_port -ne $mixedPort -or $rows.Count -ne $nodes.Count -or
            $rows[1].name -ne 'CI-Fixture-002') { throw 'Rust IPC 状态或节点与夹具不符。' }
        $import = Invoke-BackendRpc $process 3 'import_text' @{
            text = 'socks5://127.0.0.1:43100#CI-Smoke-Import'; name = 'CI Smoke'
        }
        $updated = Invoke-BackendRpc $process 4 'nodes'
        $imported = @($updated | Where-Object { $_.name -eq 'CI-Smoke-Import' })
        if ($imported.Count -ne 1 -or $updated.Count -ne ($rows.Count + 1)) { throw 'Rust IPC 导入校验失败。' }
        $selected = Invoke-BackendRpc $process 5 'select_node' @{ id = $imported[0].id }
        if ($selected.current_node_id -ne $imported[0].id -or $selected.running -ne $false -or
            $selected.capture_mode -ne 'off') { throw 'Rust IPC 选点校验失败。' }
        $appearance = Invoke-BackendRpc $process 6 'get_dashboard_appearance'
        if ($appearance.hero_style -cne 'particle' -or $appearance.ui_motion -cne 'standard') {
            throw 'Flutter 动效默认设置错误。'
        }
        $null = Invoke-BackendRpc $process 7 'set_dashboard_appearance' @{
            hero_style = 'smiley'; ui_motion = 'reduced'; theme = 'aerospace'
            accent = '#8bb6fb'; glow_color = 'pink'; glass_frost = $false
        }
        $saved = Invoke-BackendRpc $process 8 'get_dashboard_appearance'
        $persisted = Get-Content -LiteralPath "$dataRoot/data/store.json" -Raw | ConvertFrom-Json
        if ($saved.hero_style -cne 'smiley' -or $saved.ui_motion -cne 'reduced' -or
            $saved.theme -cne 'aerospace' -or $saved.accent -cne '#8bb6fb' -or
            $saved.glow_color -cne 'pink' -or $saved.glass_frost -ne $false) {
            throw 'Flutter 外观设置返回错误。'
        }
        foreach ($field in @('hero_style','ui_motion','theme','accent','glow_color','glass_frost')) {
            if ($persisted.settings.$field -cne $saved.$field) {
                throw "Flutter 外观设置 $field 未保留。"
            }
        }
        $logReport = Invoke-BackendRpc $process 9 'logs_read' @{ source = 'app'; minLevel = 'info' }
        $logBatch = $logReport.batch
        if (-not $logBatch.Contains('entries') -or -not $logBatch.Contains('cursor') -or
            -not $logBatch.Contains('session')) { throw 'Flutter 应用日志未按批次返回。' }
        $coreLogs = Invoke-BackendRpc $process 10 'logs_read' @{ source = 'singbox' }
        if (-not $coreLogs.Contains('lines') -or $coreLogs.revision -cnotmatch '^[0-9a-f]{16}$') {
            throw 'Flutter 内核日志未按版本返回。'
        }
        $route = Invoke-BackendRpc $process 11 'set_outbound_mode' @{ mode = 'direct' }
        if ($route.running -or $route.outbound_mode -cne 'direct' -or $route.capture_mode -cne 'off') {
            throw 'Flutter 停核时设置路由模式返回了错误状态。'
        }
        $profiles = Invoke-BackendRpc $process 12 'profiles_list' @{}
        $fixtureProfile = @($profiles.profiles | Where-Object id -CEQ 'ci-fixture')
        if ($fixtureProfile.Count -ne 1 -or -not $fixtureProfile[0].active -or
            ($profiles.profiles | Where-Object { $_.Contains('source') -or $_.Contains('content') })) {
            throw 'Flutter 配置列表没有返回预期的数据。'
        }
        $profile = Invoke-BackendRpc $process 13 'profiles_get' @{ id = 'ci-fixture' }
        if ($profile.node_count -ne $nodes.Count -or $profile.id -cne 'ci-fixture') {
            throw 'Flutter 配置详情没有返回预期的数据。'
        }
        $history = Invoke-BackendRpc $process 14 'traffic_read' @{ tab = 'closed' }
        if (-not $history.data.batch.Contains('cursor') -or $history.data.can_close_all -ne $false) {
            throw 'Flutter 已关闭连接的游标或权限不正确。'
        }
        $favorite = Invoke-BackendRpc $process 15 'favorite_node' @{ id = $rows[0].id }
        $share = Invoke-BackendRpc $process 16 'share_node' @{ id = $rows[0].id }
        if ($favorite -ne $true -or $share -notmatch '(?i)^socks(?:5)?://') {
            throw 'Flutter 收藏或分享夹具节点失败。'
        }
        $initialServices = Invoke-BackendRpc $process 17 'get_service_card_selection'
        if (($initialServices.ids -join ',') -cne 'google,github') {
            throw 'Flutter 服务卡默认选项与正式版不符。'
        }
        $services = Invoke-BackendRpc $process 18 'set_service_card_selection' @{
            ids = @('claude','github','chatgpt','youtube')
        }
        $savedServices = Invoke-BackendRpc $process 19 'get_service_card_selection'
        $savedStore = Get-Content -LiteralPath "$dataRoot/data/store.json" -Raw | ConvertFrom-Json
        if (($services.ids -join ',') -cne 'claude,github,chatgpt,youtube' -or
            ($savedServices.ids -join ',') -cne ($services.ids -join ',') -or
            ($savedStore.settings.flutter_service_card_ids -join ',') -cne ($services.ids -join ',')) {
            throw 'Flutter 服务卡选项未正确保存。'
        }
        Invoke-BackendRpc $process 20 'set_service_card_selection' @{ ids = @() } -ExpectError
        Invoke-BackendRpc $process 21 'set_service_card_selection' @{
            ids = @('claude','github','chatgpt','youtube','netflix')
        } -ExpectError
        Invoke-BackendRpc $process 22 'check_service_status' @{ ids = @('unknown') } -ExpectError
        Invoke-BackendRpc $process 23 'check_service_status' @{
            ids = @('github'); target = 'http://127.0.0.1/'
        } -ExpectError
        Invoke-BackendRpc $process 25 'exit_ip' @{ url = 'http://127.0.0.1/' } -ExpectError
        Invoke-BackendRpc $process 26 'ip_metadata' @{ ip = '127.0.0.1' } -ExpectError
        Invoke-BackendRpc $process 27 'ip_metadata' @{
            ip = '192.0.2.7'; url = 'http://127.0.0.1/'
        } -ExpectError
        $pair = @($rows[1].id, $rows[0].id)
        $null = Invoke-BackendRpc $process 28 'reorder_nodes' @{ ids = $pair }
        $ordered = Invoke-BackendRpc $process 29 'nodes'
        if (($ordered[0..2].id -join ',') -cne (@($pair[0],$pair[1],$rows[2].id) -join ',')) {
            throw 'Flutter 选定节点排序没有保留其余节点槽位。'
        }
        $links = Invoke-BackendRpc $process 30 'copy_nodes' @{ ids = $pair }
        if (@(($links -split '\n') | Where-Object { $_ -match '(?i)^socks(?:5)?://' }).Count -ne 2) {
            throw 'Flutter 批量复制未返回两个正式版分享链接。'
        }
        Invoke-BackendRpc $process 31 'delete_nodes' @{
            ids = @($imported[0].id, 'ci-missing-node')
        } -ExpectError
        $remaining = Invoke-BackendRpc $process 32 'nodes'
        if ($imported[0].id -cnotin $remaining.id) {
            throw 'Flutter 批量删除在校验失效前已修改节点。'
        }
        if ((Invoke-BackendRpc $process 33 'delete_nodes' @{ ids = @($imported[0].id) }) -ne 1) {
            throw 'Flutter 批量删除未移除夹具节点。'
        }
        $profilePath = Join-Path $dataRoot 'subscription-file.txt'
        Set-Content -LiteralPath $profilePath -Encoding utf8NoBOM -Value 'socks5://127.0.0.1:43103#CI-File-Snapshot'
        $null = Invoke-BackendRpc $process 34 'profiles_set_mix' @{ mix = $false }
        $body = Invoke-BackendRpc $process 35 'profiles_read_import_file' @{ path = $profilePath }
        $file = Invoke-BackendRpc $process 36 'profiles_import_text' @{ content = $body; name = 'CI File' }
        if ($file.node_count -ne 1 -or -not $file.id) { throw 'Flutter 从文件导入配置失败。' }
        Set-Content -LiteralPath $profilePath -Encoding utf8NoBOM -Value 'socks5://127.0.0.1:43104#CI-File-Changed'
        $updatedFile = Invoke-BackendRpc $process 37 'profiles_refresh' @{ id = $file.id }
        $fileDetail = Invoke-BackendRpc $process 38 'profiles_get' @{ id = $file.id }
        if ($updatedFile.id -cne $file.id -or $updatedFile.node_count -ne 1 -or $fileDetail.source_kind -cne 'text') {
            throw 'Flutter 文件配置未沿用正式版的正文快照。'
        }
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($process.Id)" -OperationTimeoutSec 5)
        if ([PreviewWindow]::Find($process.Id) -ne [IntPtr]::Zero -or $children.Count -ne 0) {
            throw 'Rust IPC 后端出现了可见窗口或子进程。'
        }
        $null = Invoke-BackendRpc $process 39 'profiles_activate' @{ id = 'ci-fixture' }
        $marker = "CI application log $([guid]::NewGuid().ToString('N'))"
        $null = Invoke-BackendRpc $process 65 'log_frontend_event' @{ level = 'warn'; message = $marker }
        Assert-ApplicationLogMarker $process 66 $marker '写入标记后'
        $started = Invoke-BackendRpc $process 40 'start' -TimeoutSeconds 90
        if (-not $started.running) { throw '在线配置切换夹具未启动内核。' }
        Assert-ApplicationLogMarker $process 67 $marker '启动内核后'
        $coreFilter = "Name = 'sing-box.exe' AND ParentProcessId = $($process.Id)"
        $beforeCore = @(Get-CimInstance Win32_Process -Filter $coreFilter -OperationTimeoutSec 5)
        if ($beforeCore.Count -ne 1) { throw '在线配置夹具内核归属无效。' }
        $activation = Invoke-BackendRpc $process 41 'profiles_activate' @{ id = $file.id }
        if (-not ($activation.profiles | Where-Object { $_.id -ceq $file.id -and $_.active })) {
            throw '运行期间没有启用选定的配置。'
        }
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        do {
            Start-Sleep -Milliseconds 300
            $applied = Invoke-BackendRpc $process 42 'status'
            if ($applied.config_apply_status -ceq 'error') { throw '在线配置切换重建内核失败。' }
        } until (($applied.running -and $applied.config_apply_status -ceq 'ready') -or [DateTime]::UtcNow -ge $deadline)
        if (-not $applied.running -or $applied.config_apply_status -cne 'ready' -or
            $applied.capture_mode -cne 'off') { throw '未收到配置在线生效回报。' }
        $activeNodes = Invoke-BackendRpc $process 43 'nodes'
        if (@($activeNodes).Count -ne 1 -or $activeNodes[0].name -cne 'CI-File-Snapshot') {
            throw '在线配置切换后没有使用已刷新的节点。'
        }
        $afterCore = @(Get-CimInstance Win32_Process -Filter $coreFilter -OperationTimeoutSec 5)
        $active = Get-Content -LiteralPath "$dataRoot/config/active.json" -Raw | ConvertFrom-Json -AsHashtable
        if ($afterCore.Count -ne 1 -or $afterCore[0].ProcessId -eq $beforeCore[0].ProcessId -or
            -not ($active.outbounds | Where-Object { $_['server_port'] -eq 43103 }) -or
            -not (Get-CoreApi 'version' $active.experimental.clash_api.secret).version) {
            throw '运行中的内核未加载刷新后的配置。'
        }
        $settings = Invoke-BackendRpc $process 44 'settings_get'
        if ($settings.mixed_port -ne $mixedPort -or $settings.api_port -ne $apiPort -or
            $settings.runtime_source -ne 'generated') {
            throw 'Flutter 设置页未读取正式版设置。'
        }
        Invoke-BackendRpc $process 45 'settings_update' @{
            patch = @{ unknown_settings_test_field = $true }
        } -ExpectError
        $savedNetwork = Invoke-BackendRpc $process 46 'settings_update' @{
            patch = @{ tun_stack = 'gvisor'; block_quic = $true; allow_lan = $false }
            restart = $true
        } -TimeoutSeconds 90
        $updatedCore = @(Get-CimInstance Win32_Process -Filter $coreFilter -OperationTimeoutSec 5)
        $newStore = Get-Content -LiteralPath "$dataRoot/data/store.json" -Raw | ConvertFrom-Json -AsHashtable
        if ($savedNetwork.tun_stack -ne 'gvisor' -or -not $savedNetwork.block_quic -or
            $updatedCore.Count -ne 1 -or $updatedCore[0].ProcessId -eq $afterCore[0].ProcessId -or
            $newStore.settings.tun_stack -ne 'gvisor' -or -not $newStore.settings.block_quic) {
            throw 'Flutter 端口页配置未保存或未切换运行中的内核。'
        }
        $summary = Invoke-BackendRpc $process 47 'dashboard_summary' @{}
        if (-not $summary.Contains('core_version') -or -not $summary.Contains('activity') -or
            -not ($summary.profiles | Where-Object { $_.id -ceq $file.id -and $_.enabled })) {
            throw 'Flutter 概览未读到生效配置及运行时卡片数据。'
        }
        $config = Invoke-BackendRpc $process 48 'preview_config' @{}
        if ($config.preview -notmatch '"server_port":\s*43103') { throw 'Flutter 概览配置预览未使用生效节点。' }
        $dns = Invoke-BackendRpc $process 49 'dns_get' @{}
        $dns.cache = -not $dns.cache
        $dnsSaved = Invoke-BackendRpc $process 50 'dns_update' @{ settings = $dns; scope = 'general'; apply = $false }
        if ($dnsSaved.cache -ne $dns.cache -or -not $dnsSaved.Contains('hosts')) {
            throw 'Flutter DNS 保存未读回正式版配置。'
        }
        $hosts = Invoke-BackendRpc $process 51 'hosts_read_system' @{}
        if ($null -eq $hosts) { throw 'Flutter Hosts 页面未读取 Windows Hosts。' }
        $rule = Invoke-BackendRpc $process 52 'rules_create' @{ name = 'CI rule'; target = 'direct' }
        $ruleSets = Invoke-BackendRpc $process 53 'rules_list' @{}
        if (-not ($ruleSets | Where-Object { $_.id -ceq $rule.id -and $_.name -ceq 'CI rule' })) {
            throw 'Flutter 规则页新增结果没有持久化。'
        }
        $pool = Invoke-BackendRpc $process 54 'chain_save_pool' @{
            name = 'CI pool'; mode = @{ mode = 'explicit'; node_ids = @($activeNodes.id) }
        }
        $chains = Invoke-BackendRpc $process 55 'chain_list' @{}
        if (-not ($chains.pools | Where-Object { $_.id -ceq $pool.id -and $_.name -ceq 'CI pool' })) {
            throw 'Flutter 节点池没有保存。'
        }
        $cores = Invoke-BackendRpc $process 56 'core_list' @{}
        if (($cores.cores.kind -join ',') -cne 'singbox,xray,mihomo' -or
            -not $cores.cores[0].installed) { throw 'Flutter 内核列表未正确读取。' }
        $prefs = Invoke-BackendRpc $process 57 'ui_preferences_update' @{
            mode = 'simple'; simple_window = @{width = 450; height = 700}
            simple_server_sort = 'latency'; pro_node_grid = $true
        }
        $prefsRead = Invoke-BackendRpc $process 58 'ui_preferences_get'
        $prefsOnDisk = Get-Content -LiteralPath "$dataRoot/data/flutter_ui.json" -Raw | ConvertFrom-Json -AsHashtable
        if ($prefs.mode -cne 'simple' -or $prefsRead.simple_window.width -ne 450 -or
            $prefsRead.simple_server_sort -cne 'latency' -or -not $prefsOnDisk.pro_node_grid) {
            throw 'Flutter 简洁模式和独立窗口尺寸未保存。'
        }
        $editor = Invoke-BackendRpc $process 59 'node_editor_get' @{id = $activeNodes[0].id}
        if (-not $editor.ok -or $editor.value.protocol -cne 'socks5' -or $editor.value.port -ne 43103) {
            throw '节点编辑未加载正式版草稿。'
        }
        $editor.value.name = 'CI-File-Edited'
        $editor.value.username = 'fixture-user'
        $fixtureCredential = ([guid]::NewGuid().ToString('N') + '+/=')
        $editor.value.password = $fixtureCredential
        $edited = Invoke-BackendRpc $process 60 'node_editor_update' @{
            id = $activeNodes[0].id; draft = $editor.value
        } -TimeoutSeconds 90
        $editDeadline = [DateTime]::UtcNow.AddSeconds(30)
        do {
            Start-Sleep -Milliseconds 250
            $editState = Invoke-BackendRpc $process 61 'status'
            if ($editState.config_apply_status -ceq 'error') { throw '节点编辑后重载失败。' }
        } until ($editState.config_apply_status -ceq 'ready' -or [DateTime]::UtcNow -ge $editDeadline)
        if ($editState.config_apply_status -cne 'ready' -or -not $editState.running) {
            throw '节点编辑后未确认在线生效。'
        }
        $editedDraft = Invoke-BackendRpc $process 61 'node_editor_get' @{id = $activeNodes[0].id}
        if (-not $edited.ok -or -not $editedDraft.ok -or $editedDraft.value.name -cne 'CI-File-Edited' -or
            $editedDraft.value.username -cne 'fixture-user' -or $editedDraft.value.password -cne $fixtureCredential) {
            throw '节点编辑后的草稿未读回。'
        }
        $stopped = Invoke-BackendRpc $process 62 'stop' -TimeoutSeconds 90
        if ($stopped.running -ne $false) { throw '应用日志回归夹具未确认内核已停止。' }
        Assert-ApplicationLogMarker $process 68 $marker '停止内核后'
        $added = Invoke-BackendRpc $process 62 'node_editor_add' @{
            draft = @{protocol = 'socks5'; server = '127.0.0.1'; port = 43105; name = 'CI-Manual-Node'}
        }
        if (-not $added.ok -or -not $added.value.profile_id) { throw '手工添加节点失败。' }
        $diagnostics = Invoke-BackendRpc $process 63 'diagnose_network' @{}
        if (-not $diagnostics.Contains('issues')) { throw '端口页诊断没有接入正式版命令。' }
        Stop-BackendProcess $process 64
        $report = @{
            pid = $process.Id; startup_utc = $process.StartTime.ToUniversalTime().ToString('o')
            status = $status; fixture_node_count = $rows.Count; imported = $import
            selected_node_id = $selected.current_node_id; visible_hwnd = $false; child_processes = 0
            exit_code = $process.ExitCode
            appearance_persisted = $true; application_logs = $true; core_logs = $true
            profiles = $true; request_history = $true
            service_selection = $true; service_request_validation = $true
            ip_request_validation = $true; node_batch = $true
            file_refresh = $true; live_profile_apply = $true
            dashboard_cards = $true; network_settings = $true
            dns_hosts_settings = $true; rules_chains_settings = $true; core_settings = $true
            desktop_mode_persisted = $true; node_editor = $true; diagnostics_bridge = $true
            stderr = $stderr.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult()
        }
    } finally { Close-Captured $process }
    Test-ReopenedApplicationLogs $dataRoot $marker
    $report.application_logs_survived_start_stop = $true
    $report.application_logs_restored_after_reopen = $true
    $report.application_logs_clear_persisted = $true
    Write-JsonFile "$out/backend-smoke.json" $report
}

function Get-Snapshot([PreviewJob]$Job, [string]$App, [string]$CoreExe, [hashtable]$Diagnostic = @{}) {
    $ids = @($Job.ProcessIds())
    if ($Job.RootId -notin $ids) { throw "$App 主进程提前退出，PID $($Job.RootId)。" }
    $filter = ($ids | ForEach-Object { "ProcessId = $_" }) -join ' OR '
    $processes = @(Get-CimInstance Win32_Process -Filter $filter -OperationTimeoutSec 5)
    $Diagnostic.snapshot = 'job process list changed during CIM query'
    if ($processes.Count -ne $ids.Count) { return }
    $cores = @($processes | Where-Object { $_.Name -in @('sing-box.exe','mihomo.exe','xray.exe') })
    if (-not $CoreExe -and $cores.Count) {
        throw "$App 在待机时启动了代理内核。"
    }
    $webview = @($processes | Where-Object Name -EQ 'msedgewebview2.exe')
    $backendChild = @($processes | Where-Object {
        $_.ParentProcessId -eq $Job.RootId -and $_.ExecutablePath -eq $backendExe -and
        $_.CommandLine -match '(?:^|\s)"?--flutter-backend"?(?:\s|$)'
    })
    if ($App -eq 'legacy') {
        $Diagnostic.snapshot = 'WebView2 renderer absent'
        if (@($webview | Where-Object CommandLine -Match '--type=renderer').Count -eq 0) { return }
        if (@($webview | Where-Object ExecutablePath -NE $webviewExe).Count) { throw 'WebView2 路径与防火墙规则不符。' }
    } else {
        if ($webview.Count) { throw 'Flutter 预览启动了 WebView2。' }
        $Diagnostic.snapshot = 'Rust backend absent or ambiguous'
        if ($backendChild.Count -ne 1) { return }
    }
    $coreProcessId = 0
    if ($CoreExe) {
        $parentId = if ($App -eq 'flutter') { $backendChild[0].ProcessId } else { $Job.RootId }
        if (@($cores | Where-Object { $_.Name -ne 'sing-box.exe' -or $_.ExecutablePath -ne $CoreExe -or
            $_.ParentProcessId -ne $parentId }).Count) { throw "$App 启动了未预期的代理内核。" }
        $Diagnostic.snapshot = "expected one sing-box run process, found $($cores.Count)"
        if ($cores.Count -ne 1 -or $cores[0].CommandLine -notmatch '(?:^|\s)"?run"?\s+"?-c"?(?:\s|$)') { return }
        $coreProcessId = [int]$cores[0].ProcessId
    }
    $byId = @{}
    foreach ($p in $processes) { $byId[[int]$p.ProcessId] = $p }
    $rows = foreach ($p in $processes) {
        $id = [int]$p.ProcessId
        if ($id -eq $coreProcessId) {
            $branch = 'sing-box'
        } else {
            $branch = if ($App -eq 'flutter') { 'flutter-frontend' } elseif ($id -eq $Job.RootId) {
                'shared-tauri-host'
            } else { 'other-job-child' }
            $ancestor = $p
            while ($ancestor -and $ancestor.ProcessId -ne $Job.RootId) {
                if ($App -eq 'flutter' -and $ancestor.ProcessId -eq $backendChild[0].ProcessId) {
                    $branch = 'rust-backend'; break
                }
                if ($App -eq 'legacy' -and $ancestor.Name -eq 'msedgewebview2.exe') { $branch = 'webview2'; break }
                $parent = $byId[[int]$ancestor.ParentProcessId]
                if (-not $parent -or $parent.CreationDate -gt $ancestor.CreationDate) {
                    $Diagnostic.snapshot = "parent of $($ancestor.Name) disappeared"
                    if ($App -eq 'flutter') { return }
                    break
                }
                $ancestor = $parent
            }
        }
        try {
            $live = [Diagnostics.Process]::GetProcessById($id)
            try {
                $Diagnostic.snapshot = "$($p.Name) PID $id creation timestamp changed"
                if ([math]::Abs(($live.StartTime - $p.CreationDate).TotalMilliseconds) -gt 5) { return }
                $private = $live.PrivateMemorySize64
                $working = $live.WorkingSet64
            } finally { $live.Dispose() }
        } catch [ArgumentException], [InvalidOperationException] {
            $Diagnostic.snapshot = "$($p.Name) PID $id exited during sampling"
            return
        }
        [pscustomobject]@{
            pid = $id; parent_pid = [int]$p.ParentProcessId; name = $p.Name; branch = $branch
            started_utc = $p.CreationDate.ToUniversalTime().ToString('o')
            private_bytes = $private; working_set_bytes = $working
        }
    }
    $Diagnostic.snapshot = 'job process list changed after memory query'
    if (@(Compare-Object $ids @($Job.ProcessIds())).Count -eq 0) {
        $Diagnostic.snapshot = "complete (expected core PID $coreProcessId, $(@($rows).Count) rows)"
        $rows
    }
}

function Assert-ProxyUnchanged {
    $actual = Get-ItemProperty -LiteralPath $internet | Select-Object -Property $proxyFields
    if (($proxyBefore | ConvertTo-Json -Compress) -cne ($actual | ConvertTo-Json -Compress)) {
        throw '测量期间 Windows 代理配置发生变化。'
    }
}

function Assert-PortsFree {
    $occupied = @(Get-NetTCPConnection -State Listen | Where-Object LocalPort -In $reservedPorts)
    if ($occupied.Count) { throw "测试端口已被占用：$($occupied.LocalPort -join ', ')。" }
}

function Get-CoreApi([string]$Path, [string]$Secret) {
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, "http://127.0.0.1:$apiPort/$Path")
    $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $Secret)
    try {
        $response = $http.Send($request)
        try {
            $null = $response.EnsureSuccessStatusCode()
            $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}

function Get-ActiveCore([PreviewJob]$Job, [string]$App, [string]$DataRoot, [string]$CoreExe) {
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $configPath = "$DataRoot/config/active.json"
    $listeners = @()
    $ports = @()
    $runningCore = @()
    do {
        $owned = @($Job.ProcessIds())
        $runningCore = @(Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -OperationTimeoutSec 5 |
            Where-Object {
                $_.ProcessId -in $owned -and $_.ExecutablePath -eq $CoreExe -and
                $_.CommandLine -match '(?:^|\s)"?run"?\s+"?-c"?(?:\s|$)'
            })
        if ($runningCore.Count -eq 1 -and (Test-Path -LiteralPath $configPath -PathType Leaf)) {
            $listeners = @(Get-NetTCPConnection -State Listen | Where-Object OwningProcess -eq $runningCore[0].ProcessId)
            $ports = @($listeners | ForEach-Object LocalPort)
            if ($mixedPort -in $ports -and $apiPort -in $ports) { break }
        }
        Start-Sleep -Milliseconds 300
    } while ($deadline.Elapsed.TotalSeconds -lt 45)
    if ($runningCore.Count -ne 1 -or $mixedPort -notin $ports -or $apiPort -notin $ports) {
        $observed = @(Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -OperationTimeoutSec 5 |
            ForEach-Object { "$($_.ProcessId):$($_.ParentProcessId):$($_.ExecutablePath)" }) -join ', '
        throw "$App 的 sing-box 未确认就绪。作业 PID：$($owned -join ',')，内核 PID/父 PID/路径：$observed，配置存在：$(Test-Path -LiteralPath $configPath)，端口：$($ports -join ',')。"
    }
    $diagnostic = @{}
    $corePid = [int]$runningCore[0].ProcessId
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $snapshot = @(Get-Snapshot $Job $App $CoreExe $diagnostic)
        $core = @($snapshot | Where-Object { $_.pid -eq $corePid -and $_.branch -eq 'sing-box' })
        if ($core.Count -eq 1) { break }
        Start-Sleep -Milliseconds 225
    }
    if ($core.Count -ne 1) {
        $observed = @($snapshot | ForEach-Object { "$($_.pid)/$($_.name)/$($_.branch)" }) -join ', '
        throw "$App 的内核 PID $corePid 已监听，但进程树中未匹配：$($diagnostic.snapshot)。快照：$observed。"
    }
    if (@($listeners | Where-Object LocalAddress -NE '127.0.0.1').Count) {
        throw "$App 的 sing-box 出现非回环 TCP 监听。"
    }
    Assert-Sha256 $CoreExe $build.baseline.core_sha256
    Assert-ProxyUnchanged
    $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json -AsHashtable
    $controller = $config.experimental.clash_api
    $node = @($config.outbounds | Where-Object { $_.type -eq 'socks' -and
        $_.server -eq '127.0.0.1' -and $_.server_port -eq $socksPort })
    if ($controller.external_controller -cne "127.0.0.1:$apiPort" -or $controller.default_mode -cne 'global' -or
        -not $controller.secret -or $config.route.final -cne 'proxy' -or $node.Count -ne 1 -or
        @($config.inbounds | Where-Object { $_.listen -cne '127.0.0.1' -or $_.type -eq 'tun' }).Count) {
        throw "$App 的 sing-box 活动配置与回环基准不符。"
    }
    $status = Get-Content -LiteralPath "$DataRoot/data/store.json" -Raw | ConvertFrom-Json -AsHashtable
    if ($status.settings.capture_mode -cne 'off' -or $status.settings.tun_enabled -or $status.settings.allow_lan) {
        throw "$App 的系统代理、TUN 或 LAN 配置与夹具不符。"
    }
    $version = Get-CoreApi 'version' $controller.secret
    $selector = Get-CoreApi 'proxies/proxy' $controller.secret
    if ($selector.now -cne $node[0].tag) { throw "$App 的 sing-box 未选中回环 SOCKS5 节点。" }
    $null = Get-CoreApi 'connections' $controller.secret
    [pscustomobject]@{
        pid = $core[0].pid; started_utc = $core[0].started_utc; secret = $controller.secret
        evidence = [ordered]@{
            pid = $core[0].pid; parent_pid = $core[0].parent_pid
            started_utc = $core[0].started_utc; sha256 = $build.baseline.core_sha256
            capture_mode = 'off'; outbound_tag = $selector.now; clash_version = $version
            listeners = @($listeners | Sort-Object LocalPort | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort)" })
        }
    }
}

function Read-TrafficEvidence([LoopbackTraffic]$Fixture, $ActiveCore) {
    $receipts = @($Fixture.Evidence())
    $active = @($receipts | Where-Object { $_.SocksAccepted -and $_.HttpAccepted -and
        $_.ReceivedPayloadBytes -gt 0 -and -not $_.Completed })
    $snapshot = Get-CoreApi 'connections' $ActiveCore.secret
    $sourcePorts = @($active | ForEach-Object { [string]$_.ClientPort })
    $matched = @($snapshot.connections | Where-Object {
        [string]$_.metadata.sourcePort -in $sourcePorts -and [string]$_.metadata.destinationPort -eq "$originPort" -and
        $_.metadata.network -eq 'tcp' -and ($_.metadata.destinationIP -eq '127.0.0.1' -or $_.metadata.host -eq '127.0.0.1')
    } | ForEach-Object {
        [ordered]@{
            id = $_.id; source_port = [int]$_.metadata.sourcePort; chains = @($_.chains)
            download_bytes = [long]$_.download; upload_bytes = [long]$_.upload
        }
    })
    [ordered]@{
        active_connections = $active.Count
        completed_requests = @($receipts | Where-Object Completed).Count
        received_payload_bytes = [long]($receipts | Measure-Object ReceivedPayloadBytes -Sum).Sum
        clash_matched_connections = $matched.Count; clash_connections = $matched
        clash_download_total_bytes = [long]$snapshot.downloadTotal
        clash_upload_total_bytes = [long]$snapshot.uploadTotal
    }
}

function Read-Scenario([IntPtr]$Window, [string]$Scenario) {
    $shell = "$env:SystemRoot/System32/WindowsPowerShell/v1.0/powershell.exe"
    $script = "$PSScriptRoot/Read-PreviewWindow.ps1".Replace("'", "''")
    $command = '[Console]::OutputEncoding = [Text.Encoding]::UTF8; ' +
        "& ([scriptblock]::Create([IO.File]::ReadAllText('$script'))) -Window $($Window.ToInt64()) -Scenario $Scenario"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    try {
        Invoke-Captured $shell @('-NoProfile','-NonInteractive','-STA','-EncodedCommand',$encoded) 18 | ConvertFrom-Json
    } catch {
        [pscustomobject]@{ confirmed = $false; error = $_.Exception.Message }
    }
}

function Read-FlutterScenario([IntPtr]$Window, [string]$Scenario) {
    # Windows UIA can expose only a generic FLUTTERVIEW. The app's native
    # title includes the selected page and real node count after IPC loads.
    $heading = if ($Scenario -eq 'nodes') { '节点' } else { '概览' }
    $expected = "Satelite · Flutter · $heading · $($nodes.Count)"
    if ($Scenario -eq 'nodes' -and -not [PreviewWindow]::OpenNodes($Window)) {
        throw '无法点击 Flutter 窗口的节点导航。'
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $title = [PreviewWindow]::Title($Window)
        if ($title -ceq $expected) {
            return [pscustomobject]@{ confirmed = $true; method = 'native_title'; title = $title }
        }
        Start-Sleep -Milliseconds 250
    } while ($clock.Elapsed.TotalSeconds -lt 15)
    [pscustomobject]@{ confirmed = $false; method = 'native_title'; title = $title; expected = $expected }
}

function Confirm-FlutterAuxiliaryPages([IntPtr]$Window, [int]$Round) {
    foreach ($page in @(
        @{ name = 'profiles'; title = '配置'; y = 216 },
        @{ name = 'traffic'; title = '流量'; y = 270 },
        @{ name = 'logs'; title = '日志'; y = 324 },
        @{ name = 'settings'; title = '设置'; y = 378 }
    )) {
        if (-not [PreviewWindow]::ClickClient($Window, 80, $page.y)) {
            throw "无法点击 Flutter $($page.title) 导航。"
        }
        $expected = "Satelite · Flutter · $($page.title) · $($nodes.Count)"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ([PreviewWindow]::Title($Window) -cne $expected) {
            if ($clock.Elapsed.TotalSeconds -ge 10) {
                throw "未确认 Flutter $($page.title) 页面。"
            }
            Start-Sleep -Milliseconds 200
        }
        $file = "flutter-$Round-$($page.name).png"
        if ((Save-Client $Window "$out/$file") -cne $file) {
            throw "无法保存 Flutter $($page.title) 页面截图。"
        }
    }
}

function Save-Client([IntPtr]$Window, [string]$Path) {
    try {
        Add-Type -AssemblyName System.Drawing.Common
        $null = [PreviewWindow]::SetForegroundWindow($Window)
        Start-Sleep -Milliseconds 250
        if ([PreviewWindow]::GetForegroundWindow() -ne $Window) { return '目标窗口无法置前。' }
        $area = [PreviewWindow]::ClientBounds($Window)
        $image = [Drawing.Bitmap]::new($area.Width, $area.Height)
        try {
            $graphics = [Drawing.Graphics]::FromImage($image)
            try {
                $graphics.CopyFromScreen($area.Left, $area.Top, 0, 0, $image.Size)
                $image.Save($Path, [Drawing.Imaging.ImageFormat]::Png)
            } finally { $graphics.Dispose() }
        } finally { $image.Dispose() }
        Split-Path $Path -Leaf
    } catch { $_.Exception.Message }
}

function Assert-TrayForwarding([IntPtr]$Window, [PreviewJob]$Job, [string]$CoreExe, $ActiveCore,
    [LoopbackTraffic]$Fixture) {
    $before = Read-TrafficEvidence $Fixture $ActiveCore
    if (-not [PreviewWindow]::PostMessage($Window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw '无法向 Flutter 窗口发送关闭消息。'
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (-not [PreviewWindow]::IsWindowVisible($Window)) { break }
        Start-Sleep -Milliseconds 100
    } while ($clock.Elapsed.TotalSeconds -lt 5)
    if ([PreviewWindow]::IsWindowVisible($Window)) { throw 'Flutter 关闭窗口后没有隐藏到托盘。' }
    if ($Job.RootId -notin @($Job.ProcessIds())) { throw 'Flutter 窗口关闭后程序已退出。' }
    $hidden = Read-TrafficEvidence $Fixture $ActiveCore
    do {
        Start-Sleep -Milliseconds 175
        $after = Read-TrafficEvidence $Fixture $ActiveCore
        if ($after.received_payload_bytes -gt $hidden.received_payload_bytes -and
            $after.clash_matched_connections -gt 0) { break }
    } while ($clock.Elapsed.TotalSeconds -lt 6)
    $rows = @(Get-Snapshot $Job 'flutter' $CoreExe)
    if ([PreviewWindow]::Find($Job.RootId) -ne [IntPtr]::Zero -or
        @($rows | Where-Object { $_.pid -eq $ActiveCore.pid -and $_.started_utc -eq $ActiveCore.started_utc }).Count -ne 1 -or
        $after.received_payload_bytes -le $hidden.received_payload_bytes -or $after.clash_matched_connections -eq 0) {
        throw 'Flutter 隐藏后未观察到原 Rust 后端与 sing-box 继续转发。'
    }
    [ordered]@{
        verified = $true; core_pid = $ActiveCore.pid
        before_close = $before; first_hidden = $hidden; after_hidden = $after
    }
}

function Measure-Page([string]$App, [int]$Round, [string]$Scenario, [IntPtr]$Window,
    [PreviewJob]$Job, [string]$CoreExe, $ActiveCore, [int]$Width, [int]$Height, [int]$Dpi, $Check) {
    $trial = [ordered]@{
        app = $App; round = $Round; scenario = $Scenario; core = $ActiveCore.evidence
        started_utc = [DateTime]::UtcNow.ToString('o'); verified = $false; tray_hide_verified = $false
        expected_requests = $expectedRequests; expected_payload_bytes = $expectedPayloadBytes
        tray = $null; failure = $null
    }
    $trafficTrials.Add($trial)
    $fixture = $null
    try {
        $fixture = [LoopbackTraffic]::new($mixedPort, $socksPort, $originPort)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $transfer = $fixture.Start()
        foreach ($index in 1..$sampleCount) {
            $targetMs = 1000 * ($warmupSeconds + ($index - 1) * $intervalSeconds)
            $waitMs = $targetMs - $clock.ElapsedMilliseconds
            if ($waitMs -gt 0) { Start-Sleep -Milliseconds $waitMs }
            $rows = @()
            $evidence = $null
            $diagnostic = @{}
            for ($attempt = 0; $attempt -lt 5; $attempt++) {
                if ($transfer.IsCompleted) {
                    $transfer.GetAwaiter().GetResult()
                    throw "$App $Scenario 流量在完成采样前已经结束。"
                }
                $rows = @(Get-Snapshot $Job $App $CoreExe $diagnostic)
                $sampledAt = [DateTime]::UtcNow.ToString('o')
                $evidence = Read-TrafficEvidence $fixture $ActiveCore
                if ($rows.Count -gt 0 -and $evidence.clash_matched_connections -gt 0) { break }
                Start-Sleep -Milliseconds 225
            }
            if ($rows.Count -eq 0 -or $evidence.clash_matched_connections -eq 0 -or
                @($rows | Where-Object { $_.pid -eq $ActiveCore.pid -and $_.started_utc -eq $ActiveCore.started_utc }).Count -ne 1 -or
                [PreviewWindow]::Find($Job.RootId) -ne $Window -or [PreviewWindow]::GetForegroundWindow() -ne $Window) {
                $trial.last_sample_evidence = $evidence
                throw "$App $Scenario 采样不稳定。进程快照：$($diagnostic.snapshot)，活动连接：$($evidence.clash_matched_connections)。"
            }
            $area = [PreviewWindow]::ClientBounds($Window)
            if ($area.Width -ne $Width -or $area.Height -ne $Height) {
                throw "$App 客户区为 $($area.Width)×$($area.Height)，期望 ${Width}×${Height}。"
            }
            $samples.Add([ordered]@{
                app = $App; scenario = $Scenario; round = $Round; index = $index
                sampled_utc = $sampledAt; elapsed_ms = $clock.ElapsedMilliseconds
                hwnd = ('0x{0:X}' -f $Window.ToInt64()); client_width = $area.Width; client_height = $area.Height; dpi = $Dpi
                core_pid = $ActiveCore.pid; processes = $rows; traffic = $evidence
            })
        }
        $Check.screenshot = Save-Client $Window "$out/$App-$Round-$Scenario.png"
        if ($App -eq 'flutter' -and $Scenario -eq 'nodes') {
            $trial.tray = Assert-TrayForwarding $Window $Job $CoreExe $ActiveCore $fixture
            $trial.tray_hide_verified = $true
        }
        $transfer.WaitAsync([TimeSpan]::FromSeconds(30)).GetAwaiter().GetResult()
        $trial.elapsed_ms = $clock.ElapsedMilliseconds
        $receipts = @($fixture.Evidence())
        if ($receipts.Count -ne $expectedRequests -or @($receipts | Where-Object {
            -not $_.SocksAccepted -or -not $_.HttpAccepted -or -not $_.Completed -or
            $_.ReceivedPayloadBytes -ne [LoopbackTraffic]::PayloadBytes
        }).Count -or $fixture.RejectedConnections) {
            throw "$App $Scenario 的 SOCKS5、源站或客户端流量校验失败。"
        }
        $trial.verified = $true
        Write-Host "$App 第 $Round 轮 $Scenario：已验证 $expectedRequests 个 SOCKS5 请求、$expectedPayloadBytes 字节。"
    } catch {
        $trial.failure = $_.Exception.Message
        throw
    } finally {
        if ($fixture) {
            try { $fixture.Dispose() } finally {
                $receipts = @($fixture.Evidence())
                $trial.requests = $receipts
                $trial.socks_requests = @($receipts | Where-Object SocksAccepted).Count
                $trial.origin_requests = @($receipts | Where-Object HttpAccepted).Count
                $trial.completed_requests = @($receipts | Where-Object Completed).Count
                $trial.received_payload_bytes = [long]($receipts | Measure-Object ReceivedPayloadBytes -Sum).Sum
                $trial.rejected_connections = $fixture.RejectedConnections
                $trial.refused_socks_destinations = $fixture.RefusedDestinations
            }
        }
    }
}

function Measure-App([string]$App, [int]$Round, [string]$Exe) {
    $root = Split-Path $Exe -Parent
    $dataRoot = $dataRoots["$App-$Round"]
    $coreExe = $stagedCores["$App-$Round"]
    Assert-PortsFree
    if ($App -eq 'flutter') {
        $env:SATELITE_PREVIEW_DATA_DIR = $dataRoot
        $env:SATELITE_PREVIEW_BACKEND = $backendExe
    } else {
        Remove-Item Env:SATELITE_PREVIEW_DATA_DIR, Env:SATELITE_PREVIEW_BACKEND -ErrorAction SilentlyContinue
    }
    $job = [PreviewJob]::new($Exe, $root)
    $window = [IntPtr]::Zero
    $shutdown = [ordered]@{ app = $App; round = $Round; pid = $job.RootId; requested = $false; forced = $false; exited = $false }
    $shutdowns.Add($shutdown)
    try {
        Write-Host "启动 $App，轮次 $Round，PID $($job.RootId)。"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            $window = [PreviewWindow]::Find($job.RootId)
            if ($window -ne [IntPtr]::Zero -and @(Get-Snapshot $job $App).Count -gt 0) { break }
            Start-Sleep -Milliseconds 600
        } while ($clock.Elapsed.TotalSeconds -lt 60)
        if ($clock.Elapsed.TotalSeconds -ge 60) { throw "$App 缺少可见、响应的窗口或所需子进程。" }
        $dpi = [PreviewWindow]::Dpi($window)
        if ($dpi -lt 96) { throw "$App 无法读取窗口 DPI。" }
        $targetWidth = [int][Math]::Round(960 * $dpi / 96)
        $targetHeight = [int][Math]::Round(720 * $dpi / 96)
        if (-not [PreviewWindow]::Resize($window, $targetWidth, $targetHeight)) {
            throw "$App 无法调整客户区。"
        }
        $activeCore = $null
        foreach ($scenario in @('overview','nodes')) {
            $null = [PreviewWindow]::SetForegroundWindow($window)
            Start-Sleep -Milliseconds 350
            if ([PreviewWindow]::GetForegroundWindow() -ne $window) { throw "$App 窗口无法置前。" }
            $uia = if ($App -eq 'flutter') {
                Read-FlutterScenario $window $scenario
            } else {
                Read-Scenario $window $scenario
            }
            $check = [ordered]@{ app = $App; round = $Round; scenario = $scenario; uia = $uia; screenshot = $null }
            $checks.Add($check)
            if (-not $uia.confirmed) { throw "$App $scenario 页面确认失败。" }
            if ($scenario -eq 'overview') {
                Assert-PortsFree
                if ($App -eq 'flutter') {
                    # 960 DIP 下用双列布局。按钮位于左侧状态卡的右上角。
                    $fallbackX = if ([version]$build.preview_version -ge [version]'0.2.5') { 486 } else { 855 }
                    $clicked = [PreviewWindow]::ClickClient($window, $fallbackX, 148)
                    $check.proxy_start = @{ method = 'native_click'; clicked = $clicked }
                    if (-not $clicked) { throw '无法点击 Flutter 概览的代理启动按钮。' }
                } else {
                    $check.proxy_start = Read-Scenario $window 'start-proxy'
                    if (-not $check.proxy_start.confirmed) { throw '无法通过 Windows UIA 启动旧版代理。' }
                }
                $activeCore = Get-ActiveCore $job $App $dataRoot $coreExe
                if ($App -eq 'legacy') {
                    $check.proxy_running = Read-Scenario $window 'proxy-running'
                    if (-not $check.proxy_running.confirmed) { throw '旧版概览未显示代理已启动。' }
                }
            }
            Measure-Page $App $Round $scenario $window $job $coreExe $activeCore $targetWidth $targetHeight $dpi $check
            if ($App -eq 'flutter' -and $scenario -eq 'overview') {
                Confirm-FlutterAuxiliaryPages $window $Round
            }
        }
        Assert-ProxyUnchanged
    } catch {
        $shutdown.failure = $_.Exception.Message
        if ($window -ne [IntPtr]::Zero -and [PreviewWindow]::Find($job.RootId) -eq $window) {
            $shutdown.failure_screenshot = Save-Client $window "$out/$App-$Round-failure.png"
        }
        throw
    } finally {
        try {
            if ($window -ne [IntPtr]::Zero -and $job.RootId -in $job.ProcessIds()) {
                if ($App -eq 'flutter') {
                    if (-not [PreviewWindow]::IsWindowVisible($window)) {
                        $null = [PreviewWindow]::ShowWindowAsync($window, 5)
                        Start-Sleep -Milliseconds 300
                    }
                    if ([PreviewWindow]::Find($job.RootId) -eq $window) {
                        $null = [PreviewWindow]::SetForegroundWindow($window)
                        Start-Sleep -Milliseconds 150
                        $shutdown.requested = [PreviewWindow]::RequestExit($window)
                    }
                    $shutdown.method = 'ctrl-q'
                } elseif ([PreviewWindow]::Find($job.RootId) -eq $window) {
                    $shutdown.requested = [PreviewWindow]::PostMessage($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
                    $shutdown.method = 'wm_close'
                }
            }
            for ($i = 0; $i -lt 40 -and $job.ProcessIds().Count; $i++) { Start-Sleep -Milliseconds 250 }
            if ($job.ProcessIds().Count) {
                $shutdown.forced = $true
                $job.Terminate()
                for ($i = 0; $i -lt 20 -and $job.ProcessIds().Count; $i++) { Start-Sleep -Milliseconds 250 }
            }
            if ($job.ProcessIds().Count) { throw "$App 作业内仍有进程。" }
            $shutdown.exited = $true
        } finally { $job.Dispose() }
    }
}

if (-not [Environment]::UserInteractive -or [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
    throw 'runner 缺少可交互的 Windows 桌面会话。'
}
$x86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
$runtimePaths = @("$x86/Microsoft/EdgeWebView/Application",
    "$env:ProgramFiles/Microsoft/EdgeWebView/Application",
    "$env:LOCALAPPDATA/Microsoft/EdgeWebView/Application")
$runtimeCandidates = foreach ($base in $runtimePaths) {
    if (Test-Path -LiteralPath $base -PathType Container) {
        Get-ChildItem -LiteralPath $base -Directory | Where-Object {
            ($_.Name -as [version]) -and (Test-Path -LiteralPath "$($_.FullName)/msedgewebview2.exe" -PathType Leaf)
        }
    }
}
$runtime = $runtimeCandidates | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
if (-not $runtime) { throw 'Windows runner 缺少预装的 WebView2 Runtime。' }
$env:WEBVIEW2_BROWSER_EXECUTABLE_FOLDER = $runtime.FullName
$webviewExe = Join-Path $runtime.FullName 'msedgewebview2.exe'
Remove-Item Env:WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS, Env:WEBVIEW2_USER_DATA_FOLDER -ErrorAction SilentlyContinue

$nodes = @(1..24 | ForEach-Object {
    $port = $socksPort - 1 + $_
    $key = [Text.Encoding]::UTF8.GetBytes(('127.0.0.1|{0}|socks5||' -f $port))
    $digest = [Security.Cryptography.SHA256]::HashData($key)
    @{
        subscription_id = 'ci-fixture'; id = [Convert]::ToHexString($digest).Substring(0,32).ToLowerInvariant()
        name = 'CI-Fixture-{0:D3}' -f $_; protocol = 'socks5'; server = '127.0.0.1'; port = $port
        config = @{ protocol = 'socks5' }
    }
})
$uris = @($nodes | ForEach-Object { 'socks5://127.0.0.1:{0}#{1}' -f $_.port, $_.name })
Write-JsonFile "$out/fixture.json" @{
    schema_version = 10
    subscriptions = @(@{
        id = 'ci-fixture'; name = 'CI Fixture'; enabled = $true; auto_update = $false
        node_count = $nodes.Count; last_update = 1700000000
        source = @{ kind = 'file'; path = 'satelite:text'; profile = 'text'; content = $uris -join [char]10 }
    })
    nodes = $nodes; node_order = @($nodes | ForEach-Object { $_.id })
    settings = @{
        mixed_port = $mixedPort; api_port = $apiPort; allow_lan = $false; capture_mode = 'off'; tun_enabled = $false
        auto_start_proxy = $false; silent_start = $false; launch_at_login = $false; close_to_tray = $false
        auto_select = 'off'; mix_mode = $true; locale = 'en'; current_node_id = $nodes[0].id
        core_type = 'singbox'; runtime_source = 'generated'; multi_core_enabled = $false
        outbound_mode = 'global'; bypass_lan = $false; probe_url = 'http://127.0.0.1:9/'
    }
}
$fixtureHash = (Get-FileHash -LiteralPath "$out/fixture.json").Hash.ToLowerInvariant()
$flutterFixture = Get-Content -LiteralPath "$out/fixture.json" -Raw | ConvertFrom-Json -AsHashtable
# The old host should exit on WM_CLOSE, while the Flutter test separately
# validates that its persisted tray preference keeps the live core forwarding.
$flutterFixture.settings.close_to_tray = $true
Write-JsonFile "$out/fixture-flutter.json" $flutterFixture
$flutterFixtureHash = (Get-FileHash -LiteralPath "$out/fixture-flutter.json").Hash.ToLowerInvariant()
$legacyRuns = @(1..2 | ForEach-Object {
    $target = "$work/legacy-$_"
    Copy-Item -LiteralPath $legacy -Destination $target -Recurse
    (Resolve-Path -LiteralPath "$target/satelite-proxy.exe").Path
})
$backendExe = (Resolve-Path -LiteralPath $backend).Path
$frontendExe = (Resolve-Path -LiteralPath $frontend).Path
$dataRoots = [ordered]@{}
$stagedCores = [ordered]@{}
foreach ($app in @('legacy','flutter')) {
    foreach ($round in 1..2) {
        $key = "$app-$round"
        $dataRoot = if ($app -eq 'legacy') { Split-Path $legacyRuns[$round - 1] -Parent } else { "$work/fixture-$key" }
        $dataRoot = [IO.Path]::GetFullPath($dataRoot)
        if ($app -eq 'flutter') { $null = New-Item -ItemType Directory -Path $dataRoot }
        Install-Fixture $dataRoot -CloseToTray:($app -eq 'flutter')
        # Both builds prefer the staged app-data binary over the bundled file.
        # Stage the pinned copy before installing executable-path firewall rules.
        $null = New-Item -ItemType Directory -Path "$dataRoot/bin" -Force
        $staged = [IO.Path]::GetFullPath((Join-Path $dataRoot 'bin/sing-box.exe'))
        Copy-Item -LiteralPath "$legacy/$core" -Destination $staged
        Assert-Sha256 $staged $build.baseline.core_sha256
        $dataRoots[$key] = $dataRoot
        $stagedCores[$key] = $staged
    }
}
$subscriptionPort = 49152 + (($mixedPort * 31 + $apiPort) % 16384)
$reservedPorts = @($mixedPort, $apiPort, $socksPort, $originPort, $subscriptionPort, 26487)
$samples = [Collections.Generic.List[object]]::new()
$checks = [Collections.Generic.List[object]]::new()
$trafficTrials = [Collections.Generic.List[object]]::new()
$shutdowns = [Collections.Generic.List[object]]::new()
$rules = [Collections.Generic.List[string]]::new()
$failure = $null
$proxyVerified = $false
$ruleCleanupErrors = [Collections.Generic.List[string]]::new()
$httpHandler = [Net.Http.HttpClientHandler]::new()
$httpHandler.UseProxy = $false
$httpHandler.AllowAutoRedirect = $false
$http = [Net.Http.HttpClient]::new($httpHandler)
$http.Timeout = [TimeSpan]::FromSeconds(2)
try {
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    if ($profiles.Count -ne 3 -or @($profiles | Where-Object Enabled -NE True).Count) {
        throw 'Windows Defender 防火墙配置未启用，跳过应用执行。'
    }
    $internet = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $proxyFields = @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL')
    $proxyBefore = Get-ItemProperty -LiteralPath $internet | Select-Object -Property $proxyFields
    if ($proxyBefore.ProxyEnable -or $proxyBefore.AutoConfigURL) { throw 'runner 已启用系统代理或 PAC。' }
    $programs = @($frontendExe, $backendExe, $webviewExe, "$preview/$core") + $legacyRuns +
        @($legacyRuns | ForEach-Object { Join-Path (Split-Path $_ -Parent) $core }) + @($stagedCores.Values)
    # Preserve local app/IPC traffic while denying every routable non-loopback
    # IPv4/IPv6 target for the benchmark executables and the WebView2 Runtime.
    $blockedAddresses = @('0.0.0.0-126.255.255.255', '128.0.0.0-255.255.255.255',
        '::2-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff')
    foreach ($program in $programs) {
        $rule = "SatelitePreview-$([guid]::NewGuid().ToString('N'))"
        $rules.Add($rule)
        $argsForRule = @{
            Name = $rule; DisplayName = $rule; Direction = 'Outbound'; Action = 'Block'
            Enabled = 'True'; Profile = 'Any'; Program = (Resolve-Path -LiteralPath $program).Path
            RemoteAddress = $blockedAddresses
        }
        $null = New-NetFirewallRule @argsForRule
        $null = Get-NetFirewallRule -Name $rule -PolicyStore ActiveStore
    }
    $versions = [ordered]@{}
    foreach ($app in @('legacy','flutter')) {
        $coreExe = if ($app -eq 'legacy') { "$work/legacy-1/$core" } else { "$preview/$core" }
        Assert-Sha256 $coreExe $build.baseline.core_sha256
        $reported = Invoke-Captured (Resolve-Path -LiteralPath $coreExe).Path @('version') 15
        $expected = [regex]::Escape($build.baseline.core_version)
        if ($reported -notmatch "(?m)^sing-box version $expected(?:\s|$)") { throw "$app 内核版本不符。" }
        $versions[$app] = $reported.Trim()
    }
    Write-JsonFile "$out/core-versions.json" $versions
    Test-Backend
    Measure-App 'legacy' 1 $legacyRuns[0]
    Measure-App 'flutter' 1 $frontendExe
    Measure-App 'flutter' 2 $frontendExe
    Measure-App 'legacy' 2 $legacyRuns[1]
    Assert-ProxyUnchanged
    Assert-PortsFree
    $proxyVerified = $true
} catch {
    $failure = $_
} finally {
    try {
        $http.Dispose()
        foreach ($rule in $rules) {
            try {
                Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
                if (Get-NetFirewallRule -Name $rule -PolicyStore ActiveStore -ErrorAction SilentlyContinue) {
                    throw '规则仍在生效。'
                }
            } catch { $ruleCleanupErrors.Add("$rule $($_.Exception.Message)") }
        }
    } finally {
        Write-JsonFile "$out/samples.json" $samples.ToArray()
        Write-JsonFile "$out/window-checks.json" $checks.ToArray()
        Write-JsonFile "$out/traffic.json" $trafficTrials.ToArray()
        Write-JsonFile "$out/environment.json" @{
            os = [Environment]::OSVersion.VersionString; logical_processors = [Environment]::ProcessorCount
            runner_image = $env:ImageOS; runner_image_version = $env:ImageVersion
            webview2_version = $runtime.Name; fixture_sha256 = $fixtureHash
            flutter_fixture_sha256 = $flutterFixtureHash
            rounds = 2; warmup_seconds = $warmupSeconds; interval_seconds = $intervalSeconds; sample_count_per_trial = $sampleCount
            capture_mode = 'off'; core_running = $samples.Count -eq (8 * $sampleCount)
            test_traffic = @($trafficTrials.ToArray() | Where-Object { $_.verified }).Count -eq 8
            tray_hide_verified = @($trafficTrials.ToArray() | Where-Object { $_.tray_hide_verified }).Count -eq 2
            windows_proxy_unchanged = $proxyVerified; cdp = $false
            mixed_port = $mixedPort; api_port = $apiPort
            app_shutdown = $shutdowns.ToArray()
            firewall_cleanup_errors = $ruleCleanupErrors.ToArray()
            traffic = @{
                scheme = 'socks5'; bind_address = '127.0.0.1'; outbound_socks_port = $socksPort; http_origin_port = $originPort
                concurrency = [LoopbackTraffic]::Lanes; requests_per_page = $expectedRequests
                payload_bytes_per_request = [LoopbackTraffic]::PayloadBytes; payload_bytes_per_page = $expectedPayloadBytes
                paced_chunk_bytes = [LoopbackTraffic]::ChunkBytes; paced_chunk_interval_ms = [LoopbackTraffic]::ChunkIntervalMs
            }
            failure = if ($failure) { $failure.Exception.Message } else { $null }
        }
    }
}
if ($failure) { throw $failure }
if ($ruleCleanupErrors.Count) { throw "runner 防火墙规则清理失败：$($ruleCleanupErrors -join '；')" }
& "$PSScriptRoot/Write-Comparison.ps1" -Directory $out
