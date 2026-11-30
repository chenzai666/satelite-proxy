$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-PreviewWorkDir([string]$Path) {
    if (-not $IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or
        $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or -not $env:RUNNER_TEMP) {
        throw '此流程仅在 GitHub 托管的 Windows runner 上运行。'
    }
    $runner = [IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') + '\'
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not $full.StartsWith($runner, [StringComparison]::OrdinalIgnoreCase)) {
        throw "工作目录必须是 RUNNER_TEMP 的子目录：$full"
    }
    return $full
}

function Invoke-Checked {
    param([string]$File, [string[]]$Arguments)
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$File 退出码 $LASTEXITCODE" }
}

function Assert-Sha256([string]$File, [string]$Expected) {
    $hash = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -cne $Expected) { throw "SHA256 不匹配：$File，实际 $hash，期望 $Expected" }
}

function Receive-Archive([string]$Uri, [string]$Destination, [string]$Sha256) {
    Invoke-Checked curl.exe @('--fail','--location','--silent','--show-error',
        '--retry','4','--retry-delay','2','--retry-max-time','600','--connect-timeout','20',
        '--max-time','600','--proto','=https','--proto-redir','=https','--output',$Destination,$Uri)
    Assert-Sha256 $Destination $Sha256
}

function Write-JsonFile([string]$Path, $Data) {
    ConvertTo-Json -InputObject $Data -Depth 16 | Set-Content -LiteralPath $Path -Encoding utf8NoBOM
}
