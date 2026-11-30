param([Parameter(Mandatory)][string]$Directory)

. "$PSScriptRoot/Common.ps1"
$null = Get-PreviewWorkDir $Directory
$samples = @(Get-Content -LiteralPath "$Directory/samples.json" -Raw | ConvertFrom-Json)
$checks = @(Get-Content -LiteralPath "$Directory/window-checks.json" -Raw | ConvertFrom-Json)
$environment = Get-Content -LiteralPath "$Directory/environment.json" -Raw | ConvertFrom-Json
$build = Get-Content -LiteralPath "$Directory/build.json" -Raw | ConvertFrom-Json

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
$lines.Add("基线为 $($build.baseline.tag) $($build.baseline.commit.Substring(0,7))。同一 runner，双轮交叉启动，每轮每端采集 5 次。两端使用相同离线合成数据、窗口客户区及内核文件。代理内核停用。")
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
    if ($scenario -eq 'nodes' -and -not $verified) {
        $lines.Add('### 节点页')
        $lines.Add('')
        $lines.Add('节点页未在两端所有轮次通过 UI Automation 导航及合成节点校验。以下比较仅覆盖离线启动待机。单侧原始采样保存在 samples.json。')
        $report[$scenario] = @{ status = 'unavailable'; reason = 'paired UIA navigation or fixture verification unavailable' }
        continue
    }
    $title = if ($scenario -eq 'nodes') { '节点页待机' } elseif ($verified) { '概览页待机' } else {
        '启动窗口待机'
    }
    $lines.Add("### $title")
    $lines.Add('')
    if ($scenario -eq 'overview' -and -not $verified) {
        $lines.Add('两端均通过可见、响应的 HWND 和对应进程树检查。当前可比状态为启动窗口待机，概览内容未在所有轮次通过 UI Automation 校验。')
        $lines.Add('')
    }
    $lines.Add('| 应用 | 进程范围 | Private Bytes | Working Set |')
    $lines.Add('| --- | --- | ---: | ---: |')
    $metrics = [ordered]@{}
    foreach ($app in @('legacy','flutter')) {
        $subset = @($samples | Where-Object { $_.scenario -eq $scenario -and $_.app -eq $app })
        $expected = $environment.rounds * $environment.sample_count_per_trial
        if ($subset.Count -ne $expected) { throw "$app $scenario 采样数 $($subset.Count)，期望 $expected。" }
        $scopes = if ($app -eq 'legacy') {
            [ordered]@{ all = '完整应用树'; webview2 = 'WebView2 子树'; 'shared-tauri-host' = 'Tauri 共享主进程' }
        } else {
            [ordered]@{ all = '完整应用树'; 'flutter-frontend' = 'Flutter 前端宿主子树'; 'rust-backend' = 'Rust 后端子树' }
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
        status = if ($verified) { 'page_verified' } else { 'visible_startup_idle' }
        sample_count_per_app = $expected; metrics = $metrics; full_tree_delta = $deltas
    }
}
Write-JsonFile "$Directory/comparison.json" $report
$lines | Set-Content -LiteralPath "$Directory/comparison.md" -Encoding utf8NoBOM
if ($env:GITHUB_STEP_SUMMARY) { $lines | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8NoBOM }
