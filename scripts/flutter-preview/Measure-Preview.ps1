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

function Start-Captured([string]$Exe, [string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($Exe)
    $start.WorkingDirectory = Split-Path $Exe -Parent
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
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

function Install-Fixture([string]$Root) {
    $null = New-Item -ItemType Directory -Path "$Root/data"
    Copy-Item -LiteralPath "$out/fixture.json" -Destination "$Root/data/store.json"
    Assert-Sha256 "$Root/data/store.json" $fixtureHash
}

function Invoke-BackendRpc($Process, [int]$Id, [string]$Method, $Params = $null) {
    $request = @{ id = $Id; method = $Method; params = $Params } | ConvertTo-Json -Compress
    $Process.StandardInput.WriteLine($request)
    $Process.StandardInput.Flush()
    $line = $Process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(15)).GetAwaiter().GetResult()
    if (-not $line) { throw "后端 IPC $Method 未应答。" }
    $reply = $line | ConvertFrom-Json -AsHashtable
    if ($reply.id -ne $Id -or -not $reply.Contains('result')) { throw "后端 IPC $Method 失败：$line" }
    return ,$reply.result
}

function Test-Backend {
    $env:SATELITE_PREVIEW_DATA_DIR = "$work/ipc-smoke"
    Install-Fixture $env:SATELITE_PREVIEW_DATA_DIR
    $process = Start-Captured $backend @('--flutter-backend')
    try {
        $stderr = $process.StandardError.ReadToEndAsync()
        $status = Invoke-BackendRpc $process 1 'status'
        $rows = Invoke-BackendRpc $process 2 'nodes'
        if ($status.running -ne $false -or $status.capture_mode -ne 'off' -or
            $status.mixed_port -ne 42080 -or $rows.Count -ne $nodes.Count -or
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
        $children = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($process.Id)" -OperationTimeoutSec 5)
        if ([PreviewWindow]::Find($process.Id) -ne [IntPtr]::Zero -or $children.Count -ne 0) {
            throw 'Rust IPC 后端出现了可见窗口或子进程。'
        }
        $null = Invoke-BackendRpc $process 6 'shutdown'
        $process.StandardInput.Close()
        if (-not $process.WaitForExit(5000) -or $process.ExitCode -ne 0) { throw 'Rust 后端未正常退出。' }
        Write-JsonFile "$out/backend-smoke.json" @{
            pid = $process.Id; startup_utc = $process.StartTime.ToUniversalTime().ToString('o')
            status = $status; fixture_node_count = $rows.Count; imported = $import
            selected_node_id = $selected.current_node_id; visible_hwnd = $false; child_processes = 0
            exit_code = $process.ExitCode
            stderr = $stderr.WaitAsync([TimeSpan]::FromSeconds(3)).GetAwaiter().GetResult()
        }
    } finally { Close-Captured $process }
}

function Get-Snapshot([PreviewJob]$Job, [string]$App) {
    $ids = @($Job.ProcessIds())
    if ($Job.RootId -notin $ids) { throw "$App 主进程提前退出，PID $($Job.RootId)。" }
    $filter = ($ids | ForEach-Object { "ProcessId = $_" }) -join ' OR '
    $processes = @(Get-CimInstance Win32_Process -Filter $filter -OperationTimeoutSec 5)
    if ($processes.Count -ne $ids.Count) { return }
    if (@($processes | Where-Object { $_.Name -in @('sing-box.exe','mihomo.exe','xray.exe') }).Count) {
        throw "$App 在待机时启动了代理内核。"
    }
    $webview = @($processes | Where-Object Name -EQ 'msedgewebview2.exe')
    $backendChild = @($processes | Where-Object {
        $_.ParentProcessId -eq $Job.RootId -and $_.ExecutablePath -eq $backendExe -and
        $_.CommandLine -match '(?:^|\s)"?--flutter-backend"?(?:\s|$)'
    })
    if ($App -eq 'legacy') {
        if (@($webview | Where-Object CommandLine -Match '--type=renderer').Count -eq 0) { return }
        if (@($webview | Where-Object ExecutablePath -NE $webviewExe).Count) { throw 'WebView2 路径与防火墙规则不符。' }
    } else {
        if ($webview.Count) { throw 'Flutter 预览启动了 WebView2。' }
        if ($backendChild.Count -ne 1) { return }
    }
    $byId = @{}
    foreach ($p in $processes) { $byId[[int]$p.ProcessId] = $p }
    $rows = foreach ($p in $processes) {
        $id = [int]$p.ProcessId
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
                if ($App -eq 'flutter') { return }
                break
            }
            $ancestor = $parent
        }
        try {
            $live = [Diagnostics.Process]::GetProcessById($id)
            try {
                if ([math]::Abs(($live.StartTime - $p.CreationDate).TotalMilliseconds) -gt 5) { return }
                $private = $live.PrivateMemorySize64
                $working = $live.WorkingSet64
            } finally { $live.Dispose() }
        } catch [ArgumentException], [InvalidOperationException] { return }
        [pscustomobject]@{
            pid = $id; parent_pid = [int]$p.ParentProcessId; name = $p.Name; branch = $branch
            started_utc = $p.CreationDate.ToUniversalTime().ToString('o')
            private_bytes = $private; working_set_bytes = $working
        }
    }
    if (@(Compare-Object $ids @($Job.ProcessIds())).Count -eq 0) { $rows }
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
        throw 'Flutter 窗口未处于前台，无法发送节点页快捷键。'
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

function Measure-App([string]$App, [int]$Round, [string]$Exe) {
    $root = Split-Path $Exe -Parent
    if ($App -eq 'flutter') {
        $env:SATELITE_PREVIEW_DATA_DIR = "$work/fixture-flutter-$Round"
        $env:SATELITE_PREVIEW_BACKEND = $backendExe
        Install-Fixture $env:SATELITE_PREVIEW_DATA_DIR
    } else {
        Remove-Item Env:SATELITE_PREVIEW_DATA_DIR, Env:SATELITE_PREVIEW_BACKEND -ErrorAction SilentlyContinue
        Install-Fixture $root
    }
    $job = [PreviewJob]::new($Exe, $root)
    $window = [IntPtr]::Zero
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
            Start-Sleep -Seconds 15
            foreach ($index in 1..5) {
                $rows = @()
                for ($attempt = 0; $attempt -lt 5; $attempt++) {
                    $rows = @(Get-Snapshot $job $App)
                    if ($rows.Count -gt 0) { break }
                    Start-Sleep -Milliseconds 350
                }
                if ($rows.Count -eq 0 -or [PreviewWindow]::Find($job.RootId) -ne $window -or
                    [PreviewWindow]::GetForegroundWindow() -ne $window) {
                    throw "$App 采样时窗口或进程树不稳定。"
                }
                $area = [PreviewWindow]::ClientBounds($window)
                if ($area.Width -ne $targetWidth -or $area.Height -ne $targetHeight) {
                    throw "$App 客户区为 $($area.Width)×$($area.Height)，期望 ${targetWidth}×${targetHeight}。"
                }
                $samples.Add([ordered]@{
                    app = $App; scenario = $scenario; round = $Round; index = $index
                    sampled_utc = [DateTime]::UtcNow.ToString('o'); hwnd = ('0x{0:X}' -f $window.ToInt64())
                    client_width = $area.Width; client_height = $area.Height; dpi = $dpi; processes = $rows
                })
                if ($index -lt 5) { Start-Sleep -Seconds 2 }
            }
            $check.screenshot = Save-Client $window "$out/$App-$Round-$scenario.png"
        }
    } finally {
        try {
            if ($window -ne [IntPtr]::Zero -and [PreviewWindow]::Find($job.RootId) -eq $window) {
                $null = [PreviewWindow]::PostMessage($window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
            }
            for ($i = 0; $i -lt 12 -and $job.ProcessIds().Count; $i++) { Start-Sleep -Milliseconds 250 }
            if ($job.ProcessIds().Count) {
                $job.Terminate()
                for ($i = 0; $i -lt 20 -and $job.ProcessIds().Count; $i++) { Start-Sleep -Milliseconds 250 }
            }
            if ($job.ProcessIds().Count) { throw "$App 作业内仍有进程。" }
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
    $port = 43000 + $_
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
        mixed_port = 42080; api_port = 42090; allow_lan = $false; capture_mode = 'off'; tun_enabled = $false
        auto_start_proxy = $false; silent_start = $false; launch_at_login = $false; close_to_tray = $false
        auto_select = 'off'; mix_mode = $true; locale = 'en'; current_node_id = $nodes[0].id
        probe_url = 'http://127.0.0.1:9/'
    }
}
$fixtureHash = (Get-FileHash -LiteralPath "$out/fixture.json").Hash.ToLowerInvariant()
$legacyRuns = @(1..2 | ForEach-Object {
    $target = "$work/legacy-$_"
    Copy-Item -LiteralPath $legacy -Destination $target -Recurse
    (Resolve-Path -LiteralPath "$target/satelite-proxy.exe").Path
})
$backendExe = (Resolve-Path -LiteralPath $backend).Path
$frontendExe = (Resolve-Path -LiteralPath $frontend).Path
$samples = [Collections.Generic.List[object]]::new()
$checks = [Collections.Generic.List[object]]::new()
$rules = [Collections.Generic.List[string]]::new()
$failure = $null
try {
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore)
    if ($profiles.Count -ne 3 -or @($profiles | Where-Object Enabled -NE True).Count) {
        throw 'Windows Defender 防火墙配置未启用，跳过应用执行。'
    }
    $internet = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $proxyFields = @('ProxyEnable','ProxyServer','AutoConfigURL')
    $proxyBefore = Get-ItemProperty -LiteralPath $internet | Select-Object -Property $proxyFields
    if ($proxyBefore.ProxyEnable) { throw 'runner 已启用系统代理。' }
    $programs = @($frontendExe, $backendExe, $webviewExe, "$preview/$core") + $legacyRuns +
        @($legacyRuns | ForEach-Object { Join-Path (Split-Path $_ -Parent) $core })
    foreach ($program in $programs) {
        $rule = "SatelitePreview-$([guid]::NewGuid().ToString('N'))"
        $rules.Add($rule)
        $argsForRule = @{
            Name = $rule; DisplayName = $rule; Direction = 'Outbound'; Action = 'Block'
            Enabled = 'True'; Profile = 'Any'; Program = (Resolve-Path -LiteralPath $program).Path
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
    $proxyAfter = Get-ItemProperty -LiteralPath $internet | Select-Object -Property $proxyFields
    if (($proxyBefore | ConvertTo-Json -Compress) -cne ($proxyAfter | ConvertTo-Json -Compress)) {
        throw '测量期间 Windows 代理配置发生变化。'
    }
} catch {
    $failure = $_
} finally {
    try {
        foreach ($rule in $rules) {
            Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        }
    } finally {
        Write-JsonFile "$out/samples.json" $samples.ToArray()
        Write-JsonFile "$out/window-checks.json" $checks.ToArray()
        Write-JsonFile "$out/environment.json" @{
            os = [Environment]::OSVersion.VersionString; logical_processors = [Environment]::ProcessorCount
            runner_image = $env:ImageOS; runner_image_version = $env:ImageVersion
            webview2_version = $runtime.Name; fixture_sha256 = $fixtureHash
            rounds = 2; warmup_seconds = 15; interval_seconds = 2; sample_count_per_trial = 5
            capture_mode = 'off'; core_running = $false; test_traffic = $false; cdp = $false
            mixed_port = 42080; api_port = 42090
            failure = if ($failure) { $failure.Exception.Message } else { $null }
        }
    }
}
if ($failure) { throw $failure }
& "$PSScriptRoot/Write-Comparison.ps1" -Directory $out
