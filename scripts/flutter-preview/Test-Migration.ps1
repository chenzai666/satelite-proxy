[CmdletBinding()]
param([Parameter(Mandatory)][string]$WorkDir)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
$exe = "$work/package/Satelite-Flutter-Preview/satelite-proxy.exe"
$artifact = Get-Content -LiteralPath "$work/measurements/build.json" -Raw | ConvertFrom-Json
Assert-Sha256 $exe $artifact.backend_exe_sha256

$root = "$work/migration-fixtures"
if (Test-Path -LiteralPath $root) { throw '迁移测试目录已存在。' }
$null = New-Item -ItemType Directory -Path $root
$portable = "$root/portable"
$appData = "$root/roaming"
$installed = "$appData/com.satelite.proxy"
$preview = "$root/new-preview"
$second = "$root/installed-preview"
$rawBody = "socks5://synthetic.example:1080"
$customBody = '{"log":{"level":"warn"},"inbounds":[],"outbounds":[]}'

function New-MigrationSource([string]$Folder) {
    $null = New-Item -ItemType Directory -Force -Path "$Folder/data/rules",
        "$Folder/subscriptions", "$Folder/config", "$Folder/remote-rule-sets",
        "$Folder/webview/Default/Local Storage/leveldb", "$Folder/logs", "$Folder/bin"
    $store = @{
        schema_version = 9
        settings = @{
            mixed_port = 2080; api_port = 29090; close_to_tray = $true
            launch_at_login = $true; auto_start_proxy = $true
            clash_api_secret = 'synthetic-old-session-secret'
        }
        subscriptions = @(
            @{
                id = 'synthetic-file'; name = '合成文件'; enabled = $true
                last_update = 1; node_count = 0; auto_update = $true
                source = @{ kind = 'file'; path = "$Folder/external.txt" }
            }
            @{
                id = 'synthetic-custom'; name = '合成自写'; enabled = $false
                last_update = 1; node_count = 0
                source = @{ kind = 'custom'; config_kind = 'singbox'; content = $customBody }
            }
        )
        nodes = @()
        rule_sets = @(
            @{
                id = 'synthetic-local'; name = '合成本地规则'; builtin = $false; rules = @()
            }
            @{
                id = 'synthetic-remote'; name = '合成远程规则'; builtin = $false; rules = @()
                remote = @{
                    url = 'https://example.invalid/synthetic.srs'; update_interval = 'disabled'
                    target = 'proxy'; local_path = "$Folder/remote-rule-sets/synthetic.srs"
                    download_status = 'ready'; rule_count = 10
                }
            }
        )
    }
    Write-JsonFile "$Folder/data/store.json" $store
    Set-Content -LiteralPath "$Folder/subscriptions/synthetic-file.txt" -Value $rawBody -NoNewline
    Set-Content -LiteralPath "$Folder/data/rules/synthetic-local.list" -Value '# synthetic local rule' -NoNewline
    Set-Content -LiteralPath "$Folder/data/ui_mode" -Value 'simple' -NoNewline
    Set-Content -LiteralPath "$Folder/data/window_size_simple" -Value '460 760 200 200' -NoNewline
    foreach ($relative in @('config/active.json', 'logs/app.log', 'bin/runner.tmp',
        'system-proxy-owner.json', '.preview.lock', 'remote-rule-sets/synthetic.srs',
        'webview/Default/Local Storage/leveldb/LOCK')) {
        Set-Content -LiteralPath "$Folder/$relative" -Value 'synthetic runtime state' -NoNewline
    }
    $store
}

function Open-MigrationBackend([string]$Target, [string]$Switch = '--flutter-migrate') {
    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    $start.ArgumentList.Add($Switch)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.Environment['APPDATA'] = $appData
    $start.Environment['SATELITE_PREVIEW_DATA_DIR'] = $Target
    $process = [Diagnostics.Process]::Start($start)
    @{ process = $process; stderr = $process.StandardError.ReadToEndAsync(); id = 0 }
}

function Close-MigrationBackend([hashtable]$Session) {
    $process = $Session.process
    try {
        $process.StandardInput.Close()
        if (-not $process.WaitForExit(20000)) {
            $process.Kill()
            $process.WaitForExit()
            throw '迁移检查子进程未正常退出。'
        }
        if ($process.ExitCode -ne 0) {
            throw "迁移检查子进程退出码 $($process.ExitCode)：$($Session.stderr.GetAwaiter().GetResult())"
        }
    } finally {
        $process.Dispose()
    }
}

function Invoke-MigrationRpc([hashtable]$Session, [string]$Method, [hashtable]$Parameters = @{}) {
    $Session.id++
    $message = @{ id = $Session.id; method = $Method; params = $Parameters } |
        ConvertTo-Json -Compress -Depth 12
    $Session.process.StandardInput.WriteLine($message)
    $Session.process.StandardInput.Flush()
    $line = $Session.process.StandardOutput.ReadLineAsync().
        WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    if (-not $line) { throw "迁移检查 $Method 未收到响应。" }
    $reply = $line | ConvertFrom-Json -AsHashtable
    if ($reply.id -ne $Session.id -or -not $reply.Contains('result')) {
        throw "迁移检查 $Method 返回格式无效。"
    }
    $reply.result
}

function Get-SourceHashes([string]$Folder) {
    Get-ChildItem -LiteralPath $Folder -Recurse -Force -File |
        Sort-Object FullName | ForEach-Object {
            [IO.Path]::GetRelativePath($Folder, $_.FullName) + ' ' +
                (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        }
}

try {
    $fixture = New-MigrationSource $portable
    $null = New-MigrationSource $installed
    Set-Content -LiteralPath "$portable/portable.flag" -Value 'synthetic' -NoNewline
    $null = New-Item -ItemType Directory -Path $preview, $second
    $session = Open-MigrationBackend $preview
    try {
        $status = Invoke-MigrationRpc $session 'migration_status'
        if (-not ($status.available -and $status.installedAvailable)) {
            throw '空预览或合成安装来源未识别。'
        }
        $params = @{source = 'portable'; portablePath = $portable; uiPreferences = @{
            'satelite.uiMode' = 'pro'
            'satelite.simpleWindowSize' = '{"width":500,"height":800}'
            'satelite.proWindowSize' = '{"width":1050,"height":800}'
            'simple.nodes.sortMode' = 'name'
            'nodes.sortMode' = 'latency'
            'nodes.viewMode' = 'grid'
            'nodes.favoritesOnly' = '1'
            'satelite.uiMotion' = 'reduced'
            'satelite.serviceStatus.visibleIds' = '["github","unknown","youtube","github"]'
            'satelite.accent' = '#123abc'
            'arbitrary-secret' = 'should-not-be-persisted'
        }}

        $sourceFile = [IO.File]::Open("$portable/data/store.json", [IO.FileMode]::Open,
            [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            if ((Invoke-MigrationRpc $session 'migration_import' $params).imported) {
                throw '迁移接受了正在写入的源文件。'
            }
        } finally {
            $sourceFile.Dispose()
        }
        $fixture.subscriptions[1].source.content =
            '{"experimental":{"cache_file":{"enabled":true,"path":"C:\\legacy\\cache.db"}}}'
        Write-JsonFile "$portable/data/store.json" $fixture
        $result = Invoke-MigrationRpc $session 'migration_import' $params
        if ($result.imported -or $result.message -notlike '*外部文件路径*' -or
            @(Get-ChildItem -LiteralPath $preview -Force).Count -ne 0 -or
            @(Get-ChildItem -LiteralPath $root -Force -Filter '.new-preview.migration-*').Count -ne 0) {
            throw '外部路径迁移失败后，暂存或目标未正确恢复。'
        }
        $fixture.subscriptions[1].source.content = $customBody
        Write-JsonFile "$portable/data/store.json" $fixture
        $sourceBefore = (Get-SourceHashes $portable) -join "`n"
        $result = Invoke-MigrationRpc $session 'migration_import' $params
        if (-not $result.imported) { throw "便携资料迁移失败：$($result.message)" }
        if (((Get-SourceHashes $portable) -join "`n") -cne $sourceBefore) {
            throw '便携来源文件在导入后发生变化。'
        }
        $targetBefore = (Get-SourceHashes $preview) -join "`n"
        if ((Invoke-MigrationRpc $session 'migration_status').available -or
            (Invoke-MigrationRpc $session 'migration_import' $params).imported -or
            ((Get-SourceHashes $preview) -join "`n") -cne $targetBefore) {
            throw '现有预览资料未受重复迁移保护。'
        }
    } finally {
        Close-MigrationBackend $session
    }

    $rawStore = Get-Content -LiteralPath "$preview/data/store.json" -Raw
    $store = $rawStore | ConvertFrom-Json -AsHashtable
    $prefs = Get-Content -LiteralPath "$preview/data/flutter_ui.json" -Raw | ConvertFrom-Json
    if ($store.settings.mixed_port -ne 42080 -or $store.settings.api_port -ne 29090 -or
        $store.settings.auto_start_proxy -or $store.settings.launch_at_login -or
        $store.settings.Contains('clash_api_secret') -or $store.settings.ui_motion -cne 'reduced' -or
        $store.settings.accent -cne '#123abc' -or
        ($store.settings.flutter_service_card_ids -join ',') -cne 'github,youtube' -or
        $store.subscriptions[0].source.content -cne $rawBody -or
        $store.subscriptions[0].source.profile -cne 'text' -or
        $store.subscriptions[0].auto_update -or
        $store.rule_sets[1].remote.Contains('local_path') -or
        $store.rule_sets[1].remote.download_status -cne 'idle' -or
        $rawStore.Contains('should-not-be-persisted')) {
        throw '已提交的 store 未保留合成资料或隔离字段不正确。'
    }
    if ($prefs.mode -cne 'simple' -or $prefs.simple_window.width -ne 460 -or
        $prefs.pro_window.width -ne 1050 -or $prefs.simple_server_sort -cne 'name' -or
        $prefs.pro_node_sort -cne 'latency' -or -not $prefs.pro_node_grid -or
        -not $prefs.pro_favorites_only) {
        throw '原生或 WebView2 界面偏好迁移不正确。'
    }
    if ((Get-Content -LiteralPath "$preview/config/custom-synthetic-custom.json" -Raw) -cne $customBody -or
        (Get-Content -LiteralPath "$preview/subscriptions/synthetic-file.txt" -Raw) -cne $rawBody -or
        (Get-Content -LiteralPath "$preview/data/rules/synthetic-local.list" -Raw) -cne '# synthetic local rule') {
        throw '订阅原文、自写配置或本地规则文件迁移不正确。'
    }
    foreach ($relative in @('config/active.json', 'logs', 'bin', 'remote-rule-sets',
        'webview', 'system-proxy-owner.json', '.preview.lock', 'data/ui_mode')) {
        if (Test-Path -LiteralPath "$preview/$relative") { throw "迁移复制了应排除的文件：$relative" }
    }

    $before = (Get-SourceHashes $installed) -join "`n"
    $session = Open-MigrationBackend $second
    try {
        $result = Invoke-MigrationRpc $session 'migration_import' @{source = 'installed'}
        if (-not $result.imported) { throw "合成安装来源迁移失败：$($result.message)" }
    } finally {
        Close-MigrationBackend $session
    }
    if (((Get-SourceHashes $installed) -join "`n") -cne $before) { throw '安装来源发生变化。' }

    $session = Open-MigrationBackend $preview '--flutter-backend'
    try {
        $loaded = Invoke-MigrationRpc $session 'ui_preferences_get'
        if ($loaded.mode -cne 'simple' -or $loaded.pro_window.width -ne 1050) {
            throw '正常后端未读取迁移后的界面偏好。'
        }
        $other = Open-MigrationBackend $preview
        try {
            $result = Invoke-MigrationRpc $other 'migration_import' @{source = 'installed'}
            if ($result.imported -or $result.message -notlike '*正在使用*') {
                throw '迁移没有遵守正常后端的预览目录锁。'
            }
        } finally {
            Close-MigrationBackend $other
        }
        $null = Invoke-MigrationRpc $session 'shutdown'
    } finally {
        Close-MigrationBackend $session
    }
    Write-JsonFile "$work/measurements/migration.json" @{
        portable = $true; installed = $true; source_unchanged = $true
        locked_source_refused = $true; external_path_rolled_back = $true
        existing_preview_preserved = $true; normal_backend_read = $true; live_preview_refused = $true
    }
} finally {
    $full = (Resolve-Path -LiteralPath $root).ProviderPath
    $expected = [IO.Path]::GetFullPath($root)
    if (-not $full.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw '迁移测试清理目录发生重定向。'
    }
    $items = @(Get-ChildItem -LiteralPath $full -Recurse -Force)
    if ($items.Where({ $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) {
        throw '迁移测试清理发现重定向，保留目录。'
    }
    foreach ($file in $items.Where({ -not $_.PSIsContainer })) {
        Remove-Item -LiteralPath $file.FullName
    }
    if (@(Get-ChildItem -LiteralPath $full -Recurse -Force -File).Count) {
        throw '迁移测试临时文件清理未完成。'
    }
    foreach ($directory in ($items.Where({ $_.PSIsContainer }) | Sort-Object { $_.FullName.Length } -Descending)) {
        [IO.Directory]::Delete($directory.FullName, $false)
    }
    [IO.Directory]::Delete($full, $false)
}
