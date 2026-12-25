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
$portableInstall = Join-Path $scratch 'Satelite 便携目录'
$processTemp = Join-Path $scratch 'Temp'
# 固定 GitHub Release API 中两个正式 NSIS 资产的 SHA-256。
$upgradeCases = @(
    @{
        Tag = 'v1.0.50'
        Hash = '2bb89e1c16d07fe84bc3e75307c95dd8d83145f19475d0345722cfb837db22bc'
        HasRuntimeMount = $false
    }
    @{
        Tag = 'v1.0.52'
        Hash = '1e0ff25ffd366d1e982f2578932d221d6c9ecf5bab45841e5939732900197762'
        HasRuntimeMount = $true
    }
)
$runtimeFixtures = [ordered]@{
    'bin/version.txt' = [Text.Encoding]::UTF8.GetBytes("ci-legacy`r`n")
    'config/custom-test.json' = [Text.Encoding]::UTF8.GetBytes('{"outbounds":[],"ci":"旧版配置"}')
    'mihomo/Country.mmdb' = [byte[]](0x00, 0x4D, 0x4D, 0x44, 0x42, 0xFF)
}
$activeRuntimeFixtures = [ordered]@{
    'bin/version.txt' = [Text.Encoding]::UTF8.GetBytes("ci-installed`r`n")
    'config/custom-test.json' = [Text.Encoding]::UTF8.GetBytes('{"outbounds":[],"ci":"安装目录中的现用配置"}')
    'mihomo/Country.mmdb' = [byte[]](0x01, 0x4D, 0x4D, 0x44, 0x42, 0xFE)
}
$profileFixtures = [ordered]@{
    'data/store.json' = [Text.Encoding]::UTF8.GetBytes('{"subscriptions":[],"nodes":[],"settings":{"mixed_port":42080}}')
    'logs/ci-test.log' = [Text.Encoding]::UTF8.GetBytes("旧版日志`r`n")
    'subscriptions/ci-test.txt' = [Text.Encoding]::UTF8.GetBytes("proxies: []`r`n")
    'remote-rule-sets/ci-test.srs' = [byte[]](0x53, 0x52, 0x53, 0x01, 0x00, 0xFF)
    'update_cache.json' = [Text.Encoding]::UTF8.GetBytes('{"source":"chenzai666/satelite-proxy","next_try_at":1}')
}
$webviewFixtures = [ordered]@{
    'EBWebView/Local State' = [Text.Encoding]::UTF8.GetBytes('{"ci":"WebView2 浏览器状态"}')
    'EBWebView/Default/Local Storage/leveldb/000003.log' = [byte[]](0x00, 0x4C, 0x44, 0x42, 0xFF)
}
$runtimeMarkers = @(
    '.satelite-runtime-storage/record.json'
    '.satelite-runtime-storage/migration.lock'
    '.satelite-runtime-storage/complete'
    'bin/.satelite-storage-owner'
    'config/.satelite-storage-owner'
    'mihomo/.satelite-storage-owner'
)

function New-TestDataPaths([string]$Name) {
    $roots = @{
        Roaming = Join-Path $scratch "$Name/Roaming"
        Local = Join-Path $scratch "$Name/Local"
    }
    foreach ($path in $roots.Values) { [void][IO.Directory]::CreateDirectory($path) }
    $roots.AppData = Join-Path $roots.Roaming 'com.satelite.proxy'
    $roots.WebView = Join-Path $roots.Local 'com.satelite.proxy'
    return $roots
}

function Invoke-IsolatedProcess {
    param(
        [string]$Path,
        [string]$Arguments,
        [int]$TimeoutSeconds = 120,
        [switch]$CaptureOutput,
        [string]$StartupProfile
    )

    $start = [Diagnostics.ProcessStartInfo]::new($Path)
    $start.Arguments = $Arguments
    $start.WorkingDirectory = $scratch
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.Environment['APPDATA'] = $dataPaths.Roaming
    $start.Environment['LOCALAPPDATA'] = $dataPaths.Local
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
        if ($StartupProfile) {
            $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
            $store = Join-Path $StartupProfile 'data/store.json'
            $webviewProfile = Join-Path $StartupProfile 'webview/EBWebView'
            $logs = Join-Path $StartupProfile 'logs'
            do {
                if ($process.HasExited) {
                    throw "正式界面过早退出，退出码 $($process.ExitCode)。"
                }
                $process.Refresh()
                if ($process.MainWindowHandle -ne 0 -and
                    (Test-Path -LiteralPath $store -PathType Leaf) -and
                    (Test-Path -LiteralPath $webviewProfile -PathType Container) -and
                    (Test-Path -LiteralPath $logs -PathType Container)) {
                    return
                }
                Start-Sleep -Milliseconds 200
            } while ([DateTime]::UtcNow -lt $deadline)
            throw '正式界面冷启动未在安装路径建立窗口、设置、日志和 WebView2 用户资料。'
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

function Assert-Fixture([string]$Path, [byte[]]$Bytes) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "缺少测试文件 $Path。" }
    if ([Convert]::ToHexString([IO.File]::ReadAllBytes($Path)) -cne [Convert]::ToHexString($Bytes)) {
        throw "测试文件内容改变 $Path。"
    }
}

function Write-Fixtures([string]$Root, [Collections.IDictionary]$Fixtures) {
    foreach ($relative in $Fixtures.Keys) { Write-Fixture (Join-Path $Root $relative) $Fixtures[$relative] }
}

function Assert-Fixtures([string]$Root, [Collections.IDictionary]$Fixtures) {
    foreach ($relative in $Fixtures.Keys) { Assert-Fixture (Join-Path $Root $relative) $Fixtures[$relative] }
}

function Get-StorageReport([string]$Path) {
    $result = Invoke-IsolatedProcess $Path '--verify-install-storage' -TimeoutSeconds 30 -CaptureOutput
    if ($result.ExitCode -ne 0) { throw "验证模式退出码 $($result.ExitCode)：$($result.Stderr.Trim())" }
    return ($result.Stdout | ConvertFrom-Json -AsHashtable -ErrorAction Stop)
}

# 候选 helper 返回有效数据根 appData、WebView2 根 webview 和顶层运行目录。
# v1.0.52 的 helper 只返回 mode、bin、config、mihomo。
function Assert-StoragePaths(
    [Collections.IDictionary]$Report, [string]$Mode, [string]$Runtime, [string]$AppData, [string]$WebView
) {
    if ($Report['mode'] -cne $Mode) { throw "验证模式应为 $Mode，实际为 $($Report['mode'])。" }
    $expectedPaths = @{
        bin = Join-Path $Runtime 'bin'
        config = Join-Path $Runtime 'config'
        mihomo = Join-Path $Runtime 'mihomo'
    }
    if ($AppData) {
        $expectedPaths.appData = $AppData
        $expectedPaths.webview = $WebView
    }
    foreach ($name in $expectedPaths.Keys) {
        $reported = $Report[$name]
        $expected = $expectedPaths[$name]
        if ($reported -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($reported) -or
            [IO.Path]::GetFullPath($reported) -ine $expected) {
            throw "$name 路径错误，预期 $expected，实际 $reported。"
        }
    }
}

function Assert-InstalledStorage([string]$Directory) {
    $profile = Join-Path $Directory 'profile'
    $report = Get-StorageReport (Join-Path $Directory 'satelite-proxy.exe')
    Assert-StoragePaths $report 'installed' $Directory $profile (Join-Path $profile 'webview')
    foreach ($name in 'bin', 'config', 'mihomo', 'profile') {
        if (-not (Test-Path -LiteralPath (Join-Path $Directory $name) -PathType Container)) {
            throw "安装目录缺少 $name。"
        }
    }
    foreach ($name in 'bin', 'config', 'mihomo') {
        if (Test-Path -LiteralPath (Join-Path $profile $name)) { throw "profile 中出现了运行目录 $name。" }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $profile '.satelite-storage-owner') -PathType Leaf)) {
        throw 'profile 缺少所有权标记。'
    }
}

function Get-FixtureState([string]$Root, [string[]]$RelativePaths) {
    $state = @{}
    foreach ($relative in $RelativePaths) {
        $file = Get-Item -LiteralPath (Join-Path $Root $relative) -Force
        $state[$relative] = @{ Hash = Get-Sha256 $file.FullName; LastWrite = $file.LastWriteTimeUtc }
    }
    return $state
}

function Assert-FixtureState([string]$Root, [hashtable]$State, [switch]$CheckLastWrite) {
    foreach ($relative in $State.Keys) {
        $file = Get-Item -LiteralPath (Join-Path $Root $relative) -Force
        if ((Get-Sha256 $file.FullName) -ne $State[$relative].Hash -or
            ($CheckLastWrite -and $file.LastWriteTimeUtc -ne $State[$relative].LastWrite)) {
            throw "已发布文件发生改变 $($file.FullName)。"
        }
    }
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

$install = $null
$stage = '创建隔离目录'
$testError = $null
New-Item -ItemType Directory -Path $scratch | Out-Null
try {
    [void][IO.Directory]::CreateDirectory($processTemp)
    foreach ($case in $upgradeCases) {
        $tag = $case.Tag
        $stage = "$tag 安装及准备旧版数据"
        $dataPaths = New-TestDataPaths $tag
        $install = Join-Path $scratch "Satelite 正式安装 $tag"
        $exe = Join-Path $install 'satelite-proxy.exe'
        $profile = Join-Path $install 'profile'
        $profileWebView = Join-Path $profile 'webview'
        $legacyAsset = "Satelite_$($tag.Substring(1))_x64-setup.exe"
        $legacyInstaller = Join-Path $scratch $legacyAsset

        & gh release download $tag --repo chenzai666/satelite-proxy --pattern $legacyAsset --output $legacyInstaller
        if ($LASTEXITCODE -ne 0) { throw "下载 NSIS 安装包失败，gh 退出码 $LASTEXITCODE。" }
        if ((Get-Sha256 $legacyInstaller) -ne $case.Hash) { throw '旧版 NSIS 安装包 SHA-256 不匹配。' }

        # /D= 必须放在 NSIS 参数末尾，带空格的完整路径保持原样。
        Invoke-IsolatedProcess $legacyInstaller "/S /NS /D=$install"
        if (-not (Test-Path -LiteralPath (Join-Path $install 'uninstall.exe') -PathType Leaf)) {
            throw '指定安装路径缺少 NSIS 卸载器。'
        }
        $oldExeHash = Get-Sha256 $exe
        Write-Fixtures $dataPaths.AppData $runtimeFixtures
        Write-Fixtures $dataPaths.AppData $profileFixtures
        Write-Fixtures $dataPaths.WebView $webviewFixtures

        $expectedRuntime = $runtimeFixtures
        $legacyMount = $null
        $runtimeFiles = $runtimeMarkers + @($runtimeFixtures.Keys)
        if ($case.HasRuntimeMount) {
            $stage = "$tag 启用 v1 运行目录"
            # 由旧版 helper 创建真实的私有目录和 v1 所有权标记。
            Assert-StoragePaths (Get-StorageReport $exe) 'installed' $install
            $recordPath = Join-Path $install '.satelite-runtime-storage/record.json'
            $record = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json -AsHashtable
            if ($record['version'] -ne 1 -or $record['source'] -ine $dataPaths.AppData) {
                throw '旧版未建立关联到隔离 AppData 的 v1 迁移记录。'
            }
            Assert-Fixtures $install $runtimeFixtures
            $older = [DateTime]::UtcNow.AddDays(-10)
            foreach ($relative in $runtimeFixtures.Keys) {
                [IO.File]::SetLastWriteTimeUtc((Join-Path $dataPaths.AppData $relative), $older)
            }
            $expectedRuntime = $activeRuntimeFixtures
            Write-Fixtures $install $expectedRuntime
            $legacyMount = Get-FixtureState $install $runtimeFiles
        }
        if (Test-Path -LiteralPath $profile) { throw '升级前安装目录已存在 profile。' }
        $roamingState = Get-FixtureState $dataPaths.AppData (@($runtimeFixtures.Keys) + @($profileFixtures.Keys))
        $webviewState = Get-FixtureState $dataPaths.WebView @($webviewFixtures.Keys)

        $stage = "$tag 覆盖升级及首次迁移"
        $updateArguments = "/S /UPDATE /NS /D=$install"
        Invoke-IsolatedProcess $candidate.FullName $updateArguments
        $candidateExeHash = Get-Sha256 $exe
        if ($candidateExeHash -eq $oldExeHash) { throw '覆盖安装未替换旧版程序。' }
        if ($legacyMount) { Assert-FixtureState $install $legacyMount }
        Assert-InstalledStorage $install
        if ($legacyMount) { Assert-FixtureState $install $legacyMount -CheckLastWrite }
        Assert-Fixtures $install $expectedRuntime
        Assert-Fixtures $profile $profileFixtures
        Assert-Fixtures $profileWebView $webviewFixtures
        Assert-FixtureState $dataPaths.AppData $roamingState -CheckLastWrite
        Assert-FixtureState $dataPaths.WebView $webviewState -CheckLastWrite

        $stage = "$tag 重启及再次覆盖"
        # 模拟升级后保存应用设置和 WebView2 状态，验证后续启动保留修改。
        Write-Fixture (Join-Path $profile 'data/store.json') (
            [Text.Encoding]::UTF8.GetBytes('{"subscriptions":[],"nodes":[],"settings":{"mixed_port":42081}}')
        )
        Write-Fixture (Join-Path $profileWebView 'EBWebView/Local State') (
            [Text.Encoding]::UTF8.GetBytes('{"ci":"升级后保存的 WebView2 状态"}')
        )
        $installedFiles = $runtimeFiles + @('profile/.satelite-storage-owner')
        $installedFiles += @($profileFixtures.Keys | ForEach-Object { "profile/$_" })
        $installedFiles += @($webviewFixtures.Keys | ForEach-Object { "profile/webview/$_" })
        $migratedState = Get-FixtureState $install $installedFiles
        Assert-InstalledStorage $install
        Assert-FixtureState $install $migratedState -CheckLastWrite

        # 改变已退出程序的摘要，确认第二次安装确实替换了程序。
        $stream = [IO.File]::Open($exe, 'Append', 'Write', 'None')
        try { $stream.WriteByte(0) } finally { $stream.Dispose() }
        Invoke-IsolatedProcess $candidate.FullName $updateArguments
        if ((Get-Sha256 $exe) -ne $candidateExeHash) { throw '再次覆盖未恢复候选程序的 SHA-256。' }
        Assert-FixtureState $install $migratedState
        Assert-InstalledStorage $install
        Assert-FixtureState $install $migratedState -CheckLastWrite
        Assert-FixtureState $dataPaths.AppData $roamingState -CheckLastWrite
        Assert-FixtureState $dataPaths.WebView $webviewState -CheckLastWrite

        Uninstall-TestApp $install
        $install = $null
        Write-Host "$tag 升级、运行目录保护、profile 迁移及覆盖保留通过。"
    }

    $stage = '全新安装'
    $dataPaths = New-TestDataPaths 'fresh'
    $install = Join-Path $scratch 'Satelite 全新安装'
    Invoke-IsolatedProcess $candidate.FullName "/S /NS /D=$install"
    # Tauri 通过 Windows Known Folder 解析用户目录。无论它使用哪一组，
    # 场景都必须从空白状态冷启动，且只在安装目录创建持久资料。
    $legacyRoots = @(
        $dataPaths.AppData
        $dataPaths.WebView
        (Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'com.satelite.proxy')
        (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'com.satelite.proxy')
    ) | Select-Object -Unique
    foreach ($root in $legacyRoots) {
        if (Test-Path -LiteralPath $root) { throw "冷启动夹具发现已存在的用户目录：$root。" }
    }
    $startupProfile = Join-Path $install 'profile'
    Invoke-IsolatedProcess (Join-Path $install 'satelite-proxy.exe') '' -TimeoutSeconds 45 -StartupProfile $startupProfile
    foreach ($root in $legacyRoots) {
        if (Test-Path -LiteralPath $root) { throw "全新安装写入了旧版 AppData 路径：$root。" }
    }
    Write-Host '真实界面冷启动已在安装目录创建设置、日志和 WebView2 用户资料。'

    $stage = '便携模式'
    $portableExe = Join-Path $portableInstall 'satelite-proxy.exe'
    [void][IO.Directory]::CreateDirectory($portableInstall)
    Copy-Item -LiteralPath (Join-Path $install 'satelite-proxy.exe') -Destination $portableExe
    [IO.File]::WriteAllBytes((Join-Path $portableInstall 'portable.flag'), [byte[]]::new(0))
    Assert-StoragePaths (Get-StorageReport $portableExe) 'portable' $portableInstall $portableInstall (
        Join-Path $portableInstall 'webview'
    )
    if (@(Get-ChildItem -LiteralPath $portableInstall -Force).Count -ne 2) { throw '便携版触发了安装版迁移。' }
    Uninstall-TestApp $install
    $install = $null

    $stage = '外部配置冲突'
    $dataPaths = New-TestDataPaths 'foreign'
    $install = Join-Path $scratch 'Satelite 冲突安装'
    Write-Fixtures $dataPaths.AppData $runtimeFixtures
    Write-Fixtures $dataPaths.AppData $profileFixtures
    Invoke-IsolatedProcess $candidate.FullName "/S /NS /D=$install"
    $foreignConfig = Join-Path $install 'config/custom-test.json'
    $foreignBytes = [Text.Encoding]::UTF8.GetBytes('{"ci":"外部配置"}')
    Write-Fixture $foreignConfig $foreignBytes
    $failure = Invoke-IsolatedProcess (Join-Path $install 'satelite-proxy.exe') '--verify-install-storage' -TimeoutSeconds 30 -CaptureOutput
    if ($failure.ExitCode -ne 1 -or [string]::IsNullOrWhiteSpace($failure.Stderr) -or $failure.Stdout.Trim()) {
        throw "外部 config 冲突应以退出码 1 和 stderr 报错，实际为 $($failure.ExitCode)：$($failure.Stderr.Trim())"
    }
    if (@(Get-ChildItem -LiteralPath (Split-Path -LiteralPath $foreignConfig) -Force).Count -ne 1) {
        throw '冲突验证改变了外部 config 目录中的条目。'
    }
    Assert-Fixture $foreignConfig $foreignBytes
    Assert-Fixtures $dataPaths.AppData $runtimeFixtures
    Assert-Fixtures $dataPaths.AppData $profileFixtures
} catch {
    $testError = $_
} finally {
    $cleanupErrors = @()
    if ($install) {
        try { Uninstall-TestApp $install } catch { $cleanupErrors += $_ }
    }
    try { Remove-TestScratch } catch { $cleanupErrors += $_ }
    foreach ($cleanupError in $cleanupErrors) { Write-Warning $cleanupError.Exception.Message }
    if ($testError) { throw "${stage}：$($testError.Exception.Message)" }
    if ($cleanupErrors.Count) { throw $cleanupErrors[0] }
}

Write-Host '全新安装、便携路径与外部配置冲突保护通过。'
