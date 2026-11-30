# 单独运行 UIA，便于父脚本对阻塞的桌面提供程序设硬超时。
param(
    [Parameter(Mandatory)][long]$Window,
    [Parameter(Mandatory)][ValidateSet('overview', 'nodes', 'start-proxy', 'proxy-running')][string]$Scenario
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$root = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Window)
$condition = [Windows.Automation.Condition]::TrueCondition
$scope = [Windows.Automation.TreeScope]::Descendants
$navigation = '^(Nodes|节点)$'
$marker = switch ($Scenario) {
    nodes { 'CI-Fixture-002' }
    overview { 'Overview/概览 + traffic label' }
    'start-proxy' { 'Start/启动代理' }
    'proxy-running' { 'Stop/停止代理' }
}
$seen = @()
$invoked = $false
$clock = [Diagnostics.Stopwatch]::StartNew()

do {
    $items = $root.FindAll($scope, $condition)
    $seen = @()
    $heading = $false
    $traffic = $false
    foreach ($element in $items) {
        try {
            $name = $element.Current.Name
            if (-not $name -or $element.Current.IsOffscreen) { continue }
            if ($seen.Count -lt 45) { $seen += $name }
            if ($Scenario -eq 'overview') {
                $heading = $heading -or $name -match '^(Overview|概览)$'
                $traffic = $traffic -or $name -match '(上传|下载|运行时长|Upload|Download|Uptime)'
            }
            $button = $element.Current.ControlType -eq [Windows.Automation.ControlType]::Button
            if ($button -and $element.Current.IsEnabled) {
                if ($Scenario -eq 'start-proxy' -and $name -match '^(Start|启动代理)$') {
                    $pattern = $null
                    if ($element.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
                        $pattern.Invoke()
                        [pscustomobject]@{ confirmed = $true; marker = $marker; invoked = $true; names = $seen } |
                            ConvertTo-Json -Depth 3 -Compress
                        exit
                    }
                }
                if ($Scenario -eq 'proxy-running' -and $name -match '^(Stop|停止代理)$') {
                    [pscustomobject]@{ confirmed = $true; marker = $marker; invoked = $false; names = $seen } |
                        ConvertTo-Json -Depth 3 -Compress
                    exit
                }
            }
            if (($Scenario -eq 'overview' -and $heading -and $traffic) -or
                ($Scenario -eq 'nodes' -and $invoked -and $name -match 'CI-Fixture-002(?!\d)')) {
                [pscustomobject]@{
                    confirmed = ($Scenario -eq 'overview' -or $invoked)
                    marker = $marker
                    invoked = $invoked
                    names = $seen
                } | ConvertTo-Json -Depth 3 -Compress
                exit
            }
            if ($Scenario -eq 'nodes' -and -not $invoked -and $name -match $navigation) {
                $pattern = $null
                if ($element.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
                    $pattern.Invoke()
                    $invoked = $true
                    break
                }
                if ($element.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                    $pattern.Select()
                    $invoked = $true
                    break
                }
            }
        } catch [Windows.Automation.ElementNotAvailableException] {
            # Navigation may replace the current visual tree while enumerating it.
        }
    }
    Start-Sleep -Milliseconds 400
} while ($clock.Elapsed.TotalSeconds -lt 12)

[pscustomobject]@{ confirmed = $false; marker = $marker; invoked = $invoked; names = $seen } |
    ConvertTo-Json -Depth 3 -Compress
