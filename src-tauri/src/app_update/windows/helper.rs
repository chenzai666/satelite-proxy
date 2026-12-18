use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};

pub(super) fn command(script: &str) -> Result<Command, String> {
    let system_root = std::env::var_os("SystemRoot").ok_or("无法定位 Windows PowerShell")?;
    let dir = PathBuf::from(system_root).join("System32/WindowsPowerShell/v1.0");
    check_dir(&dir)?;
    let executable = dir.join("powershell.exe");
    if !safe_item(&executable, false)? {
        return Err("无法定位 Windows PowerShell".into());
    }
    // PowerShell 5.1 needs UTF-16LE for -EncodedCommand. Paths go through the
    // Unicode environment block, never through command-line/script quoting.
    let encoded = STANDARD.encode(
        script
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect::<Vec<_>>(),
    );
    let mut command = Command::new(executable);
    command
        .current_dir(dir)
        // A launcher running PowerShell 7 can otherwise supply its module path
        // to the system Windows PowerShell process.
        .env_remove("PSModulePath")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-WindowStyle",
            "Hidden",
            "-EncodedCommand",
        ])
        .arg(encoded)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        // CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP, matching Flutter's helper.
        .creation_flags(0x0800_0000 | 0x0000_0200);
    Ok(command)
}

// Keep the functions separate so Windows CI can run the exact transaction
// functions with a mock installer/relaunch and disposable files.
macro_rules! functions {
    () => { r#"
$ErrorActionPreference = 'Stop'
function Test-SafeItem($Path, [bool]$Directory) {
  try { $attributes = [IO.File]::GetAttributes($Path) }
  catch [IO.FileNotFoundException] { return $false }
  catch [IO.DirectoryNotFoundException] { return $false }
  if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (([bool]($attributes -band [IO.FileAttributes]::Directory)) -ne $Directory)) {
    throw "Unexpected file type or reparse point: $Path"
  }
  return $true
}

function Test-SafeDirectory($Path, $Created = $null) {
  $full = [IO.Path]::GetFullPath($Path)
  $root = [IO.Path]::GetPathRoot($full)
  if (-not (Test-SafeItem $root $true)) { throw 'Volume root is unavailable' }
  $current = $root
  foreach ($part in $full.Substring($root.Length).Split([char[]]'\', [StringSplitOptions]::RemoveEmptyEntries)) {
    $current = [IO.Path]::Combine($current, $part)
    if (-not (Test-SafeItem $current $true)) {
      if ($null -eq $Created) { return $false }
      $null = [IO.Directory]::CreateDirectory($current)
      $Created.Add($current)
    }
  }
  return $true
}

function Assert-Digest($Stream, [string]$Expected) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $actual = [BitConverter]::ToString($sha.ComputeHash($Stream)).Replace('-', '') }
  finally { $sha.Dispose() }
  if ($actual -ine $Expected) { throw 'Staged file failed SHA-256 verification' }
}

function Open-VerifiedFile($Path, [string]$Expected) {
  if (-not (Test-SafeItem $Path $false)) { throw 'Staged file is missing' }
  $stream = [IO.File]::Open($Path, 'Open', 'Read', 'Read')
  try { Assert-Digest $stream $Expected }
  catch { $stream.Dispose(); throw }
  return $stream
}

function Start-UpdatedApp($AppExe, $InstallRoot) {
  if (-not (Test-SafeItem $AppExe $false)) { throw 'Updated executable is missing' }
  $info = New-Object Diagnostics.ProcessStartInfo
  $info.FileName = $AppExe
  $info.WorkingDirectory = $InstallRoot
  $info.UseShellExecute = $false
  $process = [Diagnostics.Process]::Start($info)
  try {
    if ($process.WaitForExit(2000) -and $process.ExitCode -ne 0) {
      throw "Updated application exited during startup ($($process.ExitCode))"
    }
  } finally { $process.Dispose() }
}

function Install-NsisUpdate($Workspace, $InstallRoot, $AppExe, $Digest) {
  $package = [IO.Path]::Combine($Workspace, 'package.exe')
  # Keep the verified installer open with no write/delete sharing through execution.
  $verified = Open-VerifiedFile $package $Digest
  try {
    # Tauri /UPDATE preserves the installation; NSIS /D= must be last and unquoted.
    $process = Start-Process -FilePath $package -ArgumentList ('/S /UPDATE /NS /D=' + $InstallRoot) `
      -WorkingDirectory $Workspace -PassThru -Wait -WindowStyle Hidden
    try {
      if ($process.ExitCode -ne 0) { throw "NSIS exited with code $($process.ExitCode)" }
    } finally { $process.Dispose() }
  } finally { $verified.Dispose() }
  Start-UpdatedApp $AppExe $InstallRoot
}

function Get-PortablePlan($Payload, $Workspace, $InstallRoot) {
  # The Rust ZIP reader supplies the exact allowlist and slot order. The
  # helper also guards its own path joins and rechecks every staged hash.
  $InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
  $prefix = $InstallRoot.TrimEnd('\') + '\'
  $slots = @{}
  $targets = @{}
  foreach ($entry in $Payload) {
    $relative = [string]$entry.path
    if ($relative -cnotmatch '\A(?:[a-zA-Z0-9][a-zA-Z0-9._-]*/)*[a-zA-Z0-9][a-zA-Z0-9._-]*\z' -or
        ($relative -cne 'satelite-proxy.exe' -and -not $relative.StartsWith('resources/'))) {
      throw 'Invalid portable update destination'
    }
    $dest = [IO.Path]::GetFullPath([IO.Path]::Combine($InstallRoot, $relative.Replace('/', '\')))
    $slot = [int]$entry.slot
    if (-not $dest.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Portable update destination is outside its installation directory'
    }
    if ($slots.ContainsKey($slot) -or $targets.ContainsKey($dest) -or $slot -lt 0 -or $slot -ge 64) {
      throw 'Duplicate portable update destination or invalid payload slot'
    }
    $slots[$slot] = $true
    $targets[$dest] = $true
    $parent = [IO.Path]::GetDirectoryName($dest)
    if (Test-SafeDirectory $parent) { $null = Test-SafeItem $dest $false }
    $staged = [IO.Path]::Combine($Workspace, "payload-$slot")
    (Open-VerifiedFile $staged $entry.sha256).Dispose()
    $backup = [IO.Path]::Combine($Workspace, "backup-$slot")
    if (Test-SafeItem $backup $false) { throw 'Portable backup path already exists' }
    [pscustomobject]@{ Dest = $dest; Parent = $parent; Source = $staged; Backup = $backup; Saved = $false; Applied = $false }
  }
}

function Install-PortableUpdate($Plan, $AppExe, $InstallRoot) {
  $created = New-Object 'System.Collections.Generic.List[string]'
  try {
    # Back up the executable first and install it last to close the launch
    # path throughout the resource swap. Each rename stays on one volume.
    foreach ($item in $Plan) {
      $null = Test-SafeDirectory $item.Parent $created
      if (Test-SafeItem $item.Dest $false) {
        [IO.File]::Move($item.Dest, $item.Backup)
        $item.Saved = $true
      }
    }
    for ($i = $Plan.Count - 1; $i -ge 0; $i--) {
      $item = $Plan[$i]
      [IO.File]::Move($item.Source, $item.Dest)
      $item.Applied = $true
    }
    Start-UpdatedApp $AppExe $InstallRoot
  } catch {
    $applyError = $_.Exception.Message
    $rollback = @()
    for ($i = $Plan.Count - 1; $i -ge 0; $i--) {
      $item = $Plan[$i]
      if (-not ($item.Applied -or $item.Saved)) { continue }
      try {
        if (-not (Test-SafeDirectory $item.Parent)) { throw 'Backup restore parent is missing' }
        if ($item.Applied -and (Test-SafeItem $item.Dest $false)) { [IO.File]::Delete($item.Dest) }
        if ($item.Saved) { [IO.File]::Move($item.Backup, $item.Dest) }
      } catch { $rollback += "$($item.Backup) -> $($item.Dest): $($_.Exception.Message)" }
    }
    for ($i = $created.Count - 1; $i -ge 0; $i--) {
      try { [IO.Directory]::Delete($created[$i]) } catch { $rollback += $_.Exception.Message }
    }
    if ($rollback.Count -gt 0) { throw "$applyError; rollback incomplete: $($rollback -join '; ')" }
    throw
  }
}

function Remove-UpdateFile($Path) {
  try { if (Test-SafeItem $Path $false) { [IO.File]::Delete($Path) } } catch {}
}

function Assert-InstallerTargets($InstallRoot, $BundlePaths) {
  foreach ($relative in $BundlePaths) {
    $path = [IO.Path]::Combine($InstallRoot, $relative.Replace('/', '\'))
    if (Test-SafeDirectory ([IO.Path]::GetDirectoryName($path))) { $null = Test-SafeItem $path $false }
  }
  if (-not (Test-SafeItem ([IO.Path]::Combine($InstallRoot, 'uninstall.exe')) $false)) {
    throw 'NSIS uninstaller is missing'
  }
}
"# };
}

pub(super) const SCRIPT: &str = concat!(
    functions!(),
    r#"
$success = $false
$plan = @()
$safeWorkspace = $false
try {
  $workspace = [IO.Path]::GetFullPath($env:SATELITE_UPDATE_WORKSPACE)
  $install = [IO.Path]::GetFullPath($env:SATELITE_UPDATE_INSTALL)
  if (-not (Test-SafeDirectory $workspace) -or -not (Test-SafeDirectory $install)) {
    throw 'Update directory is missing'
  }
  $safeWorkspace = $true
  $appExe = [IO.Path]::Combine($install, 'satelite-proxy.exe')
  $portable = Test-SafeItem ([IO.Path]::Combine($install, 'portable.flag')) $false
  $manifest = ConvertFrom-Json -InputObject $env:SATELITE_UPDATE_PAYLOAD
  $payload = $manifest.files
  if ($portable) {
    if ([IO.Path]::GetDirectoryName($workspace) -ine $install -or $payload.Count -eq 0) {
      throw 'Invalid portable staging directory or payload'
    }
    $plan = @(Get-PortablePlan $payload $workspace $install)
    if ($plan[0].Dest -ine $appExe) { throw 'Portable executable is missing' }
  } else {
    if ($payload.Count -ne 0) { throw 'NSIS installation layout changed' }
    Assert-InstallerTargets $install $manifest.bundlePaths
  }

  $parent = [Diagnostics.Process]::GetProcessById([int]$env:SATELITE_UPDATE_PID)
  try {
    # Open the actual process handle before acknowledging readiness. This
    # prevents PID reuse and ensures the updater waits out normal app cleanup.
    $null = $parent.Handle
    if ($parent.MainModule.FileName -ine $appExe) { throw 'Unexpected update parent process' }
    [IO.File]::Open([IO.Path]::Combine($workspace, 'ready'), 'CreateNew').Dispose()
    if (-not $parent.WaitForExit(90000) -or $parent.ExitCode -ne 0) { throw 'Application did not exit cleanly' }
  } finally { $parent.Dispose() }

  if (-not (Test-SafeDirectory $workspace) -or -not (Test-SafeDirectory $install) -or
      -not (Test-SafeItem $appExe $false) -or
      (Test-SafeItem ([IO.Path]::Combine($install, 'portable.flag')) $false) -ne $portable) {
    throw 'Update paths changed after shutdown'
  }
  [IO.File]::Open($appExe, 'Open', 'ReadWrite', 'None').Dispose()
  if ($portable) {
    $plan = @(Get-PortablePlan $payload $workspace $install)
    Install-PortableUpdate $plan $appExe $install
  } else {
    Assert-InstallerTargets $install $manifest.bundlePaths
    Install-NsisUpdate $workspace $install $appExe $env:SATELITE_UPDATE_INSTALLER_HASH
  }
  $success = $true
} catch {
  if ($safeWorkspace -and (Test-SafeDirectory $workspace)) {
    try {
      $stream = [IO.File]::Open([IO.Path]::Combine($workspace, 'result.log'), 'CreateNew')
      $log = [IO.StreamWriter]::new($stream, [Text.Encoding]::UTF8)
      try { $log.WriteLine($_.Exception.Message) } finally { $log.Dispose() }
    } catch {}
  }
} finally {
  if ($safeWorkspace -and (Test-SafeDirectory $workspace)) {
    foreach ($item in $plan) {
      Remove-UpdateFile $item.Source
      if ($success) { Remove-UpdateFile $item.Backup }
    }
    Remove-UpdateFile ([IO.Path]::Combine($workspace, 'package.exe'))
    Remove-UpdateFile ([IO.Path]::Combine($workspace, 'ready'))
    if ($success) { try { [IO.Directory]::Delete($workspace) } catch {} }
  }
}
if (-not $success) { exit 1 }
"#
);

#[cfg(test)]
mod tests;
