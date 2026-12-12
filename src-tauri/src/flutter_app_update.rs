use crate::commands::current_download_proxy;
use crate::core::{preview_download_http_client, CoreDownloadProgress};
use crate::services::http_body::{read_limited, read_limited_with_progress};
use crate::state::AppState;
use serde::Serialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::Write;
use std::os::windows::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;

const RELEASES_DOWNLOAD_BASE: &str =
    "https://github.com/chenzai666/satelite-proxy/releases/download";
const FLUTTER_PREVIEW_TAG_PREFIX: &str = "flutter-preview-v";
const MAX_CHECKSUM_BYTES: usize = 64 * 1024;
const MAX_APP_PACKAGE_BYTES: usize = 256 * 1024 * 1024;
const MAX_PORTABLE_UNPACK_BYTES: u64 = 512 * 1024 * 1024;
// CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP: allocates a hidden console
// so Windows PowerShell 5.1 ConsoleHost initializes cleanly without flashing
// a window, while detaching from the parent process group. Do NOT combine
// with DETACHED_PROCESS (which overrides CREATE_NO_WINDOW and aborts PS 5.1).
const UPDATER_CREATION_FLAGS: u32 = 0x0800_0000 | 0x0000_0200;

fn powershell_executable() -> PathBuf {
    if let Some(root) = std::env::var_os("SystemRoot") {
        let candidate = PathBuf::from(root)
            .join("System32")
            .join("WindowsPowerShell")
            .join("v1.0")
            .join("powershell.exe");
        if candidate.is_file() {
            return candidate;
        }
    }
    PathBuf::from("powershell.exe")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum AppInstallMode {
    Installer,
    Portable,
}

impl AppInstallMode {
    fn as_str(self) -> &'static str {
        match self {
            Self::Installer => "installer",
            Self::Portable => "portable",
        }
    }
}

pub(crate) fn detect_install_mode(install_dir: &Path) -> AppInstallMode {
    if install_dir.join("Uninstall.exe").is_file() {
        AppInstallMode::Installer
    } else {
        AppInstallMode::Portable
    }
}

pub(crate) fn validate_preview_version(raw: &str) -> Result<String, String> {
    let trimmed = raw
        .trim()
        .strip_prefix('v')
        .or_else(|| raw.trim().strip_prefix('V'))
        .unwrap_or_else(|| raw.trim());
    if trimmed.is_empty() || trimmed.len() > 32 {
        return Err("应用版本号无效".into());
    }
    let parts: Vec<&str> = trimmed.split('.').collect();
    if !(3..=4).contains(&parts.len())
        || parts
            .iter()
            .any(|seg| seg.is_empty() || !seg.bytes().all(|b| b.is_ascii_digit()))
    {
        return Err("应用版本号格式无效".into());
    }
    Ok(trimmed.to_string())
}

pub(crate) fn asset_name_for(version: &str, mode: AppInstallMode) -> String {
    match mode {
        AppInstallMode::Installer => format!("Satelite_Flutter_{version}_Windows_x64_setup.exe"),
        AppInstallMode::Portable => format!("Satelite_Flutter_{version}_Windows_x64_portable.zip"),
    }
}

pub(crate) fn parse_sha256sums(body: &str, asset_name: &str) -> Result<String, String> {
    for line in body.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let mut parts = trimmed.splitn(2, char::is_whitespace);
        let Some(digest) = parts.next() else {
            continue;
        };
        let Some(rest) = parts.next() else {
            continue;
        };
        let filename = rest.trim().trim_start_matches('*');
        if filename == asset_name
            && digest.len() == 64
            && digest.bytes().all(|byte| byte.is_ascii_hexdigit())
        {
            return Ok(digest.to_ascii_lowercase());
        }
    }
    Err(format!(
        "未在 SHA256SUMS.txt 中找到 {asset_name} 的校验摘要"
    ))
}

pub(crate) fn verify_sha256(bytes: &[u8], expected_hex: &str) -> Result<String, String> {
    let actual = hex::encode(Sha256::digest(bytes));
    let expected = expected_hex.trim().to_ascii_lowercase();
    if actual != expected {
        return Err(format!(
            "安装包 SHA-256 校验失败（预期 {expected}，实际 {actual}）"
        ));
    }
    Ok(actual)
}

pub(crate) fn extract_portable_zip(archive_bytes: &[u8], staging_dir: &Path) -> Result<(), String> {
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(archive_bytes))
        .map_err(|error| format!("读取便携更新包失败：{error}"))?;
    if staging_dir.exists() {
        fs::remove_dir_all(staging_dir)
            .map_err(|error| format!("清理更新暂存目录失败：{error}"))?;
    }
    fs::create_dir_all(staging_dir).map_err(|error| format!("创建更新暂存目录失败：{error}"))?;

    let mut total_unpacked: u64 = 0;
    for index in 0..archive.len() {
        let mut entry = archive
            .by_index(index)
            .map_err(|error| format!("解析便携更新包条目失败：{error}"))?;
        let normalized = entry.name().replace('\\', "/");
        let Some(stripped) = normalized.strip_prefix("Satelite-Flutter-Preview/") else {
            continue;
        };
        let rel = stripped.trim_end_matches('/');
        if rel.is_empty() {
            continue;
        }
        let mut safe_rel = PathBuf::new();
        let mut first = true;
        for component in Path::new(rel).components() {
            match component {
                Component::Normal(part) => {
                    let text = part.to_string_lossy();
                    if text.contains(':') || (first && text.eq_ignore_ascii_case("preview-data")) {
                        return Err(format!("便携更新包包含非法路径：{rel}"));
                    }
                    first = false;
                    safe_rel.push(part);
                }
                _ => return Err(format!("便携更新包包含不安全路径：{rel}")),
            }
        }
        if safe_rel.as_os_str().is_empty() {
            continue;
        }
        let target = staging_dir.join(&safe_rel);
        if entry.is_dir() {
            fs::create_dir_all(&target).map_err(|error| format!("创建目录失败：{error}"))?;
            continue;
        }
        total_unpacked = total_unpacked
            .checked_add(entry.size())
            .filter(|sum| *sum <= MAX_PORTABLE_UNPACK_BYTES)
            .ok_or_else(|| "便携更新包解压体积超出安全限制".to_string())?;
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|error| format!("创建父目录失败：{error}"))?;
        }
        let mut out =
            File::create(&target).map_err(|error| format!("写入更新文件失败：{error}"))?;
        std::io::copy(&mut entry, &mut out)
            .map_err(|error| format!("写出更新文件失败：{error}"))?;
    }

    if !staging_dir.join("satelite_flutter.exe").is_file()
        || !staging_dir.join("satelite-proxy.exe").is_file()
    {
        return Err("便携更新包内容不完整，缺少核心可执行文件".into());
    }
    Ok(())
}

fn update_workspace(app_data_dir: &Path) -> Result<PathBuf, String> {
    let dir = app_data_dir.join(".app-update");
    fs::create_dir_all(&dir).map_err(|error| format!("无法准备更新暂存目录：{error}"))?;
    Ok(dir)
}

fn clean_update_workspace(update_dir: &Path) {
    let Ok(entries) = fs::read_dir(update_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            let _ = fs::remove_dir_all(path);
        } else {
            let _ = fs::remove_file(path);
        }
    }
}

pub(crate) async fn download_and_stage_update(
    state: &AppState,
    version_raw: &str,
    progress: impl Fn(CoreDownloadProgress) + Send + Sync + 'static,
) -> Result<Value, String> {
    let version = validate_preview_version(version_raw)?;
    let install_dir = state
        .resource_dir
        .as_deref()
        .ok_or_else(|| "无法定位程序安装目录".to_string())?;
    let mode = detect_install_mode(install_dir);
    let asset_name = asset_name_for(&version, mode);
    let proxy_url = current_download_proxy(state)?;
    let via_proxy = proxy_url.is_some();
    let progress = Arc::new(progress);

    progress(CoreDownloadProgress {
        kind: "app".into(),
        stage: "preparing",
        downloaded: 0,
        total: None,
        percent: None,
        via_proxy,
    });

    let tag = format!("{FLUTTER_PREVIEW_TAG_PREFIX}{version}");
    let client = preview_download_http_client(proxy_url.as_deref()).map_err(|e| e.to_string())?;

    let sums_url = format!("{RELEASES_DOWNLOAD_BASE}/{tag}/SHA256SUMS.txt");
    let sums_resp = client
        .get(&sums_url)
        .send()
        .await
        .map_err(|error| format!("获取安装包校验摘要失败：{error}"))?;
    if !sums_resp.status().is_success() {
        return Err(format!("获取校验摘要返回状态 {}", sums_resp.status()));
    }
    let sums_bytes = read_limited(
        sums_resp,
        MAX_CHECKSUM_BYTES,
        "SHA256SUMS.txt 超出预期大小".into(),
    )
    .await?;
    let sums_text = String::from_utf8(sums_bytes)
        .map_err(|_| "SHA256SUMS.txt 编码无效，无法解析".to_string())?;
    let expected_sha = parse_sha256sums(&sums_text, &asset_name)?;

    let asset_url = format!("{RELEASES_DOWNLOAD_BASE}/{tag}/{asset_name}");
    let asset_resp = client
        .get(&asset_url)
        .send()
        .await
        .map_err(|error| format!("下载更新包失败：{error}"))?;
    if !asset_resp.status().is_success() {
        return Err(format!("下载更新包返回状态 {}", asset_resp.status()));
    }

    let mut last_percent = None;
    let dl_progress = Arc::clone(&progress);
    let bytes = read_limited_with_progress(
        asset_resp,
        MAX_APP_PACKAGE_BYTES,
        "更新包超出 256 MB 限制".into(),
        move |downloaded, total| {
            let percent = total
                .filter(|len| *len > 0)
                .map(|len| ((downloaded.saturating_mul(100) / len).min(100)) as u8);
            if downloaded == 0 || percent != last_percent {
                last_percent = percent;
                dl_progress(CoreDownloadProgress {
                    kind: "app".into(),
                    stage: "downloading",
                    downloaded,
                    total,
                    percent,
                    via_proxy,
                });
            }
        },
    )
    .await?;

    if bytes.len() < 1024 {
        return Err("下载的更新包体积异常，可能已损坏".into());
    }

    let downloaded = bytes.len() as u64;
    progress(CoreDownloadProgress {
        kind: "app".into(),
        stage: "verifying",
        downloaded,
        total: Some(downloaded),
        percent: Some(100),
        via_proxy,
    });
    let verified_sha = verify_sha256(&bytes, &expected_sha)?;

    let update_dir = update_workspace(&state.app_data_dir)?;
    clean_update_workspace(&update_dir);

    match mode {
        AppInstallMode::Installer => {
            let installer_path = update_dir.join(&asset_name);
            let mut file = File::create(&installer_path)
                .map_err(|error| format!("写入更新安装器失败：{error}"))?;
            file.write_all(&bytes)
                .map_err(|error| format!("写入更新安装器失败：{error}"))?;
        }
        AppInstallMode::Portable => {
            progress(CoreDownloadProgress {
                kind: "app".into(),
                stage: "extracting",
                downloaded,
                total: Some(downloaded),
                percent: Some(100),
                via_proxy,
            });
            let staging_dir = update_dir.join(format!("staging-{version}"));
            tokio::task::spawn_blocking(move || extract_portable_zip(&bytes, &staging_dir))
                .await
                .map_err(|error| format!("解压便携更新包任务异常：{error}"))??;
        }
    }

    progress(CoreDownloadProgress {
        kind: "app".into(),
        stage: "done",
        downloaded,
        total: Some(downloaded),
        percent: Some(100),
        via_proxy,
    });

    Ok(json!({
        "version": version,
        "mode": mode,
        "asset_name": asset_name,
        "sha256": verified_sha,
    }))
}

pub(crate) fn build_updater_script() -> &'static str {
    r#"param(
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [Parameter(Mandatory = $true)][string]$StagedPath,
  [Parameter(Mandatory = $true)][ValidateSet('installer', 'portable')][string]$Mode,
  [Parameter(Mandatory = $true)][int]$BackendPid,
  [int]$UiPid = 0
)
$ErrorActionPreference = 'Stop'
$installRoot = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
$logDir = Join-Path $installRoot 'preview-data\logs'
$logPath = if (Test-Path -LiteralPath $logDir -PathType Container) {
  Join-Path $logDir 'app-update.log'
} else {
  Join-Path $env:TEMP 'satelite-flutter-update.log'
}
function Write-UpdateLog([string]$Message) {
  $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') $Message"
  try {
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 -ErrorAction Stop
  } catch {
    try {
      Add-Content -LiteralPath (Join-Path $env:TEMP 'satelite-flutter-update.log') -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
  }
}

$selfPath = $MyInvocation.MyCommand.Path
Write-UpdateLog "Updater started: Mode=$Mode InstallRoot=$installRoot StagedPath=$StagedPath BackendPid=$BackendPid UiPid=$UiPid"
try {
  $deadline = [DateTime]::UtcNow.AddSeconds(45)
  $targets = @()
  if ($UiPid -gt 0) { $targets += $UiPid }
  if ($BackendPid -gt 0) { $targets += $BackendPid }
  $exeCandidates = @(
    (Join-Path $installRoot 'satelite_flutter.exe'),
    (Join-Path $installRoot 'satelite-proxy.exe'),
    (Join-Path $installRoot 'Uninstall.exe'),
    (Join-Path $installRoot 'flutter_windows.dll'),
    (Join-Path $installRoot 'window_manager_plugin.dll'),
    (Join-Path $installRoot 'tray_manager_plugin.dll'),
    (Join-Path $installRoot 'screen_retriever_windows_plugin.dll'),
    (Join-Path $installRoot 'file_selector_windows_plugin.dll'),
    (Join-Path $installRoot 'resources\bin\windows-amd64\sing-box.exe'),
    (Join-Path $installRoot 'resources\bin\windows-amd64\xray.exe'),
    (Join-Path $installRoot 'resources\bin\windows-amd64\mihomo.exe')
  )
  while ([DateTime]::UtcNow -lt $deadline) {
    $alive = $false
    foreach ($pidVal in $targets) {
      if (Get-Process -Id $pidVal -ErrorAction SilentlyContinue) {
        $alive = $true
        break
      }
    }
    if (-not $alive) {
      $locked = $false
      foreach ($exePath in $exeCandidates) {
        if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) { continue }
        try {
          $stream = [System.IO.File]::Open($exePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
          $stream.Dispose()
        } catch {
          $locked = $true
          break
        }
      }
      if (-not $locked) {
        Start-Sleep -Milliseconds 300
        break
      }
    }
    Start-Sleep -Milliseconds 250
  }

  if ($Mode -eq 'installer') {
    $regPath = $null
    try {
      $regItem = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\SateliteFlutterPreview' -Name 'InstallLocation' -ErrorAction Stop
      if ($regItem.InstallLocation) {
        $regPath = [System.IO.Path]::GetFullPath($regItem.InstallLocation).TrimEnd('\')
      }
    } catch {}
    $argLine = if ($regPath -and $regPath -ieq $installRoot) { '/S' } else { "/S /D=$installRoot" }
    $exitCode = -1
    for ($attempt = 1; $attempt -le 3; $attempt++) {
      Write-UpdateLog "Running installer attempt ${attempt}: $StagedPath $argLine"
      $proc = Start-Process -FilePath $StagedPath -ArgumentList $argLine -WorkingDirectory $env:TEMP -Wait -PassThru
      $exitCode = $proc.ExitCode
      Write-UpdateLog "Installer attempt $attempt exited with code $exitCode"
      if ($exitCode -eq 0) { break }
      Start-Sleep -Seconds 2
    }
    if ($exitCode -eq 0) {
      Remove-Item -LiteralPath $StagedPath -Force -ErrorAction SilentlyContinue
    } else {
      throw "Installer failed with exit code $exitCode"
    }
  } else {
    $stagedRoot = [System.IO.Path]::GetFullPath($StagedPath).TrimEnd('\')
    $files = Get-ChildItem -LiteralPath $stagedRoot -Recurse -File
    foreach ($file in $files) {
      $rel = $file.FullName.Substring($stagedRoot.Length).TrimStart('\')
      if ($rel -match '^(?i)preview-data(\\|$)') { continue }
      $dest = Join-Path $installRoot $rel
      $destDir = Split-Path -Parent $dest
      if (-not (Test-Path -LiteralPath $destDir -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $destDir -Force
      }
      $copied = $false
      for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
          Copy-Item -LiteralPath $file.FullName -Destination $dest -Force
          $copied = $true
          break
        } catch {
          Start-Sleep -Milliseconds 700
        }
      }
      if (-not $copied) {
        Copy-Item -LiteralPath $file.FullName -Destination $dest -Force
      }
    }
    Remove-Item -LiteralPath $stagedRoot -Recurse -Force -ErrorAction SilentlyContinue
    Write-UpdateLog "Portable files applied cleanly"
  }

  $appExe = Join-Path $installRoot 'satelite_flutter.exe'
  if (Test-Path -LiteralPath $appExe -PathType Leaf) {
    Write-UpdateLog "Launching updated app: $appExe"
    Start-Process -FilePath $appExe -WorkingDirectory $installRoot
  }
} catch {
  Write-UpdateLog "Updater failed: $($_.Exception.Message)"
  exit 1
} finally {
  if ($selfPath -and (Test-Path -LiteralPath $selfPath -PathType Leaf)) {
    Remove-Item -LiteralPath $selfPath -Force -ErrorAction SilentlyContinue
  }
}
"#
}

pub(crate) fn apply_staged_update(
    state: &AppState,
    version_raw: &str,
    ui_pid: Option<u32>,
) -> Result<Value, String> {
    let version = validate_preview_version(version_raw)?;
    let install_dir = state
        .resource_dir
        .as_deref()
        .ok_or_else(|| "无法定位程序安装目录".to_string())?;
    let mode = detect_install_mode(install_dir);
    let update_dir = state.app_data_dir.join(".app-update");
    let staged_path = match mode {
        AppInstallMode::Installer => update_dir.join(asset_name_for(&version, mode)),
        AppInstallMode::Portable => update_dir.join(format!("staging-{version}")),
    };
    let valid = match mode {
        AppInstallMode::Installer => staged_path.is_file(),
        AppInstallMode::Portable => {
            staged_path.is_dir()
                && staged_path.join("satelite_flutter.exe").is_file()
                && staged_path.join("satelite-proxy.exe").is_file()
        }
    };
    if !valid {
        return Err("未找到已校验的更新包，请先重新下载".into());
    }

    let script_path = std::env::temp_dir().join(format!(
        "satelite-flutter-update-{}.ps1",
        std::process::id()
    ));
    let mut script_bytes = vec![0xEF, 0xBB, 0xBF];
    script_bytes.extend_from_slice(build_updater_script().as_bytes());
    fs::write(&script_path, script_bytes).map_err(|error| format!("写入更新脚本失败：{error}"))?;

    let child = Command::new(powershell_executable())
        .arg("-NoProfile")
        .arg("-NonInteractive")
        .arg("-ExecutionPolicy")
        .arg("Bypass")
        .arg("-WindowStyle")
        .arg("Hidden")
        .arg("-File")
        .arg(&script_path)
        .arg("-InstallDir")
        .arg(install_dir)
        .arg("-StagedPath")
        .arg(&staged_path)
        .arg("-Mode")
        .arg(mode.as_str())
        .arg("-BackendPid")
        .arg(std::process::id().to_string())
        .arg("-UiPid")
        .arg(ui_pid.unwrap_or(0).to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(UPDATER_CREATION_FLAGS)
        .spawn()
        .map_err(|error| format!("启动静默更新进程失败：{error}"))?;
    drop(child);

    Ok(json!({
        "launched": true,
        "mode": mode,
        "version": version,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn temp_dir(tag: &str) -> (PathBuf, Cleanup) {
        let dir = std::env::temp_dir().join(format!(
            "satelite-app-update-{tag}-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        let cleanup = Cleanup(dir.clone());
        (dir, cleanup)
    }

    fn zip_bytes(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut cursor = std::io::Cursor::new(Vec::new());
        {
            let mut writer = zip::ZipWriter::new(&mut cursor);
            let options = zip::write::SimpleFileOptions::default();
            for (name, body) in entries {
                writer.start_file(*name, options).unwrap();
                writer.write_all(body).unwrap();
            }
            writer.finish().unwrap();
        }
        cursor.into_inner()
    }

    #[test]
    fn validates_preview_version_strictly() {
        assert_eq!(validate_preview_version("0.3.6").unwrap(), "0.3.6");
        assert_eq!(validate_preview_version(" v0.3.6 ").unwrap(), "0.3.6");
        for bad in ["", "0.3", "../0.3.6", "0.3.6;calc", "0.3.6-beta"] {
            assert!(validate_preview_version(bad).is_err(), "{bad} should fail");
        }
    }

    #[test]
    fn parses_and_verifies_sha256sums() {
        let installer_bytes = b"installer-payload";
        let expected = hex::encode(Sha256::digest(installer_bytes));
        let portable_hash = "0".repeat(64);
        let sums = format!(
            "{expected}  Satelite_Flutter_0.3.6_Windows_x64_setup.exe\n{portable_hash} *Satelite_Flutter_0.3.6_Windows_x64_portable.zip\n"
        );
        assert_eq!(
            parse_sha256sums(&sums, "Satelite_Flutter_0.3.6_Windows_x64_setup.exe").unwrap(),
            expected
        );
        assert_eq!(
            parse_sha256sums(&sums, "Satelite_Flutter_0.3.6_Windows_x64_portable.zip").unwrap(),
            portable_hash
        );
        assert!(verify_sha256(installer_bytes, &expected).is_ok());
        assert!(verify_sha256(b"corrupted", &expected).is_err());
        assert!(parse_sha256sums(&sums, "missing.exe").is_err());
    }

    #[test]
    fn detects_installer_vs_portable_mode() {
        let (dir, _cleanup) = temp_dir("mode");
        assert_eq!(detect_install_mode(&dir), AppInstallMode::Portable);
        fs::write(dir.join("Uninstall.exe"), b"uninst").unwrap();
        assert_eq!(detect_install_mode(&dir), AppInstallMode::Installer);
    }

    #[test]
    fn extracts_portable_zip_and_rejects_traversal_or_preview_data() {
        let (staging, _cleanup) = temp_dir("extract");
        let valid = zip_bytes(&[
            ("build.json", b"{}"),
            ("Satelite-Flutter-Preview/satelite_flutter.exe", b"ui"),
            ("Satelite-Flutter-Preview/satelite-proxy.exe", b"core"),
            ("Satelite-Flutter-Preview/data/icudtl.dat", b"icu"),
        ]);
        extract_portable_zip(&valid, &staging).unwrap();
        assert!(staging.join("satelite_flutter.exe").is_file());
        assert!(staging.join("satelite-proxy.exe").is_file());
        assert!(staging.join("data").join("icudtl.dat").is_file());
        assert!(!staging.join("build.json").exists());

        let traversal = zip_bytes(&[
            ("Satelite-Flutter-Preview/satelite_flutter.exe", b"ui"),
            ("Satelite-Flutter-Preview/satelite-proxy.exe", b"core"),
            ("Satelite-Flutter-Preview/../evil.txt", b"no"),
        ]);
        assert!(extract_portable_zip(&traversal, &staging).is_err());

        let data_overwrite = zip_bytes(&[
            ("Satelite-Flutter-Preview/satelite_flutter.exe", b"ui"),
            ("Satelite-Flutter-Preview/satelite-proxy.exe", b"core"),
            ("Satelite-Flutter-Preview/preview-data/store.json", b"no"),
        ]);
        assert!(extract_portable_zip(&data_overwrite, &staging).is_err());
    }

    #[test]
    fn updater_script_uses_parameters_silent_mode_and_preserves_data() {
        let script = build_updater_script();
        assert!(script.contains("param("));
        assert!(script.contains("'/S'"));
        assert!(script.contains("preview-data"));
        assert!(script.contains("satelite_flutter.exe"));
        assert!(script.contains("app-update.log"));
    }

    #[test]
    fn spawns_hidden_powershell_script_successfully() {
        let (dir, _cleanup) = temp_dir("ps-spawn");
        let script_path = dir.join("probe.ps1");
        let out_path = dir.join("result.txt");
        let body = "\
param(
  [Parameter(Mandatory = $true)][string]$OutFile,
  [Parameter(Mandatory = $true)][string]$Payload
)
[IO.File]::WriteAllText($OutFile, $Payload, [Text.UTF8Encoding]::new($false))
";
        let mut bytes = vec![0xEF, 0xBB, 0xBF];
        bytes.extend_from_slice(body.as_bytes());
        fs::write(&script_path, bytes).unwrap();

        let status = Command::new(powershell_executable())
            .arg("-NoProfile")
            .arg("-NonInteractive")
            .arg("-ExecutionPolicy")
            .arg("Bypass")
            .arg("-WindowStyle")
            .arg("Hidden")
            .arg("-File")
            .arg(&script_path)
            .arg("-OutFile")
            .arg(&out_path)
            .arg("-Payload")
            .arg("ok-0.3.8")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(UPDATER_CREATION_FLAGS)
            .status()
            .expect("powershell.exe should spawn cleanly");
        assert!(status.success(), "powershell exited with {status}");
        assert_eq!(fs::read_to_string(&out_path).unwrap(), "ok-0.3.8");
    }
}
