[CmdletBinding()]
param([Parameter(Mandatory)][string]$WorkDir)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
$package = Join-Path $work 'package'
$preview = Join-Path $package 'Satelite-Flutter-Preview'
$out = Join-Path $work 'measurements'
$scratch = Join-Path $work 'installer-smoke'
$install = Join-Path $scratch 'Satelite Flutter Preview'
$build = Get-Content -LiteralPath "$package/build.json" -Raw | ConvertFrom-Json -AsHashtable
$version = $build['preview_version']
if ($version -cnotmatch '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$') {
    throw '安装打包缺少有效的 Flutter 版本。'
}
$asset = "Satelite_Flutter_${version}_Windows_x64_setup.exe"
$setup = Join-Path $package $asset
$uninstaller = Join-Path $install 'Uninstall.exe'
$makensis = Join-Path $env:LOCALAPPDATA 'tauri/NSIS/makensis.exe'
$registrationPath = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\SateliteFlutterPreview'
$registry = "HKCU:\$registrationPath"
$programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
$shortcut = Join-Path $programs 'Satelite Flutter Preview.lnk'
$report = [ordered]@{
    schema_version = 1
    version = $version
    architecture = 'x64'
    source_commit = $null
    installer_asset = $asset
    installer_sha256 = $null
    passed = $false
    install_exit_code = $null
    uninstall_exit_code = $null
    payload_files = @()
    running_guard = @()
    checks = [ordered]@{
        installed_payload_hashes = $false
        per_user_registration = $false
        start_menu_shortcut = $false
        running_install_refused = $false
        running_uninstall_refused = $false
        owned_files_removed = $false
        registration_and_shortcut_removed = $false
        preview_data_retained = $false
        unknown_files_retained = $false
        foreign_shortcut_retained = $false
        proxy_settings_unchanged = $false
    }
    error = $null
}

function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-ProxySnapshot {
    $internet = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $userEnvironment = Get-ItemProperty -LiteralPath 'HKCU:\Environment'
    [ordered]@{
        internet = $internet | Select-Object ProxyEnable, ProxyServer, ProxyOverride, AutoConfigURL
        environment = $userEnvironment | Select-Object HTTP_PROXY, HTTPS_PROXY, ALL_PROXY, NO_PROXY
    } | ConvertTo-Json -Compress
}

function Invoke-SmokeExecutable([string]$Path, [string]$Arguments) {
    # NSIS /D= and _?= consume the remaining command line, including spaces.
    $info = [Diagnostics.ProcessStartInfo]::new($Path)
    $info.Arguments = $Arguments
    $info.WorkingDirectory = $scratch
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    try {
        Write-Host "启动冒烟程序 PID=$($process.Id) start=$($process.StartTime.ToString('o')) path=$Path"
        if (-not $process.WaitForExit(120000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw "静默安装或卸载超时：$Path"
        }
        return $process.ExitCode
    } finally {
        $process.Dispose()
    }
}

function Assert-InstalledPayload([object[]]$Files, [string]$Substitute = '', [string]$SubstituteHash = '') {
    foreach ($file in $Files) {
        $expected = $file.sha256
        if ($file.path -ceq $Substitute) { $expected = $SubstituteHash }
        Assert-Sha256 (Join-Path $install $file.path) $expected
    }
}

function Assert-Registration {
    $values = Get-ItemProperty -LiteralPath $registry
    if ($values.InstallLocation -cne $install -or $values.DisplayVersion -cne $version -or
        $values.DisplayName -cne 'Satelite Flutter Preview' -or
        $values.UninstallString -cne ('"{0}"' -f $uninstaller) -or
        $values.QuietUninstallString -cne ('"{0}" /S' -f $uninstaller) -or
        (Test-Path -LiteralPath "HKLM:\$registrationPath")) {
        throw '卸载条目与当前用户的预览版安装不匹配。'
    }
}

function Assert-StartMenuShortcut {
    if (-not (Test-Path -LiteralPath $shortcut -PathType Leaf)) { throw '缺少开始菜单快捷方式。' }
    $shell = New-Object -ComObject WScript.Shell
    try {
        $link = $shell.CreateShortcut($shortcut)
        try {
            if ($link.TargetPath -ine "$install\satelite_flutter.exe" -or $link.WorkingDirectory -ine $install) {
                throw '开始菜单快捷方式指向了错误的程序或工作目录。'
            }
        } finally {
            $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($link)
        }
    } finally {
        $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
}

function Test-ShortcutConflict([string]$UninstallCopy, [object[]]$Files) {
    # The first uninstall has already removed our link. Reinstall into the same
    # scratch path with the retained fixtures, then replace the name with a link
    # that targets a Windows binary. The fixture is never opened.
    $code = Invoke-SmokeExecutable $setup "/S /D=$install"
    if ($code -ne 0) { throw "快捷方式冲突夹具安装失败：$code" }
    Assert-StartMenuShortcut
    $shell = New-Object -ComObject WScript.Shell
    try {
        $link = $shell.CreateShortcut($shortcut)
        try {
            $link.TargetPath = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
            $link.Save()
        } finally {
            $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($link)
        }
    } finally {
        $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
    $foreignHash = Get-Sha256 $shortcut
    try {
        $code = Invoke-SmokeExecutable $setup "/S /D=$install"
        if ($code -ne 3) { throw "安装器未拒绝覆盖同名外部快捷方式：$code" }
        Assert-Sha256 $shortcut $foreignHash
        Assert-InstalledPayload $Files
        Assert-Registration
        $code = Invoke-SmokeExecutable $UninstallCopy "/S _?=$install"
        if ($code -ne 0) { throw "存在同名外部快捷方式时卸载失败：$code" }
        Assert-Sha256 $shortcut $foreignHash
        if ((Test-Path -LiteralPath $registry) -or (Test-Path -LiteralPath $uninstaller)) {
            throw '同名外部快捷方式阻止了卸载清理。'
        }
    } finally {
        if ((Test-Path -LiteralPath $shortcut -PathType Leaf) -and (Get-Sha256 $shortcut) -ceq $foreignHash) {
            Remove-Item -LiteralPath $shortcut
        }
    }
}

function Test-RunningGuard([string]$RelativePath, [string]$UninstallCopy, [object[]]$Files) {
    $target = Join-Path $install $RelativePath
    $commandShell = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
    Copy-Item -LiteralPath $commandShell -Destination $target -Force
    $info = [Diagnostics.ProcessStartInfo]::new($target)
    $info.Arguments = '/d /q /k'
    $info.WorkingDirectory = $scratch
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $standIn = $null
    try {
        # A genuine mapped image occupies the installed path; no Satelite or
        # proxy executable is launched, and the shell runs no external command.
        $standIn = [Diagnostics.Process]::Start($info)
        Write-Host "启动占用替身 PID=$($standIn.Id) start=$($standIn.StartTime.ToString('o')) path=$target"
        $installCode = Invoke-SmokeExecutable $setup "/S /D=$install"
        $uninstallCode = Invoke-SmokeExecutable $UninstallCopy "/S _?=$install"
        if ($installCode -ne 3 -or $uninstallCode -ne 3 -or $standIn.HasExited) {
            throw "运行中文件保护失败：$RelativePath，安装 $installCode，卸载 $uninstallCode"
        }
        Assert-InstalledPayload $Files $RelativePath (Get-Sha256 $commandShell)
        Assert-Sha256 $uninstaller (Get-Sha256 $UninstallCopy)
        Assert-Registration
        Assert-StartMenuShortcut
        return [ordered]@{
            path = $RelativePath
            install_exit_code = $installCode
            uninstall_exit_code = $uninstallCode
        }
    } finally {
        if ($standIn) {
            try {
                if (-not $standIn.HasExited) {
                    try {
                        $standIn.StandardInput.WriteLine('exit')
                        $standIn.StandardInput.Close()
                    } finally {
                        if (-not $standIn.WaitForExit(5000)) { $standIn.Kill($true); $standIn.WaitForExit() }
                    }
                }
            } finally {
                $standIn.Dispose()
            }
        }
        Copy-Item -LiteralPath (Join-Path $preview $RelativePath) -Destination $target -Force
    }
}

try {
    foreach ($directory in @($work, $package, $preview, $out)) {
        $item = Get-Item -LiteralPath $directory -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "无效的安装器工作目录：$directory"
        }
    }
    if ((Test-Path -LiteralPath $scratch) -or (Test-Path -LiteralPath $registry) -or
        (Test-Path -LiteralPath "HKLM:\$registrationPath") -or (Test-Path -LiteralPath $shortcut)) {
        throw '冒烟测试要求全新的 runner 安装目录、卸载注册和快捷方式。'
    }
    $null = New-Item -ItemType Directory -Path $scratch
    # A reused package can carry the previous run's installer. Rebuild it for
    # this smoke run so the package and report always describe the same bytes.
    if (Test-Path -LiteralPath $setup) {
        $previousSetup = Get-Item -LiteralPath $setup -Force
        if ($previousSetup.PSIsContainer -or ($previousSetup.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "安装包目标不是普通文件：$setup"
        }
        Remove-Item -LiteralPath $setup
    }
    if ($build.flutter_exe -cne 'satelite_flutter.exe' -or
        $build.source_commit -cnotmatch '^[0-9a-f]{40}$') {
        throw '便携构建元数据无效。'
    }
    $report.source_commit = $build.source_commit
    Assert-Sha256 "$preview/satelite_flutter.exe" $build.flutter_exe_sha256
    Assert-Sha256 "$preview/satelite-proxy.exe" $build.backend_exe_sha256

    $items = @(Get-ChildItem -LiteralPath $preview -Force -Recurse)
    $files = @($items | Where-Object { -not $_.PSIsContainer } | Sort-Object FullName)
    $directories = @($items | Where-Object PSIsContainer |
        Sort-Object { $_.FullName.Length } -Descending)
    foreach ($item in $items) {
        $relative = [IO.Path]::GetRelativePath($preview, $item.FullName)
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $relative -match '^(preview-data|Uninstall\.exe|portable\.flag)(\\|$)' -or
            $relative -match '["$`\r\n]') {
            throw "不可打包的文件或目录：$relative"
        }
    }
    $icon = Join-Path $preview 'data/flutter_assets/lib/assets/satelite-tray.ico'
    $core = 'resources\bin\windows-amd64\sing-box.exe'
    foreach ($required in @($icon, "$preview/flutter_windows.dll", "$preview/data/app.so",
        "$preview/data/icudtl.dat", (Join-Path $preview $core))) {
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "安装负载缺少 $required" }
    }
    $report.payload_files = @(
        foreach ($file in $files) {
            [ordered]@{ path = [IO.Path]::GetRelativePath($preview, $file.FullName); sha256 = Get-Sha256 $file.FullName }
        }
    )

    # Generate all three lists from the verified payload. Uninstall performs
    # individual deletes and removes only empty directories.
    $include = Join-Path $scratch 'payload.nsh'
    $instructions = @(
        '!macro CheckPayload Prefix'
        '  Push "$INSTDIR"'
        '  Call ${Prefix}CheckDirectory'
        foreach ($directory in $directories) {
            '  Push "$INSTDIR\{0}"' -f [IO.Path]::GetRelativePath($preview, $directory.FullName)
            '  Call ${Prefix}CheckDirectory'
        }
        foreach ($file in $report.payload_files) {
            '  Push "$INSTDIR\{0}"' -f $file.path
            '  Call ${Prefix}CheckFile'
        }
        '!macroend'
        '!macro InstallPayload'
        $lastDirectory = $null
        foreach ($file in $files) {
            if ($file.DirectoryName -cne $lastDirectory) {
                $lastDirectory = $file.DirectoryName
                $relative = [IO.Path]::GetRelativePath($preview, $lastDirectory)
                if ($relative -ceq '.') { '  SetOutPath "$INSTDIR"' }
                else { '  SetOutPath "$INSTDIR\{0}"' -f $relative }
                '  IfErrors setup_failed'
            }
            '  File "{0}"' -f $file.FullName
            '  IfErrors setup_failed'
        }
        '!macroend'
        '!macro UninstallPayload'
        foreach ($file in $report.payload_files) {
            '  Delete "$INSTDIR\{0}"' -f $file.path
            '  IfErrors uninstall_failed'
        }
        foreach ($directory in $directories) {
            '  RMDir "$INSTDIR\{0}"' -f [IO.Path]::GetRelativePath($preview, $directory.FullName)
        }
        '  ClearErrors'
        '!macroend'
    )
    Set-Content -LiteralPath $include -Value $instructions -Encoding utf8BOM
    Invoke-Checked $makensis @('/V3', '/WX', '/INPUTCHARSET', 'UTF8',
        "/DPRODUCT_VERSION=$version", "/DSETUP_EXE=$setup", "/DPRODUCT_ICON=$icon",
        "/DPAYLOAD_INCLUDE=$include", "$PSScriptRoot/Preview-Installer.nsi")
    $report.installer_sha256 = Get-Sha256 $setup

    $proxyBefore = Get-ProxySnapshot
    $report.install_exit_code = Invoke-SmokeExecutable $setup "/S /D=$install"
    if ($report.install_exit_code -ne 0) { throw "静默安装失败：$($report.install_exit_code)" }
    Assert-InstalledPayload $report.payload_files
    $report.checks.installed_payload_hashes = $true
    Assert-Registration
    $report.checks.per_user_registration = $true
    Assert-StartMenuShortcut
    $report.checks.start_menu_shortcut = $true

    # Re-running the installer silently without /D= must remember the existing
    # custom InstallLocation via InstallDirRegKey instead of resetting to C:\Users\...
    $upgradeCode = Invoke-SmokeExecutable $setup "/S"
    if ($upgradeCode -ne 0) { throw "无 /D 参数的就地升级失败：$upgradeCode" }
    Assert-InstalledPayload $report.payload_files
    Assert-Registration
    Assert-StartMenuShortcut

    $uninstallCopy = Join-Path $scratch 'Smoke-Uninstall.exe'
    Copy-Item -LiteralPath $uninstaller -Destination $uninstallCopy
    foreach ($relative in @('satelite_flutter.exe', 'satelite-proxy.exe', $core)) {
        $report.running_guard += Test-RunningGuard $relative $uninstallCopy $report.payload_files
    }
    $report.checks.running_install_refused = $true
    $report.checks.running_uninstall_refused = $true
    Assert-InstalledPayload $report.payload_files

    $dataMarker = Join-Path $install 'preview-data/smoke-marker.txt'
    $unknown = @((Join-Path $install 'keep-extra.txt'), (Join-Path $install 'resources/keep-extra.txt'))
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $dataMarker)
    foreach ($marker in @($dataMarker) + $unknown) {
        Set-Content -LiteralPath $marker -Value 'Satelite Flutter 安装验收保留文件' -Encoding utf8NoBOM
    }
    $markerHash = Get-Sha256 $dataMarker
    $report.uninstall_exit_code = Invoke-SmokeExecutable $uninstallCopy "/S _?=$install"
    if ($report.uninstall_exit_code -ne 0) { throw "静默卸载失败：$($report.uninstall_exit_code)" }
    foreach ($removed in @($uninstaller) + @($report.payload_files | ForEach-Object { Join-Path $install $_.path })) {
        if (Test-Path -LiteralPath $removed) { throw "卸载遗留了安装文件：$removed" }
    }
    $report.checks.owned_files_removed = $true
    if ((Test-Path -LiteralPath $registry) -or (Test-Path -LiteralPath $shortcut)) {
        throw '卸载未清理注册项或快捷方式。'
    }
    $report.checks.registration_and_shortcut_removed = $true
    Assert-Sha256 $dataMarker $markerHash
    $report.checks.preview_data_retained = $true
    foreach ($marker in $unknown) { Assert-Sha256 $marker $markerHash }
    $report.checks.unknown_files_retained = $true
    Test-ShortcutConflict $uninstallCopy $report.payload_files
    $report.checks.foreign_shortcut_retained = $true
    if ((Get-ProxySnapshot) -cne $proxyBefore) { throw '安装器冒烟期间系统代理或用户代理环境变量发生变化。' }
    $report.checks.proxy_settings_unchanged = $true
    $report.passed = $true
} catch {
    $report.error = $_.Exception.Message
    throw
} finally {
    Write-JsonFile (Join-Path $out 'installer-smoke.json') $report
}
