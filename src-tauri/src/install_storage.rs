//! Windows installations keep runtime directories and the private user profile
//! beside the executable. An upgrade only copies from the old profile.

use std::path::Path;

pub(crate) fn runtime_root(app_data: &Path) -> &Path {
    #[cfg(windows)]
    if let Some(mount) = windows::MOUNT.get() {
        if mount.profile == app_data {
            return &mount.install;
        }
    }
    app_data
}

#[cfg(windows)]
pub(crate) fn mounted_profile() -> Option<&'static Path> {
    windows::MOUNT.get().map(|mount| mount.profile.as_path())
}

pub(crate) fn rebase_rule_cache_paths(app_data: &Path, store: &mut crate::storage::AppStore) {
    #[cfg(windows)]
    if let Some(mount) = windows::MOUNT
        .get()
        .filter(|mount| mount.profile == app_data)
    {
        let old = mount.source.join("remote-rule-sets");
        let new = app_data.join("remote-rule-sets");
        for remote in store
            .rule_sets
            .iter_mut()
            .filter_map(|set| set.remote.as_mut())
        {
            let Some(path) = remote.local_path.as_deref().map(Path::new) else {
                continue;
            };
            if let Some(rebased) = windows::rebased_cache_path(path, &old, &new) {
                remote.local_path = Some(rebased.to_string_lossy().into_owned());
            }
        }
    }
    #[cfg(not(windows))]
    let _ = (app_data, store);
}

#[cfg(windows)]
#[path = "install_storage/acl.rs"]
mod acl;

#[cfg(windows)]
mod windows {
    use super::acl::{create_private_dir, retain_private_dir, verify_private_dir, OwnedHandle};
    use serde::{Deserialize, Serialize};
    use std::fs::{self, File, OpenOptions};
    use std::io::{self, Read, Write};
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
    use std::path::{Path, PathBuf};
    use std::sync::OnceLock;
    use windows::Win32::Storage::FileSystem::FILE_SHARE_READ;

    const LANES: [&str; 3] = ["bin", "config", "mihomo"];
    const PROFILE: &str = "profile";
    const PROFILE_DIRS: [&str; 4] = ["data", "logs", "subscriptions", "remote-rule-sets"];
    const CONTROL: &str = ".satelite-runtime-storage";
    const OWNER: &str = ".satelite-storage-owner";
    const REPARSE_POINT: u32 = 0x400;

    pub(super) struct Mount {
        pub(super) source: PathBuf,
        pub(super) install: PathBuf,
        pub(super) profile: PathBuf,
        _directory_handles: Vec<OwnedHandle>,
    }

    pub(super) static MOUNT: OnceLock<Mount> = OnceLock::new();

    #[derive(Serialize, Deserialize)]
    struct Record {
        version: u8,
        source: PathBuf,
        owner: String,
    }

    pub(crate) fn activate(
        app_data: &Path,
        legacy_webview: Option<&Path>,
    ) -> io::Result<&'static str> {
        let executable = std::env::current_exe()?;
        let install = executable
            .parent()
            .ok_or_else(|| invalid("找不到程序目录"))?;
        if crate::portable::is_portable() {
            return Ok("portable");
        }
        if !regular_file(&install.join("uninstall.exe"))? {
            return Ok("appdata");
        }

        let install = dunce::canonicalize(install)?;
        let source = canonicalize_source(app_data)?;
        if source == install {
            return Ok("installed");
        }
        if install.starts_with(&source) {
            return Err(invalid("安装目录不能位于旧 AppData 数据目录内部"));
        }
        let control = install.join(CONTROL);
        if !unlinked_dir(&control)? {
            match create_private_dir(&control) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::PermissionDenied | io::ErrorKind::Unsupported
                    ) =>
                {
                    crate::app_log::warn(
                        "storage",
                        format!("安装目录无法创建私有运行数据目录，继续使用 AppData：{error}"),
                    );
                    return Ok("appdata");
                }
                Err(error) => return Err(error),
            }
        }
        let mut directory_handles = vec![retain_private_dir(&control)?];
        let profile = install.join(PROFILE);
        migrate(
            &source,
            legacy_webview,
            &install,
            &control,
            &profile,
            &mut directory_handles,
        )?;
        MOUNT
            .set(Mount {
                source,
                install,
                profile,
                _directory_handles: directory_handles,
            })
            .map_err(|_| invalid("已初始化运行目录"))?;
        Ok("installed")
    }

    fn migrate(
        source: &Path,
        legacy_webview: Option<&Path>,
        install: &Path,
        control: &Path,
        profile: &Path,
        directory_handles: &mut Vec<OwnedHandle>,
    ) -> io::Result<()> {
        let lock_path = control.join("migration.lock");
        regular_file(&lock_path)?;
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(lock_path)?;
        lock.try_lock()
            .map_err(|error| io::Error::other(format!("无法锁定运行数据迁移目录：{error}")))?;

        let record_path = control.join("record.json");
        let record = if regular_file(&record_path)? {
            serde_json::from_str::<Record>(&read_small(&record_path)?)
                .map_err(|error| invalid(format!("迁移记录无效：{error}")))?
        } else {
            let record = Record {
                version: 1,
                source: source.into(),
                owner: crate::config::generate_api_secret(),
            };
            let data = serde_json::to_vec(&record).map_err(io::Error::other)?;
            write_marker(&record_path, &data)?;
            record
        };
        if record.version != 1
            || record.source != source
            || record.owner.len() != 32
            || !record.owner.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(invalid("运行目录已关联其他数据来源"));
        }

        let complete = control.join("complete");
        let finished = regular_file(&complete)?;
        if finished && read_small(&complete)? != record.owner {
            return Err(invalid("迁移完成标记不匹配"));
        }
        let mut pending = Vec::new();
        for name in LANES {
            let live = install.join(name);
            if unlinked_dir(&live)? {
                directory_handles.push(retain_private_dir(&live)?);
                verify_lane_marker(&live, &record.owner)?;
            } else if finished {
                return Err(invalid(format!("已迁移的目录缺失：{name}")));
            } else {
                pending.push(name);
            }
        }

        // Prepare all missing lanes before making any of them visible.
        for name in &pending {
            let staging = control.join(name);
            if !unlinked_dir(&staging)? {
                create_private_dir(&staging)?;
            }
            verify_private_dir(&staging)?;
            let owner = staging.join(OWNER);
            if !regular_file(&owner)? {
                copy_tree(&source.join(name), &staging)?;
                write_marker(&owner, record.owner.as_bytes())?;
            }
            verify_lane_marker(&staging, &record.owner)?;
        }
        for name in pending {
            let live = install.join(name);
            if unlinked_dir(&live)? {
                return Err(invalid(format!("安装目录中出现了未迁移的目录：{name}")));
            }
            fs::rename(control.join(name), &live)?;
            directory_handles.push(retain_private_dir(&live)?);
            verify_lane_marker(&live, &record.owner)?;
        }
        if !finished {
            write_marker(&complete, record.owner.as_bytes())?;
        }
        directory_handles.push(migrate_profile(
            source,
            legacy_webview,
            control,
            profile,
            &record.owner,
        )?);
        Ok(())
    }

    fn migrate_profile(
        source: &Path,
        legacy_webview: Option<&Path>,
        control: &Path,
        profile: &Path,
        owner: &str,
    ) -> io::Result<OwnedHandle> {
        if !unlinked_dir(profile)? {
            let staging = control.join(PROFILE);
            if !unlinked_dir(&staging)? {
                create_private_dir(&staging)?;
            }
            verify_private_dir(&staging)?;
            let marker = staging.join(OWNER);
            if !regular_file(&marker)? {
                for name in PROFILE_DIRS {
                    copy_directory(&source.join(name), &staging.join(name))?;
                }
                let update_cache = "update_cache.json";
                if regular_file(&source.join(update_cache))? {
                    copy_file(&source.join(update_cache), &staging.join(update_cache))?;
                }
                if let Some(legacy_webview) = legacy_webview {
                    if unlinked_dir(legacy_webview)? {
                        let legacy_webview = dunce::canonicalize(legacy_webview)?;
                        if staging.starts_with(&legacy_webview) {
                            return Err(invalid("新用户资料目录位于旧 WebView2 资料目录中"));
                        }
                        copy_directory(&legacy_webview, &staging.join("webview"))?;
                    }
                }
                write_marker(&marker, owner.as_bytes())?;
            }
            verify_lane_marker(&staging, owner)?;
            if unlinked_dir(profile)? {
                return Err(invalid("安装目录中出现了未迁移的用户资料目录"));
            }
            fs::rename(staging, profile)?;
        }
        let handle = retain_private_dir(profile)?;
        verify_lane_marker(profile, owner)?;
        Ok(handle)
    }

    fn canonicalize_source(path: &Path) -> io::Result<PathBuf> {
        if unlinked_dir(path)? {
            return dunce::canonicalize(path);
        }
        let parent = path.parent().ok_or_else(|| invalid("找不到旧数据父目录"))?;
        let leaf = path
            .file_name()
            .ok_or_else(|| invalid("找不到旧数据目录名"))?;
        match dunce::canonicalize(parent) {
            Ok(parent) => Ok(parent.join(leaf)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(path.to_path_buf()),
            Err(error) => Err(error),
        }
    }

    pub(super) fn rebased_cache_path(path: &Path, old: &Path, new: &Path) -> Option<PathBuf> {
        let resolved;
        let relative = match path.strip_prefix(old) {
            Ok(relative) => relative,
            Err(_) => {
                resolved = dunce::canonicalize(path).ok()?;
                resolved.strip_prefix(old).ok()?
            }
        };
        if relative.as_os_str().is_empty()
            || !relative
                .components()
                .all(|component| matches!(component, std::path::Component::Normal(_)))
        {
            return None;
        }
        let path = new.join(relative);
        regular_file(&path)
            .ok()
            .filter(|exists| *exists)
            .map(|_| path)
    }

    fn verify_lane_marker(path: &Path, expected: &str) -> io::Result<()> {
        let marker = path.join(OWNER);
        if !regular_file(&marker)? || read_small(&marker)? != expected {
            return Err(invalid(format!(
                "安装目录已有未经迁移的目录：{}",
                path.display()
            )));
        }
        Ok(())
    }

    fn copy_tree(source: &Path, dest: &Path) -> io::Result<()> {
        if !unlinked_dir(source)? {
            return Ok(());
        }
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            let name = entry.file_name();
            if name.to_string_lossy().eq_ignore_ascii_case(OWNER)
                || name
                    .to_string_lossy()
                    .eq_ignore_ascii_case(".satelite-marker.tmp")
            {
                return Err(invalid("旧数据包含保留的迁移文件名"));
            }
            let path = entry.path();
            let target = dest.join(&name);
            if entry.file_type()?.is_dir() {
                copy_directory(&path, &target)?;
            } else if regular_file(&path)? {
                copy_file(&path, &target)?;
            } else {
                return Err(invalid(format!("无法复制旧数据：{}", path.display())));
            }
        }
        Ok(())
    }

    fn copy_directory(source: &Path, dest: &Path) -> io::Result<()> {
        if unlinked_dir(source)? {
            if !unlinked_dir(dest)? {
                fs::create_dir(dest)?;
            }
            copy_tree(source, dest)?;
        }
        Ok(())
    }

    fn copy_file(source: &Path, target: &Path) -> io::Result<()> {
        regular_file(target)?;
        // WebView2 may still be releasing profile handles after the old app exits.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut input = loop {
            match OpenOptions::new()
                .read(true)
                .share_mode(FILE_SHARE_READ.0)
                .open(source)
            {
                Ok(file) => break file,
                Err(error)
                    if matches!(error.raw_os_error(), Some(32 | 33))
                        && std::time::Instant::now() < deadline =>
                {
                    std::thread::sleep(std::time::Duration::from_millis(100));
                }
                Err(error) => {
                    return Err(io::Error::new(
                        error.kind(),
                        format!("无法读取旧数据 {}：{error}", source.display()),
                    ))
                }
            }
        };
        let mut output = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(target)?;
        io::copy(&mut input, &mut output)?;
        output.sync_all()
    }

    fn write_marker(path: &Path, data: &[u8]) -> io::Result<()> {
        let temp = path.with_file_name(".satelite-marker.tmp");
        regular_file(&temp)?;
        let mut out = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&temp)?;
        out.write_all(data)?;
        out.sync_all()?;
        drop(out);
        fs::rename(&temp, path)
    }

    fn read_small(path: &Path) -> io::Result<String> {
        let mut text = String::new();
        File::open(path)?.take(131_073).read_to_string(&mut text)?;
        if text.len() > 131_072 {
            return Err(invalid("运行目录迁移记录过大"));
        }
        Ok(text)
    }

    fn regular_file(path: &Path) -> io::Result<bool> {
        check_type(path, false)
    }

    fn unlinked_dir(path: &Path) -> io::Result<bool> {
        check_type(path, true)
    }

    fn check_type(path: &Path, directory: bool) -> io::Result<bool> {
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
            Ok(_) => Err(invalid(format!(
                "运行数据路径类型不符或已重定向：{}",
                path.display()
            ))),
            Err(error) => Err(error),
        }
    }

    fn invalid(message: impl Into<String>) -> io::Error {
        io::Error::new(io::ErrorKind::InvalidData, message.into())
    }

    #[cfg(test)]
    #[test]
    fn rebases_only_available_managed_rule_cache_files() {
        struct Fixture(PathBuf);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = fs::remove_file(self.0.join("rules.srs"));
                let _ = fs::remove_dir(&self.0);
            }
        }

        let new = std::env::temp_dir().join(format!(
            "satelite-rebase-cache-{}",
            crate::config::generate_api_secret()
        ));
        fs::create_dir(&new).expect("create cache fixture");
        let _fixture = Fixture(new.clone());
        let copied = new.join("rules.srs");
        fs::write(&copied, b"synthetic cache").expect("write copied fixture");
        let old = new.join("legacy").join("remote-rule-sets");
        assert_eq!(
            rebased_cache_path(&old.join("rules.srs"), &old, &new),
            Some(copied)
        );
        assert_eq!(
            rebased_cache_path(&old.join("absent.srs"), &old, &new),
            None
        );
        assert_eq!(
            rebased_cache_path(&old.join("..").join("rules.srs"), &old, &new),
            None
        );
        assert_eq!(
            rebased_cache_path(&new.join("outside").join("rules.srs"), &old, &new),
            None
        );
    }
}

#[cfg(windows)]
pub(crate) use windows::activate;

#[cfg(windows)]
pub(crate) fn verify_in_ci() -> Option<i32> {
    if !std::env::args_os()
        .skip(1)
        .any(|arg| arg == "--verify-install-storage")
    {
        return None;
    }
    let result = (|| -> std::io::Result<_> {
        use std::{env, io, path::PathBuf};
        let env_path = |name| {
            env::var_os(name)
                .map(PathBuf::from)
                .ok_or_else(|| io::Error::other("缺少 Windows CI 路径"))
        };
        if env::var("GITHUB_ACTIONS").as_deref() != Ok("true")
            || env::var("RUNNER_ENVIRONMENT").as_deref() != Ok("github-hosted")
        {
            return Err(io::Error::other("仅 GitHub 托管 runner 可验证安装目录"));
        }
        let runner = dunce::canonicalize(env_path("RUNNER_TEMP")?)?;
        let appdata = dunce::canonicalize(env_path("APPDATA")?)?;
        let local = dunce::canonicalize(env_path("LOCALAPPDATA")?)?;
        let exe = dunce::canonicalize(env::current_exe()?)?;
        if !exe.starts_with(&runner)
            || !appdata.starts_with(&runner)
            || !local.starts_with(&runner)
            || appdata == runner
            || local == runner
        {
            return Err(io::Error::other("验证路径必须在隔离的 runner 临时目录内"));
        }
        let legacy_data =
            crate::portable::app_data_dir().unwrap_or_else(|| appdata.join("com.satelite.proxy"));
        let legacy_webview = local.join("com.satelite.proxy");
        let mode = activate(&legacy_data, Some(&legacy_webview))?;
        let app_data = mounted_profile().unwrap_or(&legacy_data);
        let webview = crate::portable::webview_data_dir().unwrap_or(legacy_webview);
        Ok(serde_json::json!({
            "mode": mode,
            "appData": app_data,
            "webview": webview,
            "bin": crate::core::core_dir(app_data),
            "config": crate::config::config_dir(app_data),
            "mihomo": crate::core::mihomo_home_dir(app_data),
        }))
    })();
    Some(match result {
        Ok(data) => {
            println!("{data}");
            0
        }
        Err(error) => {
            eprintln!("{error}");
            1
        }
    })
}
