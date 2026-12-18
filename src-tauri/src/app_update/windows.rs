mod helper;

use super::*;
use crate::core::CoreDownloadProgress;
use crate::services::http_body::{read_limited, read_limited_with_progress};
use reqwest::{redirect::Policy, Client};
use std::fs;
use std::os::windows::{fs::MetadataExt, process::CommandExt};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const LATEST: &str = "https://api.github.com/repos/chenzai666/satelite-proxy/releases/latest";
const REPARSE_POINT: u32 = 0x400;
static UPDATING: AtomicBool = AtomicBool::new(false);

struct UpdatePermit;

impl Drop for UpdatePermit {
    fn drop(&mut self) {
        UPDATING.store(false, Ordering::Release);
    }
}

fn client(proxy: Option<&str>) -> Result<Client, String> {
    let mut builder = Client::builder()
        .user_agent("SateliteProxy (stable app updater)")
        .https_only(true)
        .no_proxy()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(180))
        .redirect(Policy::custom(|attempt| {
            let url = attempt.url();
            let asset_redirect =
                attempt.previous().first().and_then(|url| url.host_str()) == Some("github.com");
            if asset_redirect
                && attempt.previous().len() < 5
                && url.scheme() == "https"
                && url.port().is_none()
                && &url[..url::Position::BeforeHost] == "https://"
                && matches!(
                    url.host_str(),
                    Some("release-assets.githubusercontent.com" | "objects.githubusercontent.com")
                )
            {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }));
    if let Some(proxy) = proxy {
        builder =
            builder.proxy(reqwest::Proxy::all(proxy).map_err(|_| "应用更新下载代理配置无效")?);
    }
    builder
        .build()
        .map_err(|_| "无法创建应用更新下载连接".into())
}

fn safe_item(path: &Path, directory: bool) -> Result<bool, String> {
    match fs::symlink_metadata(path) {
        Ok(meta)
            if meta.file_attributes() & REPARSE_POINT == 0
                && if directory {
                    meta.is_dir()
                } else {
                    meta.is_file()
                } =>
        {
            Ok(true)
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        _ => Err("更新路径包含重解析点或文件类型不符".into()),
    }
}

fn check_dir(dir: &Path) -> Result<(), String> {
    if !dir.is_absolute() {
        return Err("无法定位应用更新目录".into());
    }
    let ancestors: Vec<_> = dir.ancestors().collect();
    for path in ancestors.into_iter().rev() {
        if !safe_item(path, true)? {
            return Err("应用更新目录不存在".into());
        }
    }
    Ok(())
}

fn install_mode(dir: &Path) -> Result<Mode, String> {
    if safe_item(&dir.join(MARKER), false)? {
        Ok(Mode::Portable)
    } else if safe_item(&dir.join("uninstall.exe"), false)? {
        Ok(Mode::Installer)
    } else {
        Err("当前应用目录缺少便携标记或 NSIS 卸载程序".into())
    }
}

struct Workspace {
    path: PathBuf,
    handed_off: bool,
}

impl Workspace {
    fn create(base: &Path) -> Result<Self, String> {
        check_dir(base)?;
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "无法生成更新暂存目录")?
            .as_nanos();
        let path = base.join(format!(".app-update-{}-{now}", std::process::id()));
        fs::create_dir(&path).map_err(|_| "无法创建应用更新暂存目录")?;
        Ok(Self {
            path,
            handed_off: false,
        })
    }
}

impl Drop for Workspace {
    fn drop(&mut self) {
        if !self.handed_off && check_dir(&self.path).is_ok() {
            for name in ["package.exe", "ready", "result.log"]
                .into_iter()
                .map(str::to_owned)
                .chain((0..REQUIRED.len() + OPTIONAL.len()).map(|slot| format!("payload-{slot}")))
            {
                let path = self.path.join(name);
                if matches!(safe_item(&path, false), Ok(true)) {
                    let _ = fs::remove_file(path);
                }
            }
            let _ = fs::remove_dir(&self.path);
        }
    }
}

pub(crate) struct PreparedUpdate {
    workspace: Workspace,
    child: Option<Child>,
    permit: Option<UpdatePermit>,
}

impl PreparedUpdate {
    pub(crate) fn handoff(mut self) {
        crate::app_log::info(
            "app_update",
            format!("更新暂存目录：{}", self.workspace.path.display()),
        );
        self.workspace.handed_off = true;
        self.child.take();
        // Keep the permit until the app exits. Another click must never arm a second helper.
        std::mem::forget(self.permit.take());
    }
}

impl Drop for PreparedUpdate {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn stage_and_arm(
    permit: UpdatePermit,
    exe: PathBuf,
    app_data: PathBuf,
    mode: Mode,
    bytes: Vec<u8>,
    sha256: String,
) -> Result<PreparedUpdate, String> {
    let install = exe.parent().ok_or("无法定位应用安装目录")?;
    if install_mode(install)? != mode {
        return Err("应用安装类型已变化，请重新启动后更新".into());
    }
    // Portable staging shares the installation volume, so each payload move
    // and each backup restore is a same-volume rename.
    let workspace = Workspace::create(if mode == Mode::Portable {
        install
    } else {
        &app_data
    })?;
    let payload = if mode == Mode::Portable {
        extract_portable(&bytes, &workspace.path)?
    } else {
        use std::io::Write;
        if !bytes.starts_with(b"MZ") {
            return Err("正式版更新安装程序格式无效".into());
        }
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(workspace.path.join("package.exe"))
            .and_then(|mut file| file.write_all(&bytes))
            .map_err(|_| "无法写入已校验的更新安装程序")?;
        Vec::new()
    };
    drop(bytes);

    let mut prepared = PreparedUpdate {
        workspace,
        child: None,
        permit: Some(permit),
    };
    let child = helper::command(helper::SCRIPT)?
        .env("SATELITE_UPDATE_WORKSPACE", &prepared.workspace.path)
        .env("SATELITE_UPDATE_INSTALL", install)
        .env("SATELITE_UPDATE_PID", std::process::id().to_string())
        .env("SATELITE_UPDATE_INSTALLER_HASH", sha256)
        .env(
            "SATELITE_UPDATE_PAYLOAD",
            serde_json::json!({
                "files": payload,
                "bundlePaths": REQUIRED.iter().chain(OPTIONAL).collect::<Vec<_>>(),
            })
            .to_string(),
        )
        .spawn()
        .map_err(|_| "无法启动 Windows 更新助手")?;
    prepared.child = Some(child);
    let deadline = Instant::now() + Duration::from_secs(30);
    let ready = prepared.workspace.path.join("ready");
    loop {
        if prepared
            .child
            .as_mut()
            .unwrap()
            .try_wait()
            .map_err(|_| "无法检查更新助手状态")?
            .is_some()
        {
            return Err("Windows 更新助手准备失败，请检查安装目录和文件权限".into());
        }
        if safe_item(&ready, false)? {
            return Ok(prepared);
        }
        if Instant::now() >= deadline {
            return Err("Windows 更新助手准备超时".into());
        }
        std::thread::sleep(Duration::from_millis(75));
    }
}

pub(crate) async fn prepare(
    raw: &str,
    current: &str,
    app_data: &Path,
    proxy: Option<&str>,
    progress: impl Fn(CoreDownloadProgress),
) -> Result<PreparedUpdate, String> {
    let version = requested_version(raw, current)?;
    UPDATING
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Relaxed)
        .map_err(|_| "应用更新已在进行中")?;
    let permit = UpdatePermit;
    let exe = std::env::current_exe().map_err(|_| "无法定位正在运行的应用")?;
    let install = exe.parent().ok_or("无法定位应用安装目录")?;
    check_dir(install)?;
    if !exe
        .file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.eq_ignore_ascii_case(APP_EXE))
        || !safe_item(&exe, false)?
    {
        return Err("当前可执行文件与正式版布局不符".into());
    }
    let mode = install_mode(install)?;
    let emit = |stage, downloaded, total: Option<u64>| {
        progress(CoreDownloadProgress {
            kind: "app".into(),
            stage,
            downloaded,
            total,
            percent: total.map(|total| ((downloaded * 100 / total).min(100)) as u8),
            via_proxy: proxy.is_some(),
        })
    };

    emit("preparing", 0, None);
    let client = client(proxy)?;
    let metadata = client
        .get(LATEST)
        .header("Accept", "application/vnd.github+json")
        .header("Cache-Control", "no-cache")
        .send()
        .await
        .map_err(|_| "无法连接 GitHub 获取最新正式发布")?;
    if metadata.status() != reqwest::StatusCode::OK {
        return Err(format!(
            "获取最新正式发布失败（HTTP {}）",
            metadata.status().as_u16()
        ));
    }
    let metadata = read_limited(metadata, 1024 * 1024, "发布元数据超出限制".into())
        .await
        .map_err(|_| "无法读取 GitHub 正式发布元数据")?;
    let release = serde_json::from_slice(&metadata).map_err(|_| "GitHub 正式发布元数据无效")?;
    let package = select_package(release, version, mode)?;

    let response = client
        .get(&package.url)
        .send()
        .await
        .map_err(|_| "无法下载 GitHub 正式更新包")?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(format!(
            "下载正式更新包失败（HTTP {}）",
            response.status().as_u16()
        ));
    }
    let total = package.size as u64;
    let mut last_percent = None;
    let bytes = read_limited_with_progress(
        response,
        package.size,
        "更新包超出发布大小".into(),
        |downloaded, _| {
            let percent = downloaded * 100 / total;
            if last_percent != Some(percent) {
                last_percent = Some(percent);
                emit("downloading", downloaded, Some(total));
            }
        },
    )
    .await
    .map_err(|_| "更新包下载失败或超出发布大小")?;
    emit("verifying", bytes.len() as u64, Some(total));
    verify_package(&bytes, &package)?;
    if mode == Mode::Portable {
        emit("extracting", total, Some(total));
    }
    let app_data = app_data.to_path_buf();
    let prepared = tokio::task::spawn_blocking(move || {
        stage_and_arm(permit, exe, app_data, mode, bytes, package.sha256)
    })
    .await
    .map_err(|_| "准备更新助手失败")??;
    emit("installing", total, Some(total));
    Ok(prepared)
}
