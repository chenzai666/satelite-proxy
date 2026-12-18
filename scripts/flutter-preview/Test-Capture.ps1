[CmdletBinding()]
param([Parameter(Mandatory)][string]$WorkDir)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
$out = "$work/measurements"
$preview = "$work/package/Satelite-Flutter-Preview"
$data = "$work/capture-smoke"
$null = New-Item -ItemType Directory -Path "$data/data"
$build = Get-Content -LiteralPath "$out/build.json" -Raw | ConvertFrom-Json
Assert-Sha256 "$preview/satelite-proxy.exe" $build.backend_exe_sha256

function Get-CapturePorts {
    for ($offset = 0; $offset -lt 32; $offset++) {
        $mixed = 42180 + $offset
        $api = 42220 + $offset
        # 与 subscription_proxy_port 使用同一公式，连派生端口一起探测。
        $subscription = 49152 + (($mixed * 31 + $api) % 16384)
        $listeners = [System.Collections.Generic.List[Net.Sockets.TcpListener]]::new()
        try {
            foreach ($port in $mixed, $api, $subscription) {
                $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port)
                $listeners.Add($listener)
                $listener.ExclusiveAddressUse = $true
                $listener.Start()
            }
            return $mixed, $api
        } catch [Net.Sockets.SocketException] {
            continue
        } finally {
            foreach ($listener in $listeners) { $listener.Stop() }
        }
    }
    throw '接管测试没有找到可用的混合、API 和订阅监听端口。'
}

$state = Get-Content -LiteralPath "$out/fixture.json" -Raw | ConvertFrom-Json -AsHashtable
$mixedPort, $apiPort = Get-CapturePorts
$state.settings.mixed_port = $mixedPort
$state.settings.api_port = $apiPort
$state.settings.outbound_mode = 'direct'
$state.settings.capture_mode = 'off'
$state.settings.tun_enabled = $false
Write-JsonFile "$data/data/store.json" $state

$internet = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
$userEnv = 'HKCU:\Environment'
$proxyFields = @('ProxyEnable','ProxyServer','ProxyOverride','AutoConfigURL')
$envFields = @('HTTP_PROXY','HTTPS_PROXY','ALL_PROXY','NO_PROXY')
$tunAddress = '172.19.0.1'

function Read-ProxySettings {
    [ordered]@{
        proxy = (Get-ItemProperty -LiteralPath $internet | Select-Object -Property $proxyFields)
        env = (Get-ItemProperty -LiteralPath $userEnv | Select-Object -Property $envFields)
    } | ConvertTo-Json -Compress
}

function Get-TunIndices {
    @(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $tunAddress -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixLength -eq 30 } | Select-Object -ExpandProperty InterfaceIndex)
}

$before = Read-ProxySettings
if ((ConvertFrom-Json $before).proxy.ProxyEnable -or @(Get-TunIndices).Count) {
    throw '隔离 runner 已存在系统代理或测试 TUN 地址，取消接管测试。'
}

$start = [Diagnostics.ProcessStartInfo]::new("$preview/satelite-proxy.exe")
$start.ArgumentList.Add('--flutter-backend')
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
$start.StandardOutputEncoding = [Text.Encoding]::UTF8
$start.Environment['SATELITE_PREVIEW_DATA_DIR'] = $data
$backend = [Diagnostics.Process]::Start($start)
$stderr = $backend.StandardError.ReadToEndAsync()
$nextId = 0
$results = [ordered]@{
    system_proxy_applied = $false
    system_proxy_restored = $false
    tun_started = $false
    tun_stopped = $false
    exit_restored = $false
}

function Invoke-CaptureRpc([string]$Method, [hashtable]$Parameters = @{}, [int]$Timeout = 25) {
    $script:nextId++
    $id = $script:nextId
    $message = @{ id = $id; method = $Method; params = $Parameters } | ConvertTo-Json -Compress
    $backend.StandardInput.WriteLine($message)
    $backend.StandardInput.Flush()
    $line = $backend.StandardOutput.ReadLineAsync().
        WaitAsync([TimeSpan]::FromSeconds($Timeout)).GetAwaiter().GetResult()
    if (-not $line) { throw "接管验证 $Method 未收到响应。" }
    $reply = $line | ConvertFrom-Json -AsHashtable
    if ($reply.id -ne $id -or -not $reply.Contains('result')) {
        throw "接管验证 $Method 失败：$line"
    }
    $reply.result
}

try {
    $armed = Invoke-CaptureRpc 'set_capture_mode' @{mode = 'system'}
    if ($armed.running -or $armed.system_proxy -or $armed.capture_mode -cne 'system' -or
        (Read-ProxySettings) -cne $before) { throw '停核时选系统代理修改了系统设置。' }
    $status = Invoke-CaptureRpc 'start'
    $osProxy = Get-ItemProperty -LiteralPath $internet
    if (-not $status.running -or -not $status.system_proxy -or
        $osProxy.ProxyEnable -ne 1 -or $osProxy.ProxyServer -cne "127.0.0.1:$mixedPort") {
        throw '系统代理未指向预览混合端口。'
    }
    $results.system_proxy_applied = $true
    $status = Invoke-CaptureRpc 'set_capture_mode' @{mode = 'off'}
    if (-not $status.running -or $status.system_proxy -or (Read-ProxySettings) -cne $before) {
        throw '关闭系统代理后未完整恢复 Windows 代理设置。'
    }
    $results.system_proxy_restored = $true
    Write-Host '系统代理写入与恢复通过。'

    $status = Invoke-CaptureRpc 'set_capture_mode' @{mode = 'tun'} 50
    if (-not $status.running -or -not $status.tun_enabled -or
        $status.capture_mode -cne 'tun' -or -not $status.core_elevated -or
        $status.system_proxy -or (Read-ProxySettings) -cne $before) {
        throw 'TUN 状态、提权或系统代理互斥验证失败。'
    }
    $indices = @(Get-TunIndices)
    if ($indices.Count -ne 1) { throw '没有找到唯一的预览 TUN 网卡地址。' }
    $routes = @(Get-NetRoute -InterfaceIndex $indices[0] -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    if (-not @($routes | Where-Object { $_.DestinationPrefix -in @('0.0.0.0/0','0.0.0.0/1','128.0.0.0/1') }).Count) {
        throw '预览 TUN 网卡没有接管路由。'
    }
    $results.tun_started = $true
    $results.tun_route_count = $routes.Count
    Write-Host 'TUN 网卡与接管路由通过。'

    $status = Invoke-CaptureRpc 'set_capture_mode' @{mode = 'system'} 40
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while (@(Get-TunIndices).Count -and $deadline.Elapsed.TotalSeconds -lt 8) {
        Start-Sleep -Milliseconds 250
    }
    if (-not $status.running -or -not $status.system_proxy -or $status.tun_enabled -or
        $status.capture_mode -cne 'system' -or @(Get-TunIndices).Count) {
        throw '从 TUN 切回系统代理后旧网卡或模式未恢复。'
    }
    $results.tun_stopped = $true
    $null = Invoke-CaptureRpc 'shutdown'
    if (-not $backend.WaitForExit(8000) -or $backend.ExitCode -ne 0 -or
        (Read-ProxySettings) -cne $before -or @(Get-TunIndices).Count) {
        throw '退出未恢复系统代理或 TUN 网络状态。'
    }
    $results.exit_restored = $true
    Write-Host '退出恢复通过。'
} catch {
    $results.failure = $_.Exception.Message
    throw
} finally {
    try {
        $backend.StandardInput.Close()
        if (-not $backend.WaitForExit(15000)) {
            # Owned exact process. The elevated helper watches backend lifetime.
            $backend.Kill($true)
            $null = $backend.WaitForExit(5000)
        }
        $results.backend_exit_code = if ($backend.HasExited) { $backend.ExitCode } else { $null }
        $results.stderr = $stderr.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult()
    } finally {
        $backend.Dispose()
        Write-JsonFile "$out/capture-smoke.json" $results
    }
}
