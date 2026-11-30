param([Parameter(Mandatory)][string]$Directory)

. "$PSScriptRoot/Common.ps1"
$null = Get-PreviewWorkDir $Directory
$samples = @(Get-Content -LiteralPath "$Directory/samples.json" -Raw | ConvertFrom-Json)
$checks = @(Get-Content -LiteralPath "$Directory/window-checks.json" -Raw | ConvertFrom-Json)
$trials = @(Get-Content -LiteralPath "$Directory/traffic.json" -Raw | ConvertFrom-Json)
$environment = Get-Content -LiteralPath "$Directory/environment.json" -Raw | ConvertFrom-Json
$build = Get-Content -LiteralPath "$Directory/build.json" -Raw | ConvertFrom-Json

$workload = $environment.traffic
if ($environment.rounds -ne 2 -or $environment.sample_count_per_trial -ne 5 -or
    -not $environment.core_running -or -not $environment.test_traffic -or
    -not $environment.tray_hide_verified -or -not $environment.windows_proxy_unchanged -or
    $environment.capture_mode -ne 'off' -or $workload.scheme -ne 'socks5' -or
    $workload.bind_address -ne '127.0.0.1' -or $workload.concurrency -ne 2 -or
    $workload.requests_per_page -ne 8 -or $workload.payload_bytes_per_page -ne 8MB -or
    $trials.Count -ne 8 -or $samples.Count -ne 40 -or $checks.Count -ne 8) {
    throw '带流量对比未满足测试条件。'
}

function Measure-Bytes([long[]]$Values) {
    $ordered = @($Values | Sort-Object)
    $mid = [int][math]::Floor($ordered.Count / 2)
    $median = if ($ordered.Count % 2 -eq 1) { $ordered[$mid] } else {
        ($ordered[$mid - 1] + $ordered[$mid]) / 2
    }
    [ordered]@{ min = $ordered[0]; median = $median; max = $ordered[-1] }
}

function Measure-Scope($Trial, [string]$Branch) {
    $private = foreach ($sample in $Trial) {
        ($sample.processes | Where-Object { $Branch -eq 'all' -or $_.branch -eq $Branch } |
            Measure-Object -Property private_bytes -Sum).Sum
    }
    $working = foreach ($sample in $Trial) {
        ($sample.processes | Where-Object { $Branch -eq 'all' -or $_.branch -eq $Branch } |
            Measure-Object -Property working_set_bytes -Sum).Sum
    }
    [ordered]@{ private_bytes = Measure-Bytes $private; working_set_bytes = Measure-Bytes $working }
}

function Format-Range($Value) {
    '{0:N1} [{1:N1}–{2:N1}]' -f ($Value.median / 1MB), ($Value.min / 1MB), ($Value.max / 1MB)
}

$report = [ordered]@{}
$lines = [Collections.Generic.List[string]]::new()
$lines.Add('## Windows Flutter 预览实测')
$lines.Add('')
$lines.Add("基线为 $($build.baseline.tag) $($build.baseline.commit.Substring(0,7))。同一 Windows runner，双轮交叉启动，每轮每页每端采集 5 次。两端使用相同的 24 个合成节点、窗口客户区及 sing-box 内核文件。")
$lines.Add('')
$lines.Add('每个试次以两条并发连接经 sing-box 转发 8 个 HTTP 请求，总计 8 MiB。SOCKS5 出站与 HTTP 源站均为本机测试端点。采样时逐次核对活跃内核连接。性能采样关闭系统接管，系统代理与 TUN 另行验证。')
$lines.Add('')
$lines.Add('数值为 MiB，中位数 [最小–最大]。Private Bytes 为进程私有提交量。Working Set 为当时驻留内存，逐进程求和会重复计入共享页。')
$lines.Add('')
$lines.Add('旧版 Tauri 主进程同时承载前端宿主和 Rust，无法用进程计数拆分。前端行分别列出旧版 WebView2 子树和预览 Flutter 宿主子树。完整应用树用于整机应用内存对比。')
foreach ($scenario in @('overview','nodes')) {
    $scenarioChecks = @($checks | Where-Object scenario -EQ $scenario)
    $expectedChecks = 2 * $environment.rounds
    $verified = $scenarioChecks.Count -eq $expectedChecks -and
        @($scenarioChecks | Where-Object { -not $_.uia.confirmed }).Count -eq 0
    $lines.Add('')
    if (-not $verified) { throw "$scenario 未完成两端页面确认。" }
    $geometry = @($samples | Where-Object scenario -EQ $scenario |
        ForEach-Object { "$($_.client_width)x$($_.client_height)@$($_.dpi)" } | Sort-Object -Unique)
    if ($geometry.Count -ne 1) { throw "$scenario 的窗口尺寸或 DPI 不一致。" }
    $title = if ($scenario -eq 'nodes') { '节点页转发中' } else {
        '概览页转发中'
    }
    $lines.Add("### $title")
    $lines.Add('')
    $lines.Add('| 应用 | 进程范围 | Private Bytes | Working Set |')
    $lines.Add('| --- | --- | ---: | ---: |')
    $metrics = [ordered]@{}
    foreach ($app in @('legacy','flutter')) {
        $subset = @($samples | Where-Object { $_.scenario -eq $scenario -and $_.app -eq $app })
        $expected = $environment.rounds * $environment.sample_count_per_trial
        if ($subset.Count -ne $expected) { throw "$app $scenario 采样数 $($subset.Count)，期望 $expected。" }
        foreach ($round in 1..$environment.rounds) {
            $match = @($trials | Where-Object { $_.app -eq $app -and $_.scenario -eq $scenario -and $_.round -eq $round })
            $pageCheck = @($scenarioChecks | Where-Object { $_.app -eq $app -and $_.round -eq $round })
            $roundSamples = @($subset | Where-Object round -EQ $round)
            if ($match.Count -ne 1 -or $pageCheck.Count -ne 1 -or
                $roundSamples.Count -ne $environment.sample_count_per_trial -or
                @($roundSamples.index | Sort-Object -Unique).Count -ne $environment.sample_count_per_trial) {
                throw "$app $scenario 第 $round 轮的页面、流量或采样记录不完整。"
            }
            $trial = $match[0]
            if (-not $trial.verified -or $trial.expected_requests -ne $workload.requests_per_page -or
                $trial.socks_requests -ne $workload.requests_per_page -or
                $trial.origin_requests -ne $workload.requests_per_page -or
                $trial.completed_requests -ne $workload.requests_per_page -or
                $trial.expected_payload_bytes -ne $workload.payload_bytes_per_page -or
                $trial.received_payload_bytes -ne $workload.payload_bytes_per_page -or
                $trial.rejected_connections -ne 0 -or
                ($app -eq 'flutter' -and $scenario -eq 'nodes' -and -not $trial.tray_hide_verified)) {
                throw "$app $scenario 第 $round 轮的转发或托盘验证未通过。"
            }
            foreach ($sample in $roundSamples) {
                $core = @($sample.processes | Where-Object branch -EQ 'sing-box')
                if ($sample.traffic.clash_matched_connections -le 0 -or $sample.core_pid -le 0 -or
                    $core.Count -ne 1 -or $core[0].pid -ne $sample.core_pid) {
                    throw "$app $scenario 第 $round 轮有采样缺少活动转发证据。"
                }
            }
        }
        $scopes = if ($app -eq 'legacy') {
            [ordered]@{ all = '完整应用树'; webview2 = 'WebView2 子树'; 'shared-tauri-host' = 'Tauri 共享主进程'; 'sing-box' = 'sing-box 内核' }
        } else {
            [ordered]@{ all = '完整应用树'; 'flutter-frontend' = 'Flutter 前端宿主子树'; 'rust-backend' = 'Rust 后端子树'; 'sing-box' = 'sing-box 内核' }
        }
        $label = if ($app -eq 'legacy') { 'v1.0.46' } else { 'Flutter 预览' }
        $metrics[$app] = [ordered]@{}
        foreach ($scope in $scopes.Keys) {
            $entry = Measure-Scope $subset $scope
            $metrics[$app][$scope] = $entry
            $lines.Add("| $label | $($scopes[$scope]) | $(Format-Range $entry.private_bytes) | $(Format-Range $entry.working_set_bytes) |")
        }
    }
    $deltas = [ordered]@{}
    foreach ($counter in @('private_bytes','working_set_bytes')) {
        $base = $metrics.legacy.all[$counter].median
        $new = $metrics.flutter.all[$counter].median
        $deltas[$counter] = @{ bytes = $new - $base; percent = [math]::Round(100 * ($new - $base) / $base, 2) }
    }
    $lines.Add('')
    $lines.Add(('完整应用树中位数变化（预览相对 v1.0.46）为 Private Bytes {0:+0.0;-0.0;0}% 与 Working Set {1:+0.0;-0.0;0}%。' -f
        $deltas.private_bytes.percent, $deltas.working_set_bytes.percent))
    $report[$scenario] = @{
        status = 'page_verified'; window_geometry = $geometry[0]
        sample_count_per_app = $expected; metrics = $metrics; full_tree_delta = $deltas
        traffic = @{ verified = $true; trials = $expectedChecks; requests_per_trial = $workload.requests_per_page
            payload_bytes_per_trial = $workload.payload_bytes_per_page }
    }
}
Write-JsonFile "$Directory/comparison.json" $report
$lines | Set-Content -LiteralPath "$Directory/comparison.md" -Encoding utf8NoBOM
if ($env:GITHUB_STEP_SUMMARY) { $lines | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8NoBOM }
