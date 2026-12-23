//! Keep installed Windows core/config data beside the app. The per-user
//! store, logs and subscription snapshots use the original application root.

use std::path::Path;

pub(crate) fn runtime_root(app_data: &Path) -> &Path {
    #[cfg(windows)]
    if let Some(mount) = windows::MOUNT.get() {
        if mount.app_data == app_data {
            return &mount.install;
        }
    }
    app_data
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
    use std::os::windows::fs::MetadataExt;
    use std::path::{Path, PathBuf};
    use std::sync::OnceLock;

    const LANES: [&str; 3] = ["bin", "config", "mihomo"];
    const CONTROL: &str = ".satelite-runtime-storage";
    const OWNER: &str = ".satelite-storage-owner";
    const REPARSE_POINT: u32 = 0x400;

    pub(super) struct Mount {
        pub(super) app_data: PathBuf,
        pub(super) install: PathBuf,
        _directory_handles: Vec<OwnedHandle>,
    }

    pub(super) static MOUNT: OnceLock<Mount> = OnceLock::new();

    #[derive(Serialize, Deserialize)]
    struct Record {
        version: u8,
        source: PathBuf,
        owner: String,
    }

    pub(crate) fn activate(app_data: &Path) -> io::Result<&'static str> {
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
        let source = dunce::canonicalize(app_data)?;
        if source == install {
            return Ok("installed");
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
        migrate(&source, &install, &control, &mut directory_handles)?;
        MOUNT
            .set(Mount {
                app_data: app_data.to_path_buf(),
                install,
                _directory_handles: directory_handles,
            })
            .map_err(|_| invalid("已初始化运行目录"))?;
        Ok("installed")
    }

    fn migrate(
        source: &Path,
        install: &Path,
        control: &Path,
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
            crate::app_log::info(
                "storage",
                format!(
                    "运行目录已迁移到 {}，AppData 原文件已保留",
                    install.display()
                ),
            );
        }
        Ok(())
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
                if !unlinked_dir(&target)? {
                    fs::create_dir(&target)?;
                }
                copy_tree(&path, &target)?;
            } else if regular_file(&path)? {
                regular_file(&target)?;
                let mut output = OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .open(&target)?;
                io::copy(&mut File::open(&path)?, &mut output)?;
                output.sync_all()?;
            } else {
                return Err(invalid(format!("无法复制旧数据：{}", path.display())));
            }
        }
        Ok(())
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
        use std::{env, fs, io, path::PathBuf};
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
        let exe = dunce::canonicalize(env::current_exe()?)?;
        if !exe.starts_with(&runner) || !appdata.starts_with(&runner) || appdata == runner {
            return Err(io::Error::other("验证路径必须在隔离的 runner 临时目录内"));
        }
        let app_data =
            crate::portable::app_data_dir().unwrap_or_else(|| appdata.join("com.satelite.proxy"));
        fs::create_dir_all(&app_data)?;
        let mode = activate(&app_data)?;
        Ok(serde_json::json!({
            "mode": mode,
            "bin": crate::core::core_dir(&app_data),
            "config": crate::config::config_dir(&app_data),
            "mihomo": crate::core::mihomo_home_dir(&app_data),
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
