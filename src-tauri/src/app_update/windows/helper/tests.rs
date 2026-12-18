use super::*;

// Tests run only in Windows CI. The script uses synthetic files and mocks both
// the installer and app launch. No binary payload is ever executed.
fn run_mock(body: &str) {
    let fixture = crate::app_update::tests::TempDir::new();
    let script = format!("{}\n{}", functions!(), body);
    let output = command(&script)
        .unwrap()
        .env("SATELITE_MOCK_ROOT", &fixture.0)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "mock updater exited with {}\n{}\n{}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn portable_helper_swaps_and_rolls_back_unicode_path_with_mock_relaunch() {
    run_mock(
        r#"
$root = $env:SATELITE_MOCK_ROOT
$install = [IO.Path]::GetFullPath([IO.Path]::Combine($root, "便携 [版本] O'Neil"))
$workspace = [IO.Path]::Combine($install, '.app-update-test')
$resources = [IO.Path]::Combine($install, 'resources')
$userData = [IO.Path]::Combine($install, 'data')
$appExe = [IO.Path]::Combine($install, 'satelite-proxy.exe')
$existing = [IO.Path]::Combine($resources, 'existing.dat')
$added = [IO.Path]::Combine($resources, 'new.dat')
$store = [IO.Path]::Combine($userData, 'store.json')
$flag = [IO.Path]::Combine($install, 'portable.flag')
$script:mockLaunchCount = 0
$script:failLaunch = $true

function Start-UpdatedApp($AppExe, $InstallRoot) {
  if ($InstallRoot -cne $install -or $AppExe -cne $script:appExe -or (Get-Location).Path -eq $InstallRoot) {
    throw 'Unicode path or working-directory argument changed'
  }
  if ([IO.File]::ReadAllText($AppExe) -ne 'new app' -or [IO.File]::ReadAllText($added) -ne 'added') {
    throw 'Application relaunch requested before payload was installed'
  }
  $script:mockLaunchCount++
  if ($script:failLaunch) { throw 'mock launch failure' }
}

try {
  $null = [IO.Directory]::CreateDirectory($workspace)
  $null = [IO.Directory]::CreateDirectory($resources)
  $null = [IO.Directory]::CreateDirectory($userData)
  [IO.File]::WriteAllText($appExe, 'old app')
  [IO.File]::WriteAllText($existing, 'old resource')
  [IO.File]::WriteAllText($store, 'user settings')
  [IO.File]::WriteAllText($flag, 'portable marker')

  $rejected = $false
  try { $null = Get-PortablePlan @(@{path='resources/../data/store.json';slot=3}) $workspace $install }
  catch { $rejected = $true }
  if (-not $rejected) { throw 'Traversal was accepted' }

  foreach ($attempt in 1..2) {
    $payload = @()
    $paths = @('satelite-proxy.exe', 'resources/existing.dat', 'resources/new.dat')
    $contents = @('new app', 'new resource', 'added')
    $digests = @(
      '3e251d279782d6b3aff8badc87bbb7c56ab11550d8441c03ae951d1c9d759274',
      'd36ef469389df47a6aea249768c09ae23f1b64850bdeadcf6cc6ce89a9d627a7',
      '279b8a60f444fa8b6275687ce7e44363d97f72f88e4a3285baf0d9ed812e4061'
    )
    for ($i = 0; $i -lt $paths.Count; $i++) {
      $file = [IO.Path]::Combine($workspace, "payload-$i")
      [IO.File]::WriteAllText($file, $contents[$i])
      $payload += @{path=$paths[$i];slot=$i;sha256=$digests[$i]}
    }
    $plan = @(Get-PortablePlan $payload $workspace ($install.Replace('\', '/')))
    if ($attempt -eq 1) {
      $failed = $false
      try { Install-PortableUpdate $plan $appExe $install }
      catch { $failed = $_.Exception.Message -eq 'mock launch failure' }
      if (-not $failed -or [IO.File]::ReadAllText($appExe) -ne 'old app' -or
          [IO.File]::ReadAllText($existing) -ne 'old resource' -or [IO.File]::Exists($added)) {
        throw 'Portable rollback did not restore the original files'
      }
      $script:failLaunch = $false
    } else {
      Install-PortableUpdate $plan $appExe $install
      if ([IO.File]::ReadAllText($existing) -ne 'new resource' -or $script:mockLaunchCount -ne 2) {
        throw 'Portable apply did not finish successfully'
      }
    }
    if ([IO.File]::ReadAllText($store) -ne 'user settings' -or
        [IO.File]::ReadAllText($flag) -ne 'portable marker') { throw 'Portable user data was changed' }
  }
} finally {
  foreach ($path in @($appExe, $existing, $added, $store, $flag)) { Remove-UpdateFile $path }
  foreach ($name in @('payload-0','payload-1','payload-2','backup-0','backup-1','backup-2')) {
    Remove-UpdateFile ([IO.Path]::Combine($workspace, $name))
  }
  foreach ($dir in @($workspace, $resources, $userData, $install)) {
    if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir) }
  }
}
"#,
    );
}

#[test]
fn nsis_helper_verifies_staging_and_relaunches_only_after_waited_success() {
    run_mock(
        r#"
$workspace = $env:SATELITE_MOCK_ROOT
$install = [IO.Path]::Combine($workspace, "安装 [测试] O'Neil")
$package = [IO.Path]::Combine($workspace, 'package.exe')
$appExe = [IO.Path]::Combine($install, 'satelite-proxy.exe')
$script:exitCode = 7
$script:installerCalls = 0
$script:launchCalls = 0

function Start-Process($FilePath, $ArgumentList, $WorkingDirectory, [switch]$PassThru, [switch]$Wait, $WindowStyle) {
  if ($FilePath -cne $package -or $WorkingDirectory -cne $workspace -or -not $PassThru -or -not $Wait -or
      $WindowStyle -ne 'Hidden' -or $ArgumentList -cne ('/S /UPDATE /NS /D=' + $install)) {
    throw 'Incorrect NSIS handoff'
  }
  $script:installerCalls++
  $mock = [pscustomobject]@{ExitCode = $script:exitCode}
  Add-Member -InputObject $mock -MemberType ScriptMethod -Name Dispose -Value {}
  return $mock
}

function Start-UpdatedApp($AppExe, $InstallRoot) {
  if ($AppExe -cne $script:appExe -or $InstallRoot -cne $install -or $script:exitCode -ne 0) {
    throw 'Unexpected application relaunch'
  }
  $script:launchCalls++
}

try {
  [IO.File]::WriteAllText($package, 'synthetic installer')
  $digest = '15244366c52c4aa0cdcfac9520b508b233a185a616b4bb289ef0b43e54663453'
  try { Install-NsisUpdate $workspace $install $appExe ('0' * 64) } catch {}
  if ($script:installerCalls -ne 0) { throw 'Unverified installer would have run' }
  try { Install-NsisUpdate $workspace $install $appExe $digest } catch {}
  if ($script:installerCalls -ne 1 -or $script:launchCalls -ne 0) { throw 'Failed installer would have relaunched the app' }
  $script:exitCode = 0
  Install-NsisUpdate $workspace $install $appExe $digest
  if ($script:installerCalls -ne 2 -or $script:launchCalls -ne 1) { throw 'Successful installer did not request relaunch' }
} finally { Remove-UpdateFile $package }
"#,
    );
}

#[test]
fn full_helper_rejects_an_unrelated_parent_before_signalling_ready() {
    let fixture = crate::app_update::tests::TempDir::new();
    let workspace = fixture.0.join("staging");
    let app = fixture.0.join(APP_EXE);
    fs::create_dir(&workspace).unwrap();
    fs::write(&app, b"existing app").unwrap();
    fs::write(fixture.0.join("uninstall.exe"), b"fixture").unwrap();
    let output = command(SCRIPT)
        .unwrap()
        .env("SATELITE_UPDATE_WORKSPACE", &workspace)
        .env("SATELITE_UPDATE_INSTALL", &fixture.0)
        .env("SATELITE_UPDATE_PID", std::process::id().to_string())
        .env("SATELITE_UPDATE_PAYLOAD", r#"{"files":[]}"#)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap();
    let ready = workspace.join("ready").exists();
    let log = workspace.join("result.log");
    let diagnostic = fs::read_to_string(&log);
    let _ = fs::remove_file(&log);
    let _ = fs::remove_dir(&workspace);
    assert_eq!(output.status.code(), Some(1));
    assert!(!ready);
    assert!(diagnostic
        .unwrap()
        .contains("Unexpected update parent process"));
    assert_eq!(fs::read(&app).unwrap(), b"existing app");
}
