[CmdletBinding()]
param([Parameter(Mandatory)][string]$WorkDir)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
$out = Join-Path $work 'measurements'
$package = Join-Path $work 'package'
$backendExe = Join-Path $package 'Satelite-Flutter-Preview/satelite-proxy.exe'
$scope = Join-Path $work "mihomo-path-smoke-$([Guid]::NewGuid().ToString('N'))"
$data = Join-Path $scope '预览 数据'
$homeDir = Join-Path $data 'mihomo'
$coreExe = Join-Path $data 'bin/mihomo.exe'
$archive = Join-Path $scope 'mihomo.zip'
$reportPath = Join-Path $out 'mihomo-path-smoke.json'

$version = 'v1.19.34'
$archiveName = "mihomo-windows-amd64-compatible-$version.zip"
$archiveHash = 'cd6738d4648cc1a5f48049a1343b697ab510889d648f045c5c780fc1ab443a79'
# 固定到 MetaCubeX 发布分支的快照，散列取自同一提交中的 .sha256sum。
$geoRevision = '725a031cddf169efd8b336cf7e2ade7d58f375d1'
$geoSource = "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/$geoRevision"
$geoAssets = @(
    @{ source = 'country.mmdb'; name = 'Country.mmdb'; sha256 = '5f1f154a7e42033876932006ecec6439569d021de000c7e00a6d32a7b7514cd9' }
    @{ source = 'geosite.dat'; name = 'GeoSite.dat'; sha256 = '4bcc438ebd2a3508b99279bb384add33247c9138b20d88dc79aac8bdd0fb5ab9' }
)
$report = [ordered]@{
    passed = $false
    mihomo_version = $version
    archive_sha256 = $archiveHash
    geodata_revision = $geoRevision
    geodata_sha256 = @{ 'Country.mmdb' = $geoAssets[0].sha256; 'GeoSite.dat' = $geoAssets[1].sha256 }
    preview_data_dir = $data
    started = $false
    geoip_cn_loaded = $false
    backend_exited = $false
    core_exited = $false
    windows_proxy_unchanged = $false
}
$secret = [Guid]::NewGuid().ToString('N')
$backend = $null
$coreProcess = $null
$stderr = $null
$nextId = 0

function Read-WindowsProxy {
    [ordered]@{
        internet = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' |
            Select-Object ProxyEnable, ProxyServer, ProxyOverride, AutoConfigURL
        environment = Get-ItemProperty -LiteralPath 'HKCU:\Environment' |
            Select-Object HTTP_PROXY, HTTPS_PROXY, ALL_PROXY, NO_PROXY
    } | ConvertTo-Json -Compress
}

function Get-SmokePorts {
    $mixed = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $api = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try {
        $mixed.Start()
        $api.Start()
        return $mixed.LocalEndpoint.Port, $api.LocalEndpoint.Port
    } finally {
        $api.Stop()
        $mixed.Stop()
    }
}

function Invoke-MihomoPathRpc([string]$Method) {
    $id = ++$script:nextId
    $request = @{ id = $id; method = $Method } | ConvertTo-Json -Compress
    $backend.StandardInput.WriteLine($request)
    $backend.StandardInput.Flush()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $timeout = [TimeSpan]::FromSeconds(45)
    do {
        $remaining = $timeout - $timer.Elapsed
        if ($remaining -le [TimeSpan]::Zero) { throw "后端 IPC $Method 超时。" }
        $line = $backend.StandardOutput.ReadLineAsync().WaitAsync($remaining).GetAwaiter().GetResult()
        if (-not $line) { throw "后端 IPC $Method 未应答。" }
        $reply = ConvertFrom-Json -InputObject $line -AsHashtable
    } while ($reply.Contains('event') -and -not $reply.Contains('id'))
    if ($reply.id -ne $id -or -not $reply.Contains('result')) {
        throw "后端 IPC $Method 失败：$($line.Replace($secret, '[已隐藏]'))"
    }
    return $reply.result
}

try {
    $null = New-Item -ItemType Directory -Path $out -Force
    $build = Get-Content -LiteralPath (Join-Path $package 'build.json') -Raw | ConvertFrom-Json
    Assert-Sha256 $backendExe $build.backend_exe_sha256
    $report.backend_sha256 = $build.backend_exe_sha256
    $appData = Join-Path $scope 'roaming'
    $localData = Join-Path $scope 'local'
    $null = New-Item -ItemType Directory -Path $scope
    $null = New-Item -ItemType Directory -Path "$data/data", "$data/bin", $homeDir, $appData, $localData

    Receive-Archive "https://github.com/MetaCubeX/mihomo/releases/download/$version/$archiveName" $archive $archiveHash
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try {
        $entries = @($zip.Entries | Where-Object { $_.Name -ceq 'mihomo-windows-amd64-compatible.exe' })
        if ($entries.Count -ne 1) { throw 'Mihomo 发布包应包含唯一的 Windows amd64 可执行文件。' }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $coreExe)
    } finally { $zip.Dispose() }
    $report.core_sha256 = (Get-FileHash -LiteralPath $coreExe -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath "$data/bin/mihomo-version.txt" -Value $version -NoNewline
    foreach ($asset in $geoAssets) {
        Receive-Archive "$geoSource/$($asset.source)" (Join-Path $homeDir $asset.name) $asset.sha256
    }

    # 使用与内存测试同结构的本地 SOCKS 夹具，单独写入 Clash 规则订阅。
    $mixedPort, $apiPort = Get-SmokePorts
    $nodeId = 'b65ffda0b8d2e5162b1a5cbf6285e005'
    $yaml = @'
proxies:
  - {name: CI-Mihomo, type: socks5, server: 127.0.0.1, port: 9}
proxy-groups:
  - {name: CI-Policy, type: select, proxies: [CI-Mihomo, DIRECT]}
rules:
  - GEOIP,CN,DIRECT,no-resolve
  - MATCH,DIRECT
'@
    Write-JsonFile "$data/data/store.json" @{
        schema_version = 10
        subscriptions = @(@{
            id = 'ci-mihomo'; name = 'CI Mihomo'; enabled = $true; auto_update = $false
            node_count = 1; last_update = 1700000000; clash_config = $yaml
            source = @{ kind = 'file'; path = 'satelite:text'; profile = 'text'; content = $yaml }
        })
        nodes = @(@{
            subscription_id = 'ci-mihomo'; id = $nodeId; name = 'CI-Mihomo'; protocol = 'socks5'
            server = '127.0.0.1'; port = 9; config = @{ protocol = 'socks5' }
        })
        node_order = @($nodeId)
        settings = @{
            core_type = 'mihomo'; runtime_source = 'generated'; multi_core_enabled = $false
            mixed_port = $mixedPort; api_port = $apiPort; clash_api_secret = $secret
            outbound_mode = 'rule'; capture_mode = 'off'; tun_enabled = $false; allow_lan = $false
            auto_start_proxy = $false; launch_at_login = $false; auto_select = 'off'; bypass_lan = $false
            current_node_id = $nodeId; probe_url = 'http://127.0.0.1:9/'
        }
    }

    $proxyBefore = Read-WindowsProxy
    $start = [Diagnostics.ProcessStartInfo]::new($backendExe)
    $start.WorkingDirectory = $scope
    $start.ArgumentList.Add('--flutter-backend')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $start.Environment['APPDATA'] = $appData
    $start.Environment['LOCALAPPDATA'] = $localData
    $start.Environment['SATELITE_PREVIEW_DATA_DIR'] = $data
    $backend = [Diagnostics.Process]::Start($start)
    $report.backend_pid = $backend.Id
    $report.backend_started_at = $backend.StartTime.ToUniversalTime().ToString('o')
    $stderr = $backend.StandardError.ReadToEndAsync()

    $status = Invoke-MihomoPathRpc 'start'
    if (-not $status.running -or $status.core_type -cne 'mihomo' -or $status.runtime_source -cne 'generated' -or
        $status.outbound_mode -cne 'rule' -or $status.capture_mode -cne 'off' -or $status.system_proxy -or
        $status.tun_enabled -or $status.core_elevated -or $status.sidecar_running -or
        $status.mixed_port -ne $mixedPort -or $status.api_port -ne $apiPort -or
        $status.core_path -ine $coreExe -or $status.config_path -ine (Join-Path $data 'config/active.yaml') -or
        (Read-WindowsProxy) -cne $proxyBefore) {
        throw '预览没有以隔离的 Mihomo 规则模式启动，或 Windows 代理设置已变化。'
    }
    $report.started = $true
    $listener = Get-NetTCPConnection -State Listen -LocalAddress '127.0.0.1' -LocalPort $apiPort
    $coreProcess = Get-Process -Id $listener.OwningProcess
    if ($coreProcess.Path -ine $coreExe) { throw 'Clash API 监听进程不属于本次预览。' }
    $report.core_pid = $coreProcess.Id
    $report.core_started_at = $coreProcess.StartTime.ToUniversalTime().ToString('o')

    $request = @{ NoProxy = $true; TimeoutSec = 5; Headers = @{ Authorization = "Bearer $secret" } }
    $apiUrl = "http://127.0.0.1:$apiPort"
    $runningVersion = (Invoke-RestMethod @request -Uri "$apiUrl/version").version
    $report.running_version = $runningVersion
    if ($runningVersion -cne $version) { throw "运行中的 Mihomo 版本不是 $version。" }
    $config = Invoke-RestMethod @request -Uri "$apiUrl/configs"
    $rules = (Invoke-RestMethod @request -Uri "$apiUrl/rules").rules
    if ($config.'geodata-mode' -ne $false -or
        -not @($rules | Where-Object { $_.type -ceq 'GeoIP' -and $_.payload -ieq 'CN' }).Count) {
        throw '运行中的内核没有在 MMDB 模式下加载 GEOIP,CN。'
    }
    Assert-Sha256 (Join-Path $homeDir $geoAssets[0].name) $geoAssets[0].sha256
    $report.geoip_cn_loaded = $true

    $null = Invoke-MihomoPathRpc 'shutdown'
    $backend.StandardInput.Close()
    if (-not $backend.WaitForExit(10000) -or $backend.ExitCode -ne 0) { throw '预览后端未正常退出。' }
    $report.backend_exited = $true
    if (-not $coreProcess.WaitForExit(5000)) { throw 'Mihomo 未随预览关闭退出。' }
    $report.core_exited = $true
    $report.windows_proxy_unchanged = (Read-WindowsProxy) -ceq $proxyBefore
    if (-not $report.windows_proxy_unchanged) { throw '退出后 Windows 代理设置发生变化。' }
    $report.passed = $true
} catch {
    $report.failure = $_.Exception.Message.Replace($secret, '[已隐藏]')
    throw
} finally {
    try {
        if ($backend) {
            $backend.StandardInput.Close()
            if (-not $backend.WaitForExit(10000)) {
                $backend.Kill($true)
                if (-not $backend.WaitForExit(5000)) { throw '隔离预览后端未退出。' }
            }
            $report.backend_exit_code = $backend.ExitCode
        }
        # 清理时只终止可执行文件路径与本次唯一 runner 目录完全匹配的进程。
        foreach ($process in @(Get-Process -Name 'mihomo' -ErrorAction SilentlyContinue |
                Where-Object { $_.Path -ieq $coreExe })) {
            try {
                $process.Kill()
                if (-not $process.WaitForExit(5000)) { throw '隔离 Mihomo 未退出。' }
                if ($report.passed) { throw '退出检查后仍发现本次夹具的 Mihomo 进程。' }
            } finally { $process.Dispose() }
        }
        foreach ($temporary in @($archive, $coreExe, (Join-Path $homeDir 'Country.mmdb'), (Join-Path $homeDir 'GeoSite.dat'))) {
            if (Test-Path -LiteralPath $temporary -PathType Leaf) {
                Remove-Item -LiteralPath $temporary
                if (Test-Path -LiteralPath $temporary) { throw "未能清理夹具文件：$temporary" }
            }
        }
        if ($stderr) {
            $diagnostic = $stderr.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult().Trim().Replace($secret, '[已隐藏]')
            if ($diagnostic) { $report.backend_stderr = $diagnostic.Substring(0, [Math]::Min(4000, $diagnostic.Length)) }
        }
    } catch {
        $report.passed = $false
        $report.cleanup_failure = $_.Exception.Message.Replace($secret, '[已隐藏]')
        throw
    } finally {
        if ($coreProcess) { $coreProcess.Dispose() }
        if ($backend) { $backend.Dispose() }
        Write-JsonFile $reportPath $report
        Write-Host "Mihomo 路径验证报告 $reportPath，passed=$($report.passed.ToString().ToLowerInvariant())"
    }
}
