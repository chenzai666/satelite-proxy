[CmdletBinding()]
param([Parameter(Mandatory)][string]$WorkDir)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
$out = Join-Path $work 'measurements'
$package = Join-Path $work 'package'
$preview = Join-Path $package 'Satelite-Flutter-Preview'
$backendExe = Join-Path $preview 'satelite-proxy.exe'
$packagedCore = Join-Path $preview 'resources/bin/windows-amd64/sing-box.exe'
$scope = Join-Path $work "subscription-port-smoke-$([Guid]::NewGuid().ToString('N'))"
$data = Join-Path $scope 'preview-data'
$storePath = Join-Path $data 'data/store.json'
$coreExe = [IO.Path]::GetFullPath((Join-Path $data 'bin/sing-box.exe'))
$configPath = [IO.Path]::GetFullPath((Join-Path $data 'config/active.json'))
$reportPath = Join-Path $out 'subscription-port-smoke.json'

$mixedPort = 2080
$apiPort = 2090
$originalPort = 49152 + (($mixedPort * 31 + $apiPort) % 16384)
$loopback = [Net.IPAddress]::Loopback
$crlf = [string][char]13 + [char]10
$secret = [Guid]::NewGuid().ToString('N')
$report = [ordered]@{
    passed = $false
    mixed_port = $mixedPort
    api_port = $apiPort
    original_subscription_port = $originalPort
    chosen_subscription_port = $null
    backend_sha256 = $null
    core_sha256 = $null
    capture_mode = $null
    api_authenticated = $false
    subscription_rejects_unauthenticated = $false
    profiles_import_url = $false
    profiles_refresh = $false
    backend_exited = $false
    core_exited = $false
    original_port_received_traffic = $null
    direct_target_received_traffic = $null
    held_listener_untouched = $false
    windows_proxy_unchanged = $false
}
$backend = $null
$coreProcess = $null
$stderr = $null
$blocker = $null
$gate = $null
$directSentinel = $null
$scopeCreated = $false
$nextId = 0

function Read-WindowsProxy {
    [ordered]@{
        internet = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' |
            Select-Object ProxyEnable, ProxyServer, ProxyOverride, AutoConfigURL
        environment = Get-ItemProperty -LiteralPath 'HKCU:\Environment' |
            Select-Object HTTP_PROXY, HTTPS_PROXY, ALL_PROXY, NO_PROXY
    } | ConvertTo-Json -Compress
}

function Send-SubscriptionRpc([string]$Method, [hashtable]$Parameters = @{}) {
    $id = ++$script:nextId
    $backend.StandardInput.WriteLine((@{ id = $id; method = $Method; params = $Parameters } |
        ConvertTo-Json -Compress))
    $backend.StandardInput.Flush()
    return $id
}

function Receive-SubscriptionRpc([int]$Id, [string]$Method, [int]$TimeoutSeconds = 15) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    do {
        $remaining = $timeout - $timer.Elapsed
        if ($remaining -le [TimeSpan]::Zero) { throw "后端 IPC $Method 超时。" }
        $line = $backend.StandardOutput.ReadLineAsync().WaitAsync($remaining).GetAwaiter().GetResult()
        if (-not $line) { throw "后端 IPC $Method 未应答。" }
        $reply = ConvertFrom-Json -InputObject $line -AsHashtable
    } while ($reply.Contains('event') -and -not $reply.Contains('id'))
    if ($reply.id -ne $Id -or -not $reply.Contains('result')) {
        throw "后端 IPC $Method 失败。$($line.Replace($secret, '[已隐藏]'))"
    }
    return $reply.result
}

function Receive-LoopbackPeer([Net.Sockets.TcpListener]$Listener, [int]$TimeoutSeconds) {
    $timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    try { return $Listener.AcceptTcpClientAsync($timeout.Token).AsTask().GetAwaiter().GetResult() }
    finally { $timeout.Dispose() }
}

function Connect-LoopbackPeer([int]$Port) {
    $peer = [Net.Sockets.TcpClient]::new()
    try {
        $null = $peer.ConnectAsync($loopback, $Port).WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
        $peer.ReceiveTimeout = 5000
        $peer.SendTimeout = 5000
        return $peer
    } catch {
        $peer.Dispose()
        throw
    }
}

function Read-TcpBytes([Net.Sockets.NetworkStream]$Stream, [int]$Count) {
    $bytes = [byte[]]::new($Count)
    $Stream.ReadExactly($bytes, 0, $bytes.Length)
    return ,$bytes
}

function Complete-SubscriptionFetch([string]$Method, [hashtable]$Parameters, [int]$NodePort) {
    $id = Send-SubscriptionRpc $Method $Parameters
    try {
        $peer = Receive-LoopbackPeer $gate 12
    } catch {
        $report.original_port_received_traffic = $blocker.Pending()
        $report.direct_target_received_traffic = $directSentinel.Pending()
        if ($report.original_port_received_traffic) { throw "$Method 连接了被占用的原订阅端口 $originalPort。" }
        if ($report.direct_target_received_traffic) { throw "$Method 绕过了订阅代理并连接了目标端口。" }
        throw "$Method 未在时限内到达回环 SOCKS 夹具。$($_.Exception.Message)"
    }
    try {
        $stream = $peer.GetStream()
        $stream.ReadTimeout = 5000
        $stream.WriteTimeout = 5000
        $greeting = Read-TcpBytes $stream 2
        if ($greeting[0] -ne 5 -or $greeting[1] -eq 0 -or
            0 -notin (Read-TcpBytes $stream $greeting[1])) {
            throw "$Method 的出站未发起预期的 SOCKS5 协商。"
        }
        $stream.Write([byte[]]@(5, 0), 0, 2)
        $destination = [byte[]]@(5, 1, 0, 1, 127, 0, 0, 1, ($originPort -shr 8), ($originPort -band 255))
        if ([Convert]::ToHexString((Read-TcpBytes $stream $destination.Length)) -cne
            [Convert]::ToHexString($destination)) {
            throw "$Method 的 SOCKS5 CONNECT 目标与回环夹具不符。"
        }

        # 在回复 SOCKS CONNECT 前核实 Rust 后端和 sing-box 的实际 TCP 路径。
        $connections = @(Get-NetTCPConnection -State Established | Where-Object {
            $_.LocalAddress -eq '127.0.0.1' -and $_.RemoteAddress -eq '127.0.0.1'
        })
        $client = @($connections | Where-Object { $_.OwningProcess -eq $backend.Id -and
            $_.RemotePort -eq $report.chosen_subscription_port })
        $gateClientPort = ([Net.IPEndPoint]$peer.Client.RemoteEndPoint).Port
        $coreConnections = @($connections | Where-Object OwningProcess -EQ $coreProcess.Id)
        if ($client.Count -ne 1 -or
            -not @($coreConnections | Where-Object { $_.LocalPort -eq $report.chosen_subscription_port -and
                $_.RemotePort -eq $client[0].LocalPort }).Count -or
            -not @($coreConnections | Where-Object { $_.LocalPort -eq $gateClientPort -and
                $_.RemotePort -eq $gatePort }).Count) {
            throw "$Method 的 TCP 连接没有完整经过本次内核的替代订阅入站。"
        }

        # 固定目的地的 SOCKS 夹具在同一连接内模拟 HTTP 源站。
        $stream.Write([byte[]]@(5, 0, 0, 1, 127, 0, 0, 1, 0, 0), 0, 10)
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII, $false, 1024, $true)
        try {
            $expectedTarget = "(?:/subscription|$([regex]::Escape($subscriptionUrl)))"
            if ($reader.ReadLine() -cnotmatch "^GET $expectedTarget HTTP/1\.[01]$") {
                throw "$Method 未向 SOCKS 夹具发送预期的订阅请求。"
            }
            do { $header = $reader.ReadLine() } while ($header)
            if ($null -eq $header) { throw "$Method 的 HTTP 请求头不完整。" }
        } finally { $reader.Dispose() }
        $body = "socks5://127.0.0.1:$($NodePort)#CI-Subscription-$NodePort"
        $response = [Text.Encoding]::ASCII.GetBytes((@(
            'HTTP/1.1 200 OK', 'Content-Type: text/plain', "Content-Length: $($body.Length)",
            'Connection: close', '', $body
        ) -join $crlf))
        $stream.Write($response, 0, $response.Length)
    } finally { $peer.Dispose() }

    $reply = Receive-SubscriptionRpc $id $Method
    if (-not $reply.id -or $reply.node_count -ne 1 -or $reply.skipped_count -ne 0) {
        throw "$Method 未返回预期的导入结果。"
    }
    $saved = Get-Content -LiteralPath $storePath -Raw | ConvertFrom-Json -AsHashtable
    $profiles = @($saved.subscriptions | Where-Object id -CEQ $reply.id)
    $nodes = @($saved.nodes | Where-Object subscription_id -CEQ $reply.id)
    if ($profiles.Count -ne 1 -or $profiles[0].enabled -or -not $profiles[0].via_proxy -or
        $profiles[0].source.kind -cne 'url' -or $profiles[0].source.url -cne $subscriptionUrl -or
        $nodes.Count -ne 1 -or $nodes[0].server -cne '127.0.0.1' -or $nodes[0].port -ne $NodePort) {
        throw "$Method 未保存 SOCKS 夹具返回的合成节点。"
    }
    return $reply.id
}

function Remove-SubscriptionFixture {
    $root = Get-Item -LiteralPath $scope -Force
    if ($root.FullName -ine [IO.Path]::GetFullPath($scope) -or
        ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "隔离夹具清理目录发生重定向。$scope"
    }
    $prefix = $root.FullName + [IO.Path]::DirectorySeparatorChar
    $items = @(Get-ChildItem -LiteralPath $root.FullName -Recurse -Force)
    if (@($items | Where-Object { -not $_.FullName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
            ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }).Count) {
        throw "隔离夹具包含重定向，保留目录。$scope"
    }
    $files = @($items | Where-Object { -not $_.PSIsContainer } | ForEach-Object {
        @{ path = $_.FullName; bytes = $_.Length; sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash }
    })
    $report.fixture_bytes_removed = 0
    foreach ($file in $files) {
        $current = Get-Item -LiteralPath $file.path -Force
        if ($current.Length -ne $file.bytes -or ($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $file.path).Hash -cne $file.sha256) {
            throw "隔离夹具文件在清理前发生变化。$($file.path)"
        }
        Remove-Item -LiteralPath $file.path
        if (Test-Path -LiteralPath $file.path) { throw "隔离夹具文件未删除。$($file.path)" }
        $report.fixture_bytes_removed += $file.bytes
    }
    if (@(Get-ChildItem -LiteralPath $scope -Recurse -Force -File).Count) { throw '隔离夹具目录仍有文件。' }
    foreach ($directory in ($items | Where-Object PSIsContainer | Sort-Object { $_.FullName.Length } -Descending)) {
        [IO.Directory]::Delete($directory.FullName, $false)
    }
    [IO.Directory]::Delete($scope, $false)
}

try {
    $null = New-Item -ItemType Directory -Path $out -Force
    $build = Get-Content -LiteralPath (Join-Path $package 'build.json') -Raw | ConvertFrom-Json
    Assert-Sha256 $backendExe $build.backend_exe_sha256
    $report.backend_sha256 = $build.backend_exe_sha256
    Assert-Sha256 $packagedCore $build.baseline.core_sha256
    $report.core_sha256 = $build.baseline.core_sha256
    if ($originalPort -ne 50186) { throw '订阅端口冲突测试的固定端口计算错误。' }
    if (@(Get-NetTCPConnection -State Listen | Where-Object { $_.LocalPort -in @($mixedPort, $apiPort) }).Count) {
        throw "runner 已有监听占用设置端口 $mixedPort 或 $apiPort。"
    }

    $blocker = [Net.Sockets.TcpListener]::new($loopback, $originalPort)
    $gate = [Net.Sockets.TcpListener]::new($loopback, 0)
    $directSentinel = [Net.Sockets.TcpListener]::new($loopback, 0)
    foreach ($listener in $blocker, $gate, $directSentinel) {
        $listener.ExclusiveAddressUse = $true
        $listener.Start()
    }
    $heldSocket = $blocker.Server
    $gatePort = $gate.LocalEndpoint.Port
    $originPort = $directSentinel.LocalEndpoint.Port
    $subscriptionUrl = "http://127.0.0.1:$originPort/subscription"

    $null = New-Item -ItemType Directory -Path $scope
    $scopeCreated = $true
    $roaming = Join-Path $scope 'roaming'
    $local = Join-Path $scope 'local'
    $null = New-Item -ItemType Directory -Path "$data/data", "$data/bin", $roaming, $local
    Copy-Item -LiteralPath $packagedCore -Destination $coreExe
    Assert-Sha256 $coreExe $report.core_sha256
    $nodeId = 'b65ffda0b8d2e5162b1a5cbf6285e005'
    Write-JsonFile $storePath @{
        schema_version = 10
        subscriptions = @(@{
            id = 'ci-socks-gate'; name = 'CI SOCKS Gate'; enabled = $true
            auto_update = $false; node_count = 1; last_update = 1700000000
            source = @{ kind = 'file'; path = 'satelite:text'; profile = 'text'
                content = "socks5://127.0.0.1:$($gatePort)#CI-SOCKS-Gate" }
        })
        nodes = @(@{
            subscription_id = 'ci-socks-gate'; id = $nodeId; name = 'CI-SOCKS-Gate'
            protocol = 'socks5'; server = '127.0.0.1'; port = $gatePort; config = @{ protocol = 'socks5' }
        })
        node_order = @($nodeId)
        settings = @{
            mixed_port = $mixedPort; api_port = $apiPort; extra_inbounds = @()
            core_type = 'singbox'; runtime_source = 'generated'; multi_core_enabled = $false
            clash_api_secret = $secret; current_node_id = $nodeId
            capture_mode = 'off'; tun_enabled = $false; allow_lan = $false
            outbound_mode = 'direct'; bypass_lan = $false; auto_select = 'off'; mix_mode = $false
            auto_start_proxy = $false; launch_at_login = $false; probe_url = 'http://127.0.0.1:9/'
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
    $start.Environment['APPDATA'] = $roaming
    $start.Environment['LOCALAPPDATA'] = $local
    $start.Environment['SATELITE_PREVIEW_DATA_DIR'] = $data
    $backend = [Diagnostics.Process]::Start($start)
    $stderr = $backend.StandardError.ReadToEndAsync()
    $report.backend_pid = $backend.Id
    $report.backend_started_at = $backend.StartTime.ToUniversalTime().ToString('o')

    $status = Receive-SubscriptionRpc (Send-SubscriptionRpc 'start') 'start' 45
    $report.capture_mode = $status.capture_mode
    if (-not $status.running -or $status.core_type -cne 'singbox' -or $status.runtime_source -cne 'generated' -or
        $status.outbound_mode -cne 'direct' -or $status.capture_mode -cne 'off' -or $status.system_proxy -or
        $status.tun_enabled -or $status.core_elevated -or $status.sidecar_running -or
        $status.mixed_port -ne $mixedPort -or $status.api_port -ne $apiPort -or
        $status.core_path -ine $coreExe -or $status.config_path -ine $configPath -or
        (Read-WindowsProxy) -cne $proxyBefore) {
        throw '预览未在固定端口以隔离的 sing-box 生成配置启动。'
    }

    $active = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json -AsHashtable
    $subscription = @($active.inbounds | Where-Object tag -CEQ 'subscription-in')
    $mixed = @($active.inbounds | Where-Object tag -CEQ 'mixed-in')
    if ($subscription.Count -ne 1 -or $mixed.Count -ne 1) { throw '活动配置缺少唯一的订阅或混合入站。' }
    $chosenPort = [int]$subscription[0].listen_port
    $report.chosen_subscription_port = $chosenPort
    if ($chosenPort -le 0 -or $chosenPort -gt 65535 -or
        $chosenPort -in @($originalPort, $mixedPort, $apiPort, $gatePort, $originPort) -or
        $subscription[0].type -cne 'mixed' -or $subscription[0].listen -cne '127.0.0.1' -or
        @($subscription[0].users).Count -ne 1 -or
        $subscription[0].users[0].username -cne 'satelite-subscription' -or
        $mixed[0].listen_port -ne $mixedPort -or $mixed[0].listen -cne '127.0.0.1' -or
        $active.experimental.clash_api.external_controller -cne "127.0.0.1:$apiPort" -or
        @($active.inbounds | Where-Object { $_.type -eq 'tun' -or $_.listen -cne '127.0.0.1' }).Count -or
        $active.route.final -cne 'direct' -or
        -not @($active.route.rules | Where-Object { $_['action'] -ceq 'route' -and
            $_['outbound'] -ceq 'proxy' -and 'subscription-in' -cin $_['inbound'] }).Count) {
        throw '活动配置未保留预期的回环监听、认证和订阅路由。'
    }

    $listeners = @(Get-NetTCPConnection -State Listen)
    $api = @($listeners | Where-Object { $_.LocalPort -eq $apiPort -and $_.LocalAddress -eq '127.0.0.1' })
    if ($api.Count -ne 1) { throw '没有找到唯一的 Clash API 监听。' }
    $coreProcess = Get-Process -Id $api[0].OwningProcess
    $coreIdentity = Get-CimInstance Win32_Process -Filter "ProcessId = $($coreProcess.Id)" -OperationTimeoutSec 5
    if ($coreProcess.Path -ine $coreExe -or $coreIdentity.ParentProcessId -ne $backend.Id) {
        throw '监听进程不属于本次预览后端。'
    }
    $report.core_pid = $coreProcess.Id
    $report.core_started_at = $coreProcess.StartTime.ToUniversalTime().ToString('o')
    foreach ($port in $mixedPort, $apiPort, $chosenPort) {
        $owned = @($listeners | Where-Object { $_.LocalPort -eq $port -and $_.LocalAddress -eq '127.0.0.1' -and
            $_.OwningProcess -eq $coreProcess.Id })
        if ($owned.Count -ne 1) { throw "本次 sing-box 未监听回环端口 $port。" }
    }
    $apiRequest = @{ NoProxy = $true; TimeoutSec = 5; MaximumRedirection = 0; Headers = @{ Authorization = "Bearer $secret" } }
    $version = Invoke-RestMethod @apiRequest -Uri "http://127.0.0.1:$apiPort/version"
    if (-not $version.version) { throw 'Clash API 未返回内核版本。' }
    $report.api_authenticated = $true
    $report.running_version = $version.version

    $mixedClient = Connect-LoopbackPeer $mixedPort
    try {
        $stream = $mixedClient.GetStream()
        $stream.Write([byte[]]@(5, 1, 0), 0, 3)
        if ([Convert]::ToHexString((Read-TcpBytes $stream 2)) -cne '0500') {
            throw '混合端口未完成 SOCKS5 协商。'
        }
    } finally { $mixedClient.Dispose() }
    $report.mixed_socks_usable = $true

    $unauthenticated = Connect-LoopbackPeer $chosenPort
    try {
        $stream = $unauthenticated.GetStream()
        $request = [Text.Encoding]::ASCII.GetBytes((@(
            "GET $subscriptionUrl HTTP/1.1", "Host: 127.0.0.1:$originPort", 'Connection: close', '', ''
        ) -join $crlf))
        $stream.Write($request, 0, $request.Length)
        $reader = [IO.StreamReader]::new($stream)
        try {
            $responseLine = $null
            try {
                $responseLine = $reader.ReadLine()
            } catch {
                # sing-box can close an unauthenticated mixed connection without a 407.
                $cause = $_.Exception.GetBaseException()
                if ($cause -isnot [Net.Sockets.SocketException] -or
                    $cause.SocketErrorCode -ne [Net.Sockets.SocketError]::ConnectionReset) { throw }
            }
            if ($null -ne $responseLine -and $responseLine -cnotmatch '^HTTP/1\.[01] 407(?: |$)') {
                throw '订阅端口未拒绝匿名 HTTP 请求。'
            }
        } finally { $reader.Dispose() }
    } finally { $unauthenticated.Dispose() }
    $report.subscription_rejects_unauthenticated = $true

    $id = Complete-SubscriptionFetch 'profiles_import_url' @{
        url = $subscriptionUrl; name = 'CI Subscription Port'; via_proxy = $true; auto_update = $false
    } 43101
    $report.profiles_import_url = $true
    $refreshedId = Complete-SubscriptionFetch 'profiles_refresh' @{ id = $id; via_proxy = $true } 43102
    if ($refreshedId -cne $id) { throw '刷新返回了不同的配置 ID。' }
    $report.profiles_refresh = $true

    $null = Receive-SubscriptionRpc (Send-SubscriptionRpc 'shutdown') 'shutdown'
    $backend.StandardInput.Close()
    if (-not $backend.WaitForExit(10000) -or $backend.ExitCode -ne 0) { throw '预览后端未正常退出。' }
    $report.backend_exited = $true
    if (-not $coreProcess.WaitForExit(5000)) { throw 'sing-box 未随预览退出。' }
    $report.core_exited = $true
    $listeners = @(Get-NetTCPConnection -State Listen)
    if (@($listeners | Where-Object { $_.LocalPort -in @($mixedPort, $apiPort, $chosenPort) -and
            $_.LocalAddress -eq '127.0.0.1' }).Count -or
        @($listeners | Where-Object { $_.LocalPort -eq $originalPort -and $_.LocalAddress -eq '127.0.0.1' -and
            $_.OwningProcess -eq $PID }).Count -ne 1 -or
        -not [object]::ReferenceEquals($heldSocket, $blocker.Server)) {
        throw '业务端口未释放，或测试持有的原订阅监听发生变化。'
    }
    $report.original_port_received_traffic = $blocker.Pending()
    $report.direct_target_received_traffic = $directSentinel.Pending()
    if ($report.original_port_received_traffic -or $report.direct_target_received_traffic) {
        throw '订阅请求到达了原端口或直连目标。'
    }
    $probe = Connect-LoopbackPeer $originalPort
    try {
        $peer = Receive-LoopbackPeer $blocker 5
        try {
            $acceptedEndpoint = [Net.IPEndPoint]$peer.Client.RemoteEndPoint
            $clientEndpoint = [Net.IPEndPoint]$probe.Client.LocalEndPoint
            if ($acceptedEndpoint.Port -ne $clientEndpoint.Port -or
                -not $acceptedEndpoint.Address.MapToIPv4().Equals($clientEndpoint.Address.MapToIPv4())) {
                throw '测试持有的监听未接受预期的回环探测。'
            }
        } finally { $peer.Dispose() }
    } finally { $probe.Dispose() }
    $report.held_listener_untouched = $true
    $report.windows_proxy_unchanged = (Read-WindowsProxy) -ceq $proxyBefore
    if (-not $report.windows_proxy_unchanged) { throw '退出后 Windows 代理设置发生变化。' }
    Write-Host "原订阅端口 $originalPort 保持监听，导入和刷新均经替代端口 $chosenPort。Mixed=$mixedPort，Clash API=$apiPort。"
    $report.passed = $true
} catch {
    $report.failure = $_.Exception.Message.Replace($secret, '[已隐藏]')
    throw
} finally {
    try {
        foreach ($listener in $blocker, $gate, $directSentinel) {
            if ($listener) { $listener.Stop() }
        }
        if ($backend) {
            $backend.StandardInput.Close()
            if (-not $backend.WaitForExit(10000)) {
                $backend.Kill($true)
                if (-not $backend.WaitForExit(5000)) { throw '隔离后端未退出。' }
            }
            $report.backend_exit_code = $backend.ExitCode
        }
    } catch {
        $report.passed = $false
        $report.process_cleanup_failure = $_.Exception.Message.Replace($secret, '[已隐藏]')
        throw
    } finally {
        try {
            # 回退只处理本次唯一数据目录内的内核副本。
            foreach ($process in @(Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
                    Where-Object Path -IEQ $coreExe)) {
                try {
                    $process.Kill()
                    if (-not $process.WaitForExit(5000)) { throw '隔离 sing-box 未退出。' }
                    if ($report.passed) { throw '退出检查后仍发现本次夹具的内核。' }
                } finally { $process.Dispose() }
            }
            if ($backend -and -not $backend.HasExited) { throw "后端仍在运行，保留隔离夹具。$scope" }
            if ($scopeCreated) { Remove-SubscriptionFixture }
            if ($stderr) {
                $diagnostic = $stderr.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult().Trim()
                if ($diagnostic) {
                    $safeDiagnostic = $diagnostic.Replace($secret, '[已隐藏]')
                    $report.backend_stderr = $safeDiagnostic.Substring(0, [Math]::Min(4000, $safeDiagnostic.Length))
                }
            }
        } catch {
            $report.passed = $false
            $report.cleanup_failure = $_.Exception.Message.Replace($secret, '[已隐藏]')
            throw
        } finally {
            if ($coreProcess) { $coreProcess.Dispose() }
            if ($backend) { $backend.Dispose() }
            Write-JsonFile $reportPath $report
            Write-Host "订阅端口回归报告 $reportPath，passed=$($report.passed.ToString().ToLowerInvariant())"
        }
    }
}
