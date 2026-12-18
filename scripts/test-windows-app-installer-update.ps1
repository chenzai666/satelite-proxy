param([Parameter(Mandatory)][string]$Installer)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:CI -ne 'true' -or $env:GITHUB_ACTIONS -ne 'true' -or -not $env:RUNNER_TEMP) {
    throw '安装更新冒烟测试仅在 Windows GitHub Actions 运行。'
}

$installerPath = (Resolve-Path -LiteralPath $Installer).Path
$scratch = Join-Path $env:RUNNER_TEMP "satelite-installer-update-$($PID)"
$install = Join-Path $scratch 'Satelite 更新测试'
$exe = Join-Path $install 'satelite-proxy.exe'
$uninstaller = Join-Path $install 'uninstall.exe'
$dataDir = Join-Path $install 'data'
$sentinel = Join-Path $dataDir 'ci-user-data.txt'
New-Item -ItemType Directory -Path $scratch | Out-Null

function Invoke-Setup([string]$Arguments) {
    $process = Start-Process -FilePath $installerPath -ArgumentList $Arguments -PassThru -Wait -WindowStyle Hidden
    try {
        if ($process.ExitCode -ne 0) { throw "Satelite 安装程序退出码 $($process.ExitCode)" }
    } finally { $process.Dispose() }
}

try {
    Invoke-Setup "/S /NS /D=$install"
    if (-not (Test-Path -LiteralPath $uninstaller -PathType Leaf)) { throw '指定路径缺少 NSIS 卸载程序' }
    $expected = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
    New-Item -ItemType Directory -Path $dataDir | Out-Null
    Set-Content -LiteralPath $sentinel -Value 'preserve-ci-user-data' -NoNewline
    $stream = [IO.File]::Open($exe, 'Append', 'Write', 'None')
    try { $stream.WriteByte(0) } finally { $stream.Dispose() }

    # 与更新助手使用相同的 NSIS 参数，并验证带空格和中文的安装目录。
    Invoke-Setup "/S /UPDATE /NS /D=$install"
    if ((Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -ne $expected) { throw '更新未替换旧程序' }
    if ((Get-Content -LiteralPath $sentinel -Raw) -ne 'preserve-ci-user-data') { throw '更新改变了已有数据' }
    Write-Host 'NSIS 安装与覆盖更新通过，已核对程序摘要和数据保留。'
} finally {
    if (Test-Path -LiteralPath $uninstaller -PathType Leaf) {
        $process = Start-Process -FilePath $uninstaller -ArgumentList '/S' -PassThru -Wait -WindowStyle Hidden
        try {
            if ($process.ExitCode -ne 0) { throw "Satelite 卸载程序退出码 $($process.ExitCode)" }
        } finally { $process.Dispose() }
    }
    if (Test-Path -LiteralPath $sentinel -PathType Leaf) { Remove-Item -LiteralPath $sentinel }
    foreach ($directory in $dataDir, $install, $scratch) {
        if ((Test-Path -LiteralPath $directory -PathType Container) -and -not (Get-ChildItem -LiteralPath $directory -Force)) {
            Remove-Item -LiteralPath $directory
        }
    }
    if (Test-Path -LiteralPath $exe) { throw '安装更新冒烟测试的程序仍然存在' }
}
