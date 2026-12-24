# 为正式版和 Flutter Dev 的 Xray 兼容性回归准备官方 Windows x64 内核。
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

if (-not $IsWindows -or $env:CI -ne 'true' -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:RUNNER_OS -ne 'Windows' -or
    $env:RUNNER_ARCH -ne 'X64' -or -not $env:RUNNER_TEMP -or -not $env:GITHUB_ENV) {
    throw '此脚本仅供 GitHub 托管的 Windows x64 Actions runner 使用。'
}

$runnerTemp = Get-Item -LiteralPath $env:RUNNER_TEMP -Force
$githubEnv = Get-Item -LiteralPath $env:GITHUB_ENV -Force
if (-not $runnerTemp.PSIsContainer -or ($runnerTemp.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    $githubEnv.PSIsContainer -or ($githubEnv.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    ($githubEnv.Directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    -not $githubEnv.DirectoryName.Equals((Join-Path $runnerTemp.FullName '_runner_file_commands'), [StringComparison]::OrdinalIgnoreCase) -or
    $runnerTemp.FullName -match '[\r\n]') {
    throw 'RUNNER_TEMP 或 GITHUB_ENV 路径无法验证。'
}

$version = '26.12.22'
$asset = 'Xray-windows-64.zip'
$assetUrl = "https://github.com/XTLS/Xray-core/releases/download/v${version}/$asset"
# 已对照官方 Release API 的 asset.digest 与发布附件 .dgst。
$expectedSha256 = '911102b2e68f91e38c44a54081657c25c586a1f4119a809b68e24c2e382a369d'

function Remove-OwnedFile([string]$Path, [string]$Directory) {
    $parent = Get-Item -LiteralPath $Directory -Force
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $item) { return }
    if (-not $parent.PSIsContainer -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        -not $item.DirectoryName.Equals($Directory, [StringComparison]::OrdinalIgnoreCase)) {
        throw "拒绝清理无法验证的文件 $Path"
    }
    Remove-Item -LiteralPath $item.FullName
}

$stagePath = Join-Path $runnerTemp.FullName "satelite-xray-compat-$version"
# 只操作本次创建的目录。已有目录由 runner 回收，避免复用或清理未知文件。
$stage = New-Item -ItemType Directory -Path $stagePath
if (-not $stage.FullName.Equals($stagePath, [StringComparison]::OrdinalIgnoreCase) -or
    ($stage.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw '无法验证新建的 Xray 暂存目录。'
}
$zipPath = Join-Path $stage.FullName $asset
$exePath = Join-Path $stage.FullName 'xray.exe'
$ready = $false
try {
    Invoke-WebRequest -Uri $assetUrl -OutFile $zipPath -TimeoutSec 120 -MaximumRetryCount 2 -RetryIntervalSec 5
    $zipSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
    if ($zipSha256 -ne $expectedSha256) {
        throw "Xray v$version 发布 ZIP 的 SHA-256 校验失败。"
    }

    $archive = [IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entries = @($archive.Entries | Where-Object { $_.FullName -ceq 'xray.exe' })
        if ($entries.Count -ne 1 -or $entries[0].Length -le 0) {
            throw '发布 ZIP 必须恰好包含一个位于根目录的 xray.exe。'
        }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $exePath, $false)
    } finally {
        $archive.Dispose()
    }

    $versionOutput = @(& $exePath version)
    $versionExitCode = $LASTEXITCODE
    $versionPattern = '^Xray ' + [regex]::Escape($version) + '(?:\s|$)'
    if ($versionExitCode -ne 0 -or $versionOutput.Count -eq 0 -or
        $versionOutput[0] -cnotmatch $versionPattern) {
        throw "xray.exe 未报告预期版本 $version（退出码 $versionExitCode）。"
    }

    Remove-OwnedFile $zipPath $stage.FullName
    Add-Content -LiteralPath $githubEnv.FullName -Encoding utf8 -Value "SATELITE_XRAY_COMPAT_BIN=$exePath"
    $ready = $true
    Write-Host "$($versionOutput[0])"
    Write-Host "发布 ZIP SHA-256 $expectedSha256"
    Write-Host "SATELITE_XRAY_COMPAT_BIN=$exePath"
} finally {
    if (-not $ready) {
        foreach ($ownedPath in @($zipPath, $exePath)) {
            try { Remove-OwnedFile $ownedPath $stage.FullName }
            catch { Write-Warning $_.Exception.Message }
        }
        try {
            $remaining = Get-Item -LiteralPath $stage.FullName -Force
            if ($remaining.PSIsContainer -and -not ($remaining.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                -not (Get-ChildItem -LiteralPath $remaining.FullName -Force | Select-Object -First 1)) {
                [IO.Directory]::Delete($remaining.FullName, $false)
            }
        } catch {
            Write-Warning $_.Exception.Message
        }
    }
}
