#requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Installer)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $IsWindows -or $env:CI -ne 'true' -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or -not $env:RUNNER_TEMP) {
    throw '安装存储测试仅在 GitHub 托管的 Windows runner 运行。'
}

$candidate = Get-Item -LiteralPath $Installer
if ($candidate.PSIsContainer -or $candidate.Extension -ne '.exe') { throw '请提供候选 NSIS 安装包。' }
$runnerTemp = Get-Item -LiteralPath $env:RUNNER_TEMP
if (-not $runnerTemp.PSIsContainer -or ($runnerTemp.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'RUNNER_TEMP 必须是普通目录。'
}

$scratch = Join-Path $runnerTemp.FullName ('satelite-install-storage-{0:N}' -f [guid]::NewGuid())
$install = Join-Path $scratch 'Satelite 正式安装'
$foreignInstall = Join-Path $scratch 'Satelite 冲突安装'
$portableInstall = Join-Path $scratch 'Satelite 便携目录'
$roaming = Join-Path $scratch 'Roaming'
$local = Join-Path $scratch 'Local'
$processTemp = Join-Path $scratch 'Temp'
$appData = Join-Path $roaming 'com.satelite.proxy'
$legacyAsset = 'Satelite_1.0.50_x64-setup.exe'
$legacyInstaller = Join-Path $scratch $legacyAsset
$legacyInstallerHash = '2bb89e1c16d07fe84bc3e75307c95dd8d83145f19475d0345722cfb837db22bc'
$runtimeFixtures = [ordered]@{
    'bin/version.txt' = [Text.Encoding]::UTF8.GetBytes("v1.0.50-ci-legacy`r`n")
    'config/custom-test.json' = [Text.Encoding]::UTF8.GetBytes('{"outbounds":[],"ci":"旧版配置"}')
    'mihomo/Country.mmdb' = [byte[]](0x00, 0x4D, 0x4D, 0x44, 0x42, 0xFF)
}
$storeRelative = 'data/store.json'
$storeBytes = [Text.Encoding]::UTF8.GetBytes('{"subscriptions":[],"nodes":[],"settings":{},"ci":"保留原始字节"}')
$migrationMarkers = @(
    '.satelite-runtime-storage/record.json'
    '.satelite-runtime-storage/migration.lock'
    '.satelite-runtime-storage/complete'
    'bin/.satelite-storage-owner'
    'config/.satelite-storage-owner'
    'mihomo/.satelite-storage-owner'
)

function Invoke-IsolatedProcess {
    param(
        [string]$Path,
        [string]$Arguments,
        [int]$TimeoutSeconds = 120,
        [switch]$CaptureOutput
    )

    $start = [Diagnostics.ProcessStartInfo]::new($Path)
    $start.Arguments = $Arguments
    $start.WorkingDirectory = $scratch
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Environment['APPDATA'] = $roaming
    $start.Environment['LOCALAPPDATA'] = $local
    $start.Environment['TEMP'] = $processTemp
    $start.Environment['TMP'] = $processTemp
    [void]$start.Environment.Remove('GH_TOKEN')
    [void]$start.Environment.Remove('GITHUB_TOKEN')
    if ($CaptureOutput) {
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.StandardOutputEncoding = [Text.Encoding]::UTF8
        $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    }

    $startedAt = [DateTime]::UtcNow
    $process = [Diagnostics.Process]::Start($start)
    try {
        Write-Verbose "已启动隔离进程 $Path，PID $($process.Id)，启动时间 $($startedAt.ToString('o'))。"
        if ($CaptureOutput) {
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
        }
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            throw "进程 $Path 超过 ${TimeoutSeconds} 秒。"
        }
        if ($CaptureOutput) {
            return [pscustomobject]@{
                ExitCode = $process.ExitCode
                Stdout = $stdout.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
                Stderr = $stderr.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
            }
        }
        if ($process.ExitCode -ne 0) { throw "进程 $Path 退出码 $($process.ExitCode)，参数 $Arguments。" }
    } finally {
        try {
            if (-not $process.HasExited) {
                $process.Kill($true)
                if (-not $process.WaitForExit(10000)) { throw "隔离进程 $($process.Id) 仍在运行。" }
            }
        } finally { $process.Dispose() }
    }
}

function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Write-Fixture([string]$Path, [byte[]]$Bytes) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllBytes($Path, $Bytes)
}

function Assert-Fixture([string]$Path, [byte[]]$Bytes, [string]$ExpectedHash) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "缺少测试文件 $Path。" }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($Path)) -cne [Convert]::ToHexString($Bytes) -or
        (Get-Sha256 $Path) -ne $ExpectedHash) {
        throw "测试文件内容或 SHA-256 改变 $Path。"
    }
}

function Assert-InstalledStorage([string]$Stage) {
    try {
        $result = Invoke-IsolatedProcess $exe '--verify-install-storage' -TimeoutSeconds 30 -CaptureOutput
        if ($result.ExitCode -ne 0) { throw "验证模式退出码 $($result.ExitCode)：$($result.Stderr.Trim())" }
        $report = $result.Stdout | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($report.mode -cne 'installed') { throw "验证模式返回 $($report.mode)。" }
        foreach ($name in 'bin', 'config', 'mihomo') {
            $reported = $report[$name]
            $expected = Join-Path $install $name
            if ($reported -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($reported) -or
                [IO.Path]::GetFullPath($reported) -ine $expected -or
                -not (Test-Path -LiteralPath $expected -PathType Container)) {
                throw "顶层 $name 目录错误，预期 $expected，实际 $reported。"
            }
        }
        foreach ($relative in $runtimeFixtures.Keys) {
            Assert-Fixture (Join-Path $install $relative) $runtimeFixtures[$relative] $oldHashes[$relative]
            Assert-Fixture (Join-Path $appData $relative) $runtimeFixtures[$relative] $oldHashes[$relative]
        }
        Assert-Fixture $store $storeBytes $storeHash
        if (Test-Path -LiteralPath (Join-Path $install $storeRelative)) { throw 'AppData store 出现在安装目录。' }
    } catch { throw "${Stage}：$($_.Exception.Message)" }
}

function Uninstall-TestApp([string]$Directory) {
    $uninstaller = Join-Path $Directory 'uninstall.exe'
    if (Test-Path -LiteralPath $uninstaller -PathType Leaf) {
        foreach ($path in $scratch, $Directory, $uninstaller) {
            if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "卸载路径已重定向：$path"
            }
        }
        # _?= 使 NSIS 原地卸载，退出后再删除仍在原位置的卸载器。
        Invoke-IsolatedProcess $uninstaller "/S _?=$Directory"
        if (Test-Path -LiteralPath $uninstaller -PathType Leaf) { Remove-Item -LiteralPath $uninstaller -Force }
    }
    if (Test-Path -LiteralPath (Join-Path $Directory 'satelite-proxy.exe')) {
        throw "NSIS 卸载后仍有程序文件 $Directory。"
    }
}

function Remove-TestScratch {
    $root = Get-Item -LiteralPath $scratch -Force
    if ($root.Parent.FullName -ine $runnerTemp.FullName -or
        ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "清理目录已重定向：$scratch"
    }

    # 先固定隔离目录内的清单。递归枚举不跟随链接，删除逐项使用字面路径。
    $entries = @(Get-ChildItem -LiteralPath $scratch -Force -Recurse)
    $errors = [Collections.Generic.List[string]]::new()
    $released = 0L
    foreach ($entry in $entries) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $errors.Add("保留重解析点 $($entry.FullName)。")
        } elseif (-not $entry.PSIsContainer) {
            try {
                $stream = [IO.File]::Open($entry.FullName, 'Open', 'Read', 'None')
                try { $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash }
                finally { $stream.Dispose() }
                Write-Verbose "清理 $($entry.FullName)，$($entry.Length) 字节，SHA-256 $hash。"
                Remove-Item -LiteralPath $entry.FullName -Force
                $released += $entry.Length
            } catch { $errors.Add("保留 $($entry.FullName)（$($entry.Length) 字节）：$($_.Exception.Message)") }
        }
    }
    if (-not $errors.Count -and @(Get-ChildItem -LiteralPath $scratch -File -Force -Recurse).Count -eq 0) {
        $subdirs = @($entries | Where-Object PSIsContainer | Sort-Object { $_.FullName.Length } -Descending)
        foreach ($directory in ($subdirs + $root)) {
            try { [IO.Directory]::Delete($directory.FullName) }
            catch { $errors.Add("保留目录 $($directory.FullName)：$($_.Exception.Message)") }
        }
    }
    Write-Host "从安装测试隔离目录逐文件清理了 $released 字节。"
    if (Test-Path -LiteralPath $scratch) { $errors.Add("隔离目录仍存在：$scratch") }
    if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
}

$exe = Join-Path $install 'satelite-proxy.exe'
$store = Join-Path $appData $storeRelative
$testError = $null
New-Item -ItemType Directory -Path $scratch | Out-Null
try {
    foreach ($directory in $roaming, $local, $processTemp) { [void][IO.Directory]::CreateDirectory($directory) }

    & gh release download v1.0.50 --repo chenzai666/satelite-proxy --pattern $legacyAsset --output $legacyInstaller
    if ($LASTEXITCODE -ne 0) { throw "下载 v1.0.50 NSIS 安装包失败，gh 退出码 $LASTEXITCODE。" }
    if ((Get-Sha256 $legacyInstaller) -ne $legacyInstallerHash) { throw 'v1.0.50 NSIS 安装包 SHA-256 不匹配。' }

    # /D= 必须放在 NSIS 参数末尾，带空格的完整路径保持原样。
    Invoke-IsolatedProcess $legacyInstaller "/S /NS /D=$install"
    if (-not (Test-Path -LiteralPath (Join-Path $install 'uninstall.exe') -PathType Leaf)) {
        throw 'v1.0.50 指定安装路径缺少 NSIS 卸载器。'
    }
    $oldExeHash = Get-Sha256 $exe
    $oldHashes = @{}
    foreach ($relative in $runtimeFixtures.Keys) {
        $path = Join-Path $appData $relative
        Write-Fixture $path $runtimeFixtures[$relative]
        $oldHashes[$relative] = Get-Sha256 $path
    }
    Write-Fixture $store $storeBytes
    $storeHash = Get-Sha256 $store

    $updateArguments = "/S /UPDATE /NS /D=$install"
    Invoke-IsolatedProcess $candidate.FullName $updateArguments
    $candidateExeHash = Get-Sha256 $exe
    if ($candidateExeHash -eq $oldExeHash) { throw '覆盖安装未替换 v1.0.50 程序。' }
    Assert-InstalledStorage '首次迁移'

    $migratedState = @{}
    foreach ($relative in ($migrationMarkers + @($runtimeFixtures.Keys))) {
        $file = Get-Item -LiteralPath (Join-Path $install $relative) -Force
        $migratedState[$relative] = @{ Hash = Get-Sha256 $file.FullName; LastWrite = $file.LastWriteTimeUtc }
    }
    Assert-InstalledStorage '重新启动验证模式'
    foreach ($relative in $migratedState.Keys) {
        $file = Get-Item -LiteralPath (Join-Path $install $relative) -Force
        if ((Get-Sha256 $file.FullName) -ne $migratedState[$relative].Hash -or
            $file.LastWriteTimeUtc -ne $migratedState[$relative].LastWrite) {
            throw "重启改写了已迁移文件 $relative。"
        }
    }

    # 改变已退出程序的摘要，确认第二次安装确实替换了程序。
    $stream = [IO.File]::Open($exe, 'Append', 'Write', 'None')
    try { $stream.WriteByte(0) } finally { $stream.Dispose() }
    Invoke-IsolatedProcess $candidate.FullName $updateArguments
    if ((Get-Sha256 $exe) -ne $candidateExeHash) { throw '再次覆盖未恢复候选程序的 SHA-256。' }
    foreach ($relative in $migratedState.Keys) {
        if ((Get-Sha256 (Join-Path $install $relative)) -ne $migratedState[$relative].Hash) {
            throw "NSIS 覆盖安装更改了已迁移文件 $relative。"
        }
    }
    Assert-InstalledStorage '覆盖安装后的验证模式'

    $portableExe = Join-Path $portableInstall 'satelite-proxy.exe'
    [void][IO.Directory]::CreateDirectory($portableInstall)
    Copy-Item -LiteralPath $exe -Destination $portableExe
    [IO.File]::WriteAllBytes((Join-Path $portableInstall 'portable.flag'), [byte[]]::new(0))
    $portableResult = Invoke-IsolatedProcess $portableExe '--verify-install-storage' -TimeoutSeconds 30 -CaptureOutput
    if ($portableResult.ExitCode -ne 0) { throw "便携模式退出码 $($portableResult.ExitCode)：$($portableResult.Stderr.Trim())" }
    $portablePaths = $portableResult.Stdout | ConvertFrom-Json -AsHashtable
    if ($portablePaths.mode -cne 'portable') { throw '未识别便携版标记。' }
    foreach ($name in 'bin', 'config', 'mihomo') {
        if ($portablePaths[$name] -ine (Join-Path $portableInstall $name)) { throw "便携版 $name 路径改变。" }
    }
    if (@(Get-ChildItem -LiteralPath $portableInstall -Force).Count -ne 2) { throw '便携版触发了安装版迁移。' }
    Uninstall-TestApp $install

    Invoke-IsolatedProcess $candidate.FullName "/S /NS /D=$foreignInstall"
    $foreignConfig = Join-Path $foreignInstall 'config/custom-test.json'
    $foreignBytes = [Text.Encoding]::UTF8.GetBytes('{"ci":"外部配置"}')
    Write-Fixture $foreignConfig $foreignBytes
    $foreignHash = Get-Sha256 $foreignConfig
    $failure = Invoke-IsolatedProcess (Join-Path $foreignInstall 'satelite-proxy.exe') '--verify-install-storage' -TimeoutSeconds 30 -CaptureOutput
    if ($failure.ExitCode -ne 1 -or [string]::IsNullOrWhiteSpace($failure.Stderr) -or $failure.Stdout.Trim()) {
        throw "外部 config 冲突应以退出码 1 和 stderr 报错，实际为 $($failure.ExitCode)：$($failure.Stderr.Trim())"
    }
    if (@(Get-ChildItem -LiteralPath (Split-Path -LiteralPath $foreignConfig) -Force).Count -ne 1) {
        throw '冲突验证改变了外部 config 目录中的条目。'
    }
    Assert-Fixture $foreignConfig $foreignBytes $foreignHash
    foreach ($relative in $runtimeFixtures.Keys) {
        Assert-Fixture (Join-Path $appData $relative) $runtimeFixtures[$relative] $oldHashes[$relative]
    }
    Assert-Fixture $store $storeBytes $storeHash
} catch {
    $testError = $_
} finally {
    $cleanupErrors = @()
    foreach ($directory in $foreignInstall, $install) {
        try { Uninstall-TestApp $directory } catch { $cleanupErrors += $_ }
    }
    try { Remove-TestScratch } catch { $cleanupErrors += $_ }
    foreach ($cleanupError in $cleanupErrors) { Write-Warning $cleanupError.Exception.Message }
    if ($testError) { throw $testError }
    if ($cleanupErrors.Count) { throw $cleanupErrors[0] }
}

Write-Host 'v1.0.50 升级迁移、重启幂等、NSIS 覆盖保留、便携路径与外部配置冲突保护均通过。'
