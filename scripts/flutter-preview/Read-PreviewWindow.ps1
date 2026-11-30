# 单独运行 UIA，便于父脚本对阻塞的桌面提供程序设硬超时。
param(
    [Parameter(Mandatory)][long]$Window,
    [Parameter(Mandatory)][ValidateSet('overview', 'nodes')][string]$Scenario
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$root = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$Window)
$condition = [Windows.Automation.Condition]::TrueCondition
$scope = [Windows.Automation.TreeScope]::Descendants
$navigation = '^(Nodes|节点)$'
$marker = if ($Scenario -eq 'nodes') { 'CI-Fixture-002' } else { 'Overview/概览 + traffic label' }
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
