[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$WorkDir,
    [switch]$DebugBackend,
    [string]$ReuseRunId
)

. "$PSScriptRoot/Common.ps1"
$work = Get-PreviewWorkDir $WorkDir
if (Test-Path -LiteralPath $work) { throw "工作目录已存在：$work" }
$repo = (Resolve-Path "$PSScriptRoot/../..").Path
$source = Join-Path $repo 'flutter_ui'
foreach ($relative in @('pubspec.yaml', 'lib/main.dart')) {
    if (-not (Test-Path -LiteralPath (Join-Path $source $relative) -PathType Leaf)) {
        throw "缺少 Flutter 源文件：flutter_ui/$relative"
    }
}
$versionLine = Select-String -LiteralPath "$source/pubspec.yaml" -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+[0-9]+\s*$'
if (-not $versionLine) { throw '无法解析 Flutter 预览版版本。' }
$previewVersion = $versionLine.Matches[0].Groups[1].Value
$null = New-Item -ItemType Directory -Path $work
$package = Join-Path $work 'package'
$measurements = Join-Path $work 'measurements'
$project = Join-Path $work 'flutter-project'
$null = New-Item -ItemType Directory -Path $package, $measurements, $project

$baseline = [ordered]@{
    repository = 'chenzai666/satelite-proxy'
    tag = 'v1.0.46'
    commit = 'cff1205225526f84d29cc87089e781dcc4ed07d3'
    asset_id = 742627140
    url = 'https://github.com/chenzai666/satelite-proxy/releases/download/v1.0.46/Satelite_1.0.46_x64_portable.zip'
    archive_sha256 = '1ed9ea94884a5d676fff3de69777b3ac5b360180229ea5fcacee324d63ea1cad'
    exe_sha256 = '4f11262c354997e5aa2a884ae9b82777e420ebddd78abd75041d04e20b6f82c3'
    core_sha256 = '4db8218dea131668ccd5e0b32e773e916a37be730e655b176e0d3a930276cbe7'
    core_version = '1.13.15'
}
$sdk = [ordered]@{
    version = '3.50.1'
    commit = 'ae9b586f34a8443573f82ef57c3bf914a908cbf7'
    sha256 = '33c1e3d4dd08f1136ddb9c7976cfd2b0ab20296f1565b78ba176a4cbb4e140eb'
    url = 'https://storage.googleapis.com/flutter_infra_release/releases/stable/windows/flutter_windows_3.50.1-stable.zip'
}
# 基线即经过校验的发布快照，同时为两边提供同一份内核、DLL 与规则集。
$archive = Join-Path $work 'baseline.zip'
Receive-Archive $baseline.url $archive $baseline.archive_sha256
Expand-Archive -LiteralPath $archive -DestinationPath $work
$legacy = Join-Path $work 'Satelite-Portable'
Assert-Sha256 "$legacy/satelite-proxy.exe" $baseline.exe_sha256
Assert-Sha256 "$legacy/resources/bin/windows-amd64/sing-box.exe" $baseline.core_sha256
if (-not (Test-Path -LiteralPath "$legacy/portable.flag" -PathType Leaf)) { throw '便携基线缺少标记。' }
Remove-Item -LiteralPath $archive

if ($ReuseRunId) {
    if ($ReuseRunId -notmatch '^\d+$' -or $DebugBackend) { throw '无效的预览复用参数。' }
    $run = Invoke-Checked gh @('api', "repos/$env:GITHUB_REPOSITORY/actions/runs/$ReuseRunId") |
        ConvertFrom-Json
    if ($run.head_repository.full_name -cne $env:GITHUB_REPOSITORY -or
        $run.head_branch -cne 'flutter-preview' -or $run.status -cne 'completed' -or
        $run.path -notin @('.github/workflows/flutter-preview.yml','.github/workflows/build-windows.yml') -or
        $run.head_sha -notmatch '^[0-9a-f]{40}$') {
        throw '仅可复用本仓库的 Flutter 预览构建。'
    }
    Invoke-Checked git @('fetch','--depth=1','origin',$run.head_sha)
    Invoke-Checked git @('diff','--quiet',$run.head_sha,'--','flutter_ui','src-tauri',
        'src','index.html','package.json','pnpm-lock.yaml','vite.config.ts')
    Invoke-Checked gh @('run','download',$ReuseRunId,'--repo',$env:GITHUB_REPOSITORY,
        '--name',"satelite-flutter-windows-x64-$($run.head_sha)",'--dir',$package)
    $build = Get-Content -LiteralPath "$package/build.json" -Raw | ConvertFrom-Json
    if ($build.source_commit -cne $run.head_sha -or
        $build.preview_version -cne $previewVersion -or
        $build.service_status_verified -ne $true -or
        $build.xray_compat_version -cne '26.12.22' -or
        $build.baseline.archive_sha256 -cne $baseline.archive_sha256 -or
        $build.flutter.sha256 -cne $sdk.sha256 -or $build.flutter_exe -cne 'satelite_flutter.exe') {
        throw '预览包来源或固定基线与本次测试不符。'
    }
    $preview = "$package/Satelite-Flutter-Preview"
    Assert-Sha256 "$preview/$($build.flutter_exe)" $build.flutter_exe_sha256
    Assert-Sha256 "$preview/satelite-proxy.exe" $build.backend_exe_sha256
    Copy-Item -LiteralPath "$package/build.json" -Destination "$measurements/build.json"
    Write-Host "复用任务 $ReuseRunId 的预览包（$($run.head_sha)）。"
    return
}

$sdkArchive = Join-Path $work 'flutter-sdk.zip'
Receive-Archive $sdk.url $sdkArchive $sdk.sha256
Invoke-Checked tar.exe @('-xf', $sdkArchive, '-C', $work)
Remove-Item -LiteralPath $sdkArchive
$flutterRoot = Join-Path $work 'flutter'
$flutter = Join-Path $flutterRoot 'bin/flutter.bat'
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$env:PUB_CACHE = Join-Path $work 'pub-cache'
$versionJson = Invoke-Checked $flutter @('--version','--machine')
$version = ($versionJson -join [Environment]::NewLine) | ConvertFrom-Json
if ($version.frameworkRevision -cne $sdk.commit -or $version.frameworkVersion -cne $sdk.version) {
    throw 'Flutter SDK 的版本或提交与固定值不符。'
}

Copy-Item -LiteralPath "$source/pubspec.yaml", "$source/lib", "$source/test" -Destination $project -Recurse
$trayAssets = Join-Path $project 'lib/assets/settings_tray'
foreach ($style in @('badge','mark','ghost','ghost2','buddy','danger','danger2','faceid','saturn','saturn-classic')) {
    foreach ($activity in @('on','off')) {
        $stem = "$style-$activity"
        $png = [IO.File]::ReadAllBytes((Join-Path $repo "src-tauri/icons/tray/$stem.png"))
        if ($png.Length -lt 33 -or [Convert]::ToHexString($png[0..7]) -cne '89504E470D0A1A0A') {
            throw "托盘资源格式不正确：$stem"
        }
        $width = [int]$png[18] * 256 + $png[19]
        $height = [int]$png[22] * 256 + $png[23]
        if ($png[16] -or $png[17] -or $png[20] -or $png[21] -or
            $width -lt 1 -or $width -gt 256 -or $height -lt 1 -or $height -gt 256) {
            throw "托盘资源尺寸不受支持：$stem"
        }
        $stream = [IO.MemoryStream]::new(22 + $png.Length)
        $writer = [IO.BinaryWriter]::new($stream)
        try {
            $writer.Write([uint16]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]1)
            $writer.Write([byte]($width % 256))
            $writer.Write([byte]($height % 256))
            $writer.Write([uint16]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]32)
            $writer.Write([uint32]$png.Length)
            $writer.Write([uint32]22)
            $writer.Write($png)
            [IO.File]::WriteAllBytes((Join-Path $trayAssets "$stem.ico"), $stream.ToArray())
        } finally { $writer.Dispose() }
    }
}
$hasLock = Test-Path -LiteralPath "$source/pubspec.lock" -PathType Leaf
if ($hasLock) { Copy-Item -LiteralPath "$source/pubspec.lock" -Destination $project }
$nameLine = Select-String -LiteralPath "$source/pubspec.yaml" -Pattern '^name:\s*([a-z][a-z0-9_]*)\s*$'
if (-not $nameLine) { throw '无法解析 Flutter 包名。' }
$projectName = $nameLine.Matches[0].Groups[1].Value

# 生成独立模板，仅将 windows/ runner 带入真实应用的临时副本。
$scaffold = Join-Path $work 'flutter-runner'
Invoke-Checked $flutter @('create','--no-pub','--platforms=windows','--project-name',$projectName,$scaffold)
Copy-Item -LiteralPath "$scaffold/windows" -Destination $project -Recurse
$runnerIcon = "$project/windows/runner/resources/app_icon.ico"
if (Test-Path -LiteralPath $runnerIcon -PathType Leaf) {
    Copy-Item -LiteralPath "$repo/src-tauri/icons/icon.ico" -Destination $runnerIcon -Force
}
$runnerMain = "$project/windows/runner/main.cpp"
if (-not (Test-Path -LiteralPath $runnerMain -PathType Leaf)) {
    throw "缺少 Flutter Windows runner 入口文件：$runnerMain"
}
$runnerSource = Get-Content -LiteralPath $runnerMain -Raw
$defaultGeometry = "  Win32Window::Point origin(10, 10);`r`n  Win32Window::Size size(1280, 720);"
$matchedGeometry = if ($runnerSource.Contains($defaultGeometry)) {
    $defaultGeometry
} else {
    $lfGeometry = "  Win32Window::Point origin(10, 10);`n  Win32Window::Size size(1280, 720);"
    if (-not $runnerSource.Contains($lfGeometry)) {
        throw "未在 $runnerMain 中找到默认窗口坐标定义，无法对齐居中启动。"
    }
    $lfGeometry
}
$centeredGeometry = @'
  constexpr int kInitWidth = 960;
  constexpr int kInitHeight = 720;
  int originX = 10;
  int originY = 10;
  RECT workArea{};
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &workArea, 0)) {
    int dpi = 96;
    if (HDC hdc = ::GetDC(nullptr)) {
      const int logPixels = ::GetDeviceCaps(hdc, LOGPIXELSX);
      if (logPixels > 0) dpi = logPixels;
      ::ReleaseDC(nullptr, hdc);
    }
    const int workLeft = ::MulDiv(workArea.left, 96, dpi);
    const int workTop = ::MulDiv(workArea.top, 96, dpi);
    const int workW = ::MulDiv(workArea.right - workArea.left, 96, dpi);
    const int workH = ::MulDiv(workArea.bottom - workArea.top, 96, dpi);
    originX = workLeft + (workW > kInitWidth ? (workW - kInitWidth) / 2 : 0);
    originY = workTop + (workH > kInitHeight ? (workH - kInitHeight) / 2 : 0);
  }
  Win32Window::Point origin(originX, originY);
  Win32Window::Size size(kInitWidth, kInitHeight);
'@
$patchedRunner = $runnerSource.Replace($matchedGeometry, $centeredGeometry)
if ($patchedRunner -ceq $runnerSource) {
    throw "替换 $runnerMain 默认居中窗口坐标失败。"
}
[IO.File]::WriteAllText($runnerMain, $patchedRunner, [Text.UTF8Encoding]::new($false))

$runnerWindow = "$project/windows/runner/flutter_window.cpp"
if (-not (Test-Path -LiteralPath $runnerWindow -PathType Leaf)) {
    throw "缺少 Flutter Windows runner 窗口实现：$runnerWindow"
}
$windowSource = Get-Content -LiteralPath $runnerWindow -Raw
$crlfShowHook = "  flutter_controller_->engine()->SetNextFrameCallback([&]() {`r`n    this->Show();`r`n  });"
$lfShowHook = "  flutter_controller_->engine()->SetNextFrameCallback([&]() {`n    this->Show();`n  });"
$matchedShowHook = if ($windowSource.Contains($crlfShowHook)) {
    $crlfShowHook
} elseif ($windowSource.Contains($lfShowHook)) {
    $lfShowHook
} else {
    throw "未在 $runnerWindow 中找到 SetNextFrameCallback Show 钩子。"
}
$hiddenStartHook = @'
  // Defer initial Show() to Dart (`window_manager`) after theme, layout, and
  // window placement settle, preventing startup theme/geometry flashes.
'@
$patchedWindow = $windowSource.Replace($matchedShowHook, $hiddenStartHook)
if ($patchedWindow -ceq $windowSource) {
    throw "移除 $runnerWindow 首帧自动 Show 钩子失败。"
}
[IO.File]::WriteAllText($runnerWindow, $patchedWindow, [Text.UTF8Encoding]::new($false))

$runnerWin32 = "$project/windows/runner/win32_window.cpp"
if (-not (Test-Path -LiteralPath $runnerWin32 -PathType Leaf)) {
    throw "缺少 Flutter Windows runner 基础窗口实现：$runnerWin32"
}
$win32Source = Get-Content -LiteralPath $runnerWin32 -Raw
$crlfSwitch = "  switch (message) {`r`n    case WM_DESTROY:"
$lfSwitch = "  switch (message) {`n    case WM_DESTROY:"
$matchedSwitch = if ($win32Source.Contains($crlfSwitch)) {
    $crlfSwitch
} elseif ($win32Source.Contains($lfSwitch)) {
    $lfSwitch
} else {
    throw "未在 $runnerWin32 中找到 MessageHandler switch 锚点。"
}
$eraseHandler = @'
  switch (message) {
    case WM_ERASEBKGND: {
      RECT rect;
      if (::GetClientRect(hwnd, &rect)) {
        HBRUSH brush = reinterpret_cast<HBRUSH>(::GetClassLongPtrW(hwnd, GCLP_HBRBACKGROUND));
        ::FillRect(reinterpret_cast<HDC>(wparam), &rect,
                   brush != nullptr ? brush : static_cast<HBRUSH>(::GetStockObject(BLACK_BRUSH)));
      }
      return 1;
    }
    case WM_DESTROY:
'@
$patchedWin32 = $win32Source.Replace($matchedSwitch, $eraseHandler.TrimEnd())
if ($patchedWin32 -ceq $win32Source) {
    throw "修补 $runnerWin32 WM_ERASEBKGND 处理失败。"
}
[IO.File]::WriteAllText($runnerWin32, $patchedWin32, [Text.UTF8Encoding]::new($false))

Push-Location $project
try {
    $pubArgs = @('pub','get')
    if ($hasLock) { $pubArgs += '--enforce-lockfile' }
    Invoke-Checked $flutter $pubArgs
    Invoke-Checked $flutter @('analyze','--no-pub','--no-fatal-infos')
    Invoke-Checked $flutter @('test','--no-pub','--reporter','expanded')
    Invoke-Checked $flutter @('build','windows','--release','--no-pub')
} finally {
    Pop-Location
}

$tauri = Join-Path $repo 'src-tauri'
$overlay = Join-Path $tauri 'tauri.singbox-windows.conf.json'
$env:TAURI_CONFIG = Get-Content -LiteralPath $overlay -Raw
$env:CARGO_TARGET_DIR = Join-Path $work 'cargo-target'
$conf = $env:TAURI_CONFIG | ConvertFrom-Json
foreach ($entry in $conf.bundle.resources) {
    $inputPath = Join-Path $legacy $entry
    $targetPath = Join-Path $tauri $entry
    $null = New-Item -ItemType Directory -Path (Split-Path $targetPath -Parent) -Force
    Copy-Item -LiteralPath $inputPath -Destination $targetPath -Recurse -Force
}

Push-Location $repo
try {
    Invoke-Checked pnpm @('install','--frozen-lockfile')
    Invoke-Checked pnpm @('build')
    $cargoArgs = @('build','--manifest-path',"$tauri/Cargo.toml",'--locked','--bin','satelite-proxy',
        '--features','flutter-preview,tauri/custom-protocol')
    Invoke-Checked cargo ($cargoArgs + '--release')
    Invoke-Checked cargo @('test','--manifest-path',"$tauri/Cargo.toml",'--locked','--lib','--release',
        '--features','flutter-preview,tauri/custom-protocol')
    Invoke-Checked cargo @('test','--manifest-path',"$tauri/Cargo.toml",'--locked','--lib','--release',
        '--features','flutter-preview,tauri/custom-protocol','services::service_route::live_tests::',
        '--','--ignored')
    $xrayResult = Invoke-Checked cargo @('test','--manifest-path',"$tauri/Cargo.toml",'--locked','--lib','--release',
        '--features','flutter-preview,tauri/custom-protocol',
        'services::xray_latency::live_protocol_tests::live_modern_xray_vless_reality_proxy_and_probe',
        '--','--ignored','--exact','--nocapture')
    $xrayResult | Write-Output
    if (-not ($xrayResult -match '^test result: ok\. 1 passed; 0 failed;')) {
        throw '新版 Xray 的正常代理和独立测速用例未执行。'
    }
    if ($DebugBackend) { Invoke-Checked cargo $cargoArgs }
} finally {
    Pop-Location
}

$release = "$project/build/windows/x64/runner/Release"
$preview = Join-Path $package 'Satelite-Flutter-Preview'
$null = New-Item -ItemType Directory -Path $preview
Get-ChildItem -LiteralPath $release | Copy-Item -Destination $preview -Recurse
$previewExe = "$preview/$projectName.exe"
foreach ($required in @($previewExe, "$preview/flutter_windows.dll", "$preview/data/app.so",
                         "$preview/data/icudtl.dat", "$preview/data/flutter_assets/lib/assets/satelite-tray.ico")) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "Flutter 产物缺少 $required" }
}
Copy-Item -LiteralPath "$env:CARGO_TARGET_DIR/release/satelite-proxy.exe", "$legacy/resources" -Destination $preview -Recurse
if ($DebugBackend) {
    $debug = Join-Path $package 'Rust-Debug-Backend'
    $null = New-Item -ItemType Directory -Path $debug
    Copy-Item -LiteralPath "$env:CARGO_TARGET_DIR/debug/satelite-proxy.exe", "$legacy/resources" -Destination $debug -Recurse
}

$build = [ordered]@{
    baseline = $baseline
    flutter = $sdk
    preview_version = $previewVersion
    service_status_verified = $true
    xray_compat_version = '26.12.22'
    source_commit = $env:GITHUB_SHA
    runner_image = $env:ImageOS
    runner_image_version = $env:ImageVersion
    rustc = (Invoke-Checked rustc @('--version'))
    flutter_exe = "$projectName.exe"
    flutter_exe_sha256 = (Get-FileHash -LiteralPath $previewExe).Hash.ToLowerInvariant()
    backend_exe_sha256 = (Get-FileHash -LiteralPath "$preview/satelite-proxy.exe").Hash.ToLowerInvariant()
    debug_backend_built = [bool]$DebugBackend
    used_committed_pub_lock = $hasLock
}
Write-JsonFile "$measurements/build.json" $build
Copy-Item -LiteralPath "$project/pubspec.lock" -Destination "$measurements/flutter-pubspec.lock"
Copy-Item -LiteralPath "$measurements/build.json" -Destination "$package/build.json"
