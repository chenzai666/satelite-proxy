//! One-time import before Flutter opens its application store.

use crate::domain::{CustomConfigKind, SubscriptionSource, UiMotion};
use crate::flutter_ui_preferences::Preferences;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::ffi::c_void;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, Read, Write};
use std::os::windows::{ffi::OsStrExt, fs::MetadataExt, fs::OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const APP_ID: &str = "com.satelite.proxy";
const REPARSE_POINT: u32 = 0x400;
const OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const MAX_REQUEST: usize = 64 * 1024;
const MAX_STORE: u64 = 64 * 1024 * 1024;
const MAX_BODY: u64 = 16 * 1024 * 1024;
const MAX_SNAPSHOT: u64 = 256 * 1024 * 1024;
const NATIVE_PREFS: [(&str, &str); 3] = [
    ("data/ui_mode", "mode"),
    ("data/window_size_simple", "simple_window"),
    ("data/window_size_pro", "pro_window"),
];

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Source {
    Installed,
    Portable,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Import {
    source: Source,
    portable_path: Option<PathBuf>,
    #[serde(default)]
    ui_preferences: Map<String, Value>,
}

#[derive(Deserialize)]
struct Request {
    id: u64,
    method: String,
    #[serde(default)]
    params: Value,
}

pub(crate) fn serve(data: &Path) -> Result<(), String> {
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    let mut line = Vec::new();
    loop {
        line.clear();
        Read::by_ref(&mut input)
            .take((MAX_REQUEST + 1) as u64)
            .read_until(b'\n', &mut line)
            .map_err(|e| e.to_string())?;
        if line.is_empty() {
            return Ok(());
        }
        if line.len() > MAX_REQUEST {
            return Err("迁移请求过大".into());
        }
        let request: Request = serde_json::from_slice(&line).map_err(|_| "迁移请求格式无效")?;
        let result = match request.method.as_str() {
            "migration_status" => json!({
                "available": destination_is_empty(data).unwrap_or(false),
                "installedAvailable": installed_root().is_ok_and(|root| {
                    fs::symlink_metadata(crate::storage::default_store_path(&root))
                        .is_ok_and(|meta| meta.is_file() && !is_reparse(&meta))
                }),
            }),
            "migration_import" => match Import::deserialize(&request.params) {
                Ok(args) => match migrate(data, args) {
                    Ok(warnings) => json!({
                        "imported": true, "requiresRestart": false, "warnings": warnings,
                    }),
                    Err(message) => json!({"imported": false, "message": message}),
                },
                Err(_) => json!({"imported": false, "message": "迁移参数无效"}),
            },
            _ => {
                writeln!(
                    output,
                    "{}",
                    json!({"id": request.id, "error": "未知迁移操作"})
                )
                .and_then(|_| output.flush())
                .map_err(|e| e.to_string())?;
                continue;
            }
        };
        writeln!(output, "{}", json!({"id": request.id, "result": result}))
            .and_then(|_| output.flush())
            .map_err(|e| e.to_string())?;
    }
}

/// The normal backend must hold this sibling lock for its full lifetime.
/// The lock stays outside the directory that migration publishes.
pub(crate) fn lock_destination(data: &Path) -> Result<File, String> {
    let lock = sibling(data, "migration.lock")?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(OPEN_REPARSE_POINT)
        .open(lock)
        .map_err(|_| "无法锁定预览目录")?;
    if is_reparse(&file.metadata().map_err(|_| "无法检查预览目录锁")?) {
        return Err("预览目录锁不可重定向".into());
    }
    file.try_lock()
        .map_err(|_| "此预览目录正在使用，请退出其他预览窗口后重试")?;
    Ok(file)
}

fn sibling(data: &Path, suffix: &str) -> Result<PathBuf, String> {
    let mut file = std::ffi::OsString::from(".");
    file.push(data.file_name().ok_or("预览目录无效")?);
    file.push(".");
    file.push(suffix);
    Ok(data.with_file_name(file))
}

fn is_reparse(metadata: &fs::Metadata) -> bool {
    metadata.file_attributes() & REPARSE_POINT != 0
}

fn destination_is_empty(data: &Path) -> Result<bool, String> {
    match fs::symlink_metadata(data) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(true),
        Ok(meta) if meta.is_dir() && !is_reparse(&meta) => fs::read_dir(data)
            .map(|mut dir| dir.next().is_none())
            .map_err(|_| "无法检查预览目录".into()),
        _ => Err("预览目录无效或已重定向".into()),
    }
}

fn installed_root() -> Result<PathBuf, String> {
    let roaming = std::env::var_os("APPDATA")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .ok_or("无法定位当前用户的正式版数据")?;
    Ok(roaming.join(APP_ID))
}

fn normalized_path(path: &Path) -> String {
    let path = path.to_string_lossy().replace('/', "\\").to_lowercase();
    if let Some(unc) = path.strip_prefix(r"\\?\unc\") {
        return format!(r"\\{unc}");
    }
    path.strip_prefix(r"\\?\")
        .unwrap_or(&path)
        .trim_end_matches('\\')
        .to_owned()
}

fn contains_path(parent: &str, child: &str) -> bool {
    child == parent
        || child
            .strip_prefix(parent)
            .is_some_and(|rest| rest.starts_with('\\'))
}

fn source_root(data: &Path, args: &Import) -> Result<PathBuf, String> {
    let path = match (&args.source, &args.portable_path) {
        (Source::Installed, None) => installed_root()?,
        (Source::Portable, Some(path)) if path.is_absolute() => path.clone(),
        _ => return Err("请选择已安装正式版或正式版便携目录".into()),
    };
    let metadata = fs::symlink_metadata(&path).map_err(|_| "找不到选择的正式版目录")?;
    if !metadata.is_dir() || is_reparse(&metadata) {
        return Err("正式版来源必须为未重定向的目录".into());
    }
    let root = fs::canonicalize(&path).map_err(|_| "无法解析正式版目录")?;
    // Check the destination's existing parent, including when the leaf is absent.
    let parent = data.parent().ok_or("预览目录无效")?;
    let target = fs::canonicalize(parent)
        .map_err(|_| "预览目录无效")?
        .join(data.file_name().ok_or("预览目录无效")?);
    let source_name = normalized_path(&root);
    let target_name = normalized_path(&target);
    if contains_path(&source_name, &target_name) || contains_path(&target_name, &source_name) {
        return Err("正式版来源与预览目录必须相互独立".into());
    }
    if matches!(&args.source, Source::Portable)
        && checked_file(&root, Path::new(crate::portable::MARKER_FILE))?.is_none()
    {
        return Err("所选目录缺少正式便携版的 portable.flag".into());
    }
    Ok(root)
}

fn checked_file(root: &Path, relative: &Path) -> Result<Option<File>, String> {
    let mut path = root.to_path_buf();
    let mut parts = relative.components().peekable();
    while let Some(part) = parts.next() {
        let Component::Normal(name) = part else {
            return Err("正式版数据路径无效".into());
        };
        path.push(name);
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err("无法检查正式版数据".into()),
        };
        if is_reparse(&meta) || (parts.peek().is_some() && !meta.is_dir()) {
            return Err("正式版数据包含重定向或异常文件".into());
        }
    }
    let file = OpenOptions::new()
        .read(true)
        .share_mode(1) // FILE_SHARE_READ. Hold the snapshot against writing and replacement.
        .custom_flags(OPEN_REPARSE_POINT)
        .open(path)
        .map_err(|_| "无法读取正式版数据，请退出正式版并检查权限")?;
    let meta = file.metadata().map_err(|_| "无法核对正式版数据")?;
    if !meta.is_file() || is_reparse(&meta) {
        return Err("正式版数据必须为普通文件".into());
    }
    Ok(Some(file))
}

struct Snapshot {
    root: PathBuf,
    files: Vec<File>,
    bytes: u64,
}

impl Snapshot {
    fn read(&mut self, relative: &Path, max: u64) -> Result<Option<Vec<u8>>, String> {
        let Some(mut file) = checked_file(&self.root, relative)? else {
            return Ok(None);
        };
        let size = file.metadata().map_err(|_| "无法核对正式版文件大小")?.len();
        if size > max || size > MAX_SNAPSHOT.saturating_sub(self.bytes) || self.files.len() >= 8192
        {
            return Err("正式版数据超过迁移大小限制".into());
        }
        let mut contents = Vec::new();
        Read::by_ref(&mut file)
            .take(size + 1)
            .read_to_end(&mut contents)
            .map_err(|_| "读取正式版数据失败")?;
        if contents.len() as u64 != size {
            return Err("正式版数据在读取时发生变化，请退出正式版后重试".into());
        }
        self.bytes += size;
        self.files.push(file);
        Ok(Some(contents))
    }
}

struct Stage {
    root: PathBuf,
    files: Vec<PathBuf>,
    directories: Vec<PathBuf>,
    published: bool,
}

impl Stage {
    fn new(data: &Path) -> Result<Self, String> {
        let time = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "系统时间无效")?;
        let root = sibling(
            data,
            &format!("migration-{}-{}", std::process::id(), time.as_nanos()),
        )?;
        fs::create_dir(&root).map_err(|_| "无法创建迁移暂存目录")?;
        Ok(Self {
            root,
            files: Vec::new(),
            directories: Vec::new(),
            published: false,
        })
    }

    fn ensure_dir(&mut self, relative: &Path) -> Result<(), String> {
        let mut path = self.root.clone();
        for component in relative.components() {
            path.push(component);
            if !self.directories.contains(&path) {
                fs::create_dir(&path).map_err(|_| "无法创建迁移暂存子目录")?;
                self.directories.push(path.clone());
            }
        }
        Ok(())
    }

    fn write(&mut self, relative: &Path, body: &[u8]) -> Result<(), String> {
        self.ensure_dir(relative.parent().ok_or("迁移路径无效")?)?;
        let path = self.root.join(relative);
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(|_| "无法创建迁移暂存文件")?;
        self.files.push(path);
        file.write_all(body)
            .and_then(|_| file.sync_all())
            .map_err(|_| "无法写入迁移暂存文件".into())
    }

    fn publish(mut self, data: &Path) -> Result<(), String> {
        if !destination_is_empty(data)? {
            return Err("预览目录已有资料，迁移已取消".into());
        }
        // The existing resolver may have created the empty leaf. remove_dir
        // atomically refuses to remove a directory that gained any files.
        let removed_empty_directory = match fs::remove_dir(data) {
            Ok(()) => true,
            Err(e) if e.kind() == io::ErrorKind::NotFound => false,
            Err(_) => return Err("预览目录已被占用，迁移已取消".into()),
        };
        let wide = |path: &Path| {
            path.as_os_str()
                .encode_wide()
                .chain(Some(0))
                .collect::<Vec<_>>()
        };
        let from = wide(&self.root);
        let to = wide(data);
        // No REPLACE_EXISTING and no COPY_ALLOWED. A racing destination wins.
        if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), 8) } == 0 {
            if removed_empty_directory {
                let _ = fs::create_dir(data);
            }
            return Err("无法提交迁移，预览目录可能已被使用。可重新尝试".into());
        }
        self.published = true;
        Ok(())
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if self.published {
            return;
        }
        for path in self.files.iter().rev() {
            let _ = fs::remove_file(path);
        }
        for path in self.directories.iter().rev() {
            let _ = fs::remove_dir(path);
        }
        let _ = fs::remove_dir(&self.root);
    }
}

fn migrate(data: &Path, args: Import) -> Result<Vec<&'static str>, String> {
    let root = source_root(data, &args)?;
    let _destination_lock = lock_destination(data)?;
    if !destination_is_empty(data)? {
        return Err("预览目录已有资料，请保留当前资料并使用新的预览目录".into());
    }
    ensure_legacy_closed()?;
    let mut source = Snapshot {
        root,
        files: Vec::new(),
        bytes: 0,
    };
    let mut stage = Stage::new(data)?;
    let mut warnings = Vec::new();
    if args.ui_preferences.is_empty() {
        warnings.push("已读取正式版原生界面偏好。WebView2 专属偏好可通过白名单 JSON 导入。");
    }
    let path = crate::storage::default_store_path(Path::new(""));
    let mut store = source
        .read(&path, MAX_STORE)?
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .filter(valid_store)
        .ok_or("正式版 store.json 缺失或格式无效，请先用正式版恢复资料")?;
    copy_profiles(&mut source, &mut stage, &mut store)?;
    if reset_rule_cache(&mut store) {
        warnings.push("远程规则保留来源和策略。通过预览版更新规则后即可恢复下载内容。");
    }
    check_embedded_paths(&store)?;
    copy_rule_exports(&mut source, &mut stage, &store)?;
    let mut ui = apply_ui_export(&mut store, &args.ui_preferences, &mut warnings);
    stage.write(
        &path,
        &serde_json::to_vec(&store).map_err(|_| "无法编码正式版资料")?,
    )?;
    stage_preferences(&mut source, &mut stage, &mut ui)?;
    ensure_legacy_closed()?;
    stage.publish(data)?;
    Ok(warnings)
}

fn copy_rule_exports(
    source: &mut Snapshot,
    stage: &mut Stage,
    store: &Value,
) -> Result<(), String> {
    let dns = Path::new("data/dns/user-dns-rules.list");
    if let Some(bytes) = source.read(dns, MAX_BODY)? {
        stage.write(dns, &bytes)?;
    }
    let mut copied = HashSet::new();
    if let Some(sets) = store.get("rule_sets").and_then(Value::as_array) {
        for id in sets
            .iter()
            .filter_map(|set| set.get("id").and_then(Value::as_str))
        {
            let stem: String = id
                .chars()
                .map(|c| {
                    if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                        c
                    } else {
                        '_'
                    }
                })
                .collect();
            if !copied.insert(stem.to_ascii_lowercase()) {
                continue;
            }
            let relative = PathBuf::from(format!("data/rules/{stem}.list"));
            if let Some(bytes) = source.read(&relative, MAX_BODY)? {
                stage.write(&relative, &bytes)?;
            }
        }
    }
    Ok(())
}

fn valid_store(store: &Value) -> bool {
    store.is_object()
        && store.get("settings").is_some_and(Value::is_object)
        && store.get("subscriptions").is_some_and(Value::is_array)
        && store.get("nodes").is_some_and(Value::is_array)
}

fn copy_profiles(
    source: &mut Snapshot,
    stage: &mut Stage,
    store: &mut Value,
) -> Result<(), String> {
    let profiles = store["subscriptions"]
        .as_array_mut()
        .ok_or("正式版配置列表无效")?;
    let mut copied = HashSet::new();
    for profile in profiles {
        let Some(id) = profile.get("id").and_then(Value::as_str) else {
            continue;
        };
        let relative = crate::config::raw_subscription_path(Path::new(""), id);
        let profile_source = profile
            .get("source")
            .and_then(|value| SubscriptionSource::deserialize(value).ok());
        // The formal path sanitizer can map two ids to the same filename.
        // Load an existing body just once rather than replacing a staged file.
        let key = normalized_path(&relative);
        let raw = if copied.insert(key) {
            let raw = source.read(&relative, MAX_BODY)?;
            if let Some(bytes) = &raw {
                stage.write(&relative, bytes)?;
            }
            raw
        } else {
            match fs::read(stage.root.join(&relative)) {
                Ok(bytes) => Some(bytes),
                Err(e) if e.kind() == io::ErrorKind::NotFound => None,
                Err(_) => return Err("无法读取已暂存的订阅正文".into()),
            }
        };
        match profile_source {
            Some(SubscriptionSource::File { .. }) => {
                let content = raw
                    .and_then(|bytes| String::from_utf8(bytes).ok())
                    .filter(|content| !content.trim().is_empty())
                    .ok_or("旧版文件订阅缺少正文快照，请先在正式版重新导入该订阅")?;
                profile["source"] = json!(SubscriptionSource::Text { content });
                profile["auto_update"] = Value::Bool(false);
            }
            Some(SubscriptionSource::Custom { mut content, kind }) => {
                let stem = relative
                    .file_stem()
                    .ok_or("自写配置标识无效")?
                    .to_string_lossy();
                let ext = if kind == CustomConfigKind::Mihomo {
                    "yaml"
                } else {
                    "json"
                };
                let canonical = PathBuf::from(format!("config/custom-{stem}.{ext}"));
                let restore_content = content.trim().is_empty();
                if restore_content {
                    let mut body = source.read(&canonical, MAX_BODY)?;
                    if body.is_none() && kind == CustomConfigKind::Singbox {
                        body = source
                            .read(Path::new(&format!("config/custom/{stem}.json")), MAX_BODY)?;
                    }
                    content = body
                        .or(raw)
                        .and_then(|body| String::from_utf8(body).ok())
                        .filter(|body| !body.trim().is_empty())
                        .ok_or("自写配置缺少正文，无法迁移")?;
                }
                check_config_paths(&content, kind)?;
                stage.write(&canonical, content.as_bytes())?;
                if restore_content {
                    profile["source"] = json!(SubscriptionSource::Custom { content, kind });
                }
            }
            _ => {}
        }
    }
    Ok(())
}

fn reset_rule_cache(store: &mut Value) -> bool {
    let mut reset = false;
    if let Some(sets) = store.get_mut("rule_sets").and_then(Value::as_array_mut) {
        for remote in sets
            .iter_mut()
            .filter_map(|set| set.get_mut("remote").and_then(Value::as_object_mut))
        {
            reset |= remote.get("local_path").is_some_and(Value::is_string);
            for key in [
                "local_path",
                "download_error",
                "last_update",
                "last_attempt",
                "rule_count",
                "contains_ip",
            ] {
                remote.remove(key);
            }
            remote.insert("download_status".into(), json!("idle"));
        }
    }
    reset
}

fn check_embedded_paths(store: &Value) -> Result<(), String> {
    if let Some(profiles) = store.get("subscriptions").and_then(Value::as_array) {
        for yaml in profiles
            .iter()
            .filter_map(|profile| profile.get("clash_config").and_then(Value::as_str))
        {
            check_config_paths(yaml, CustomConfigKind::Mihomo)?;
        }
    }
    if let Some(yaml) = store
        .pointer("/mihomo_template/override_yaml")
        .and_then(Value::as_str)
    {
        if !yaml.trim().is_empty() {
            check_config_paths(yaml, CustomConfigKind::Mihomo)?;
        }
    }
    // Tor's executable_path is an actual process launch, unlike route matchers
    // and WebSocket/HTTP URL paths in the same store.
    for entry in ["nodes", "node_overrides", "node_override_bases"] {
        if store.get(entry).is_some_and(has_external_executable) {
            return Err("节点引用外部可执行文件，请先移除该文件引用再迁移".into());
        }
    }
    Ok(())
}

fn has_external_executable(value: &Value) -> bool {
    match value {
        Value::Object(map) => map.iter().any(|(key, value)| {
            (key == "executable_path" && value.as_str().is_some_and(|path| !path.trim().is_empty()))
                || has_external_executable(value)
        }),
        Value::Array(items) => items.iter().any(has_external_executable),
        _ => false,
    }
}

fn check_config_paths(content: &str, kind: CustomConfigKind) -> Result<(), String> {
    use serde_yaml::Value as Yaml;
    if kind == CustomConfigKind::Mihomo {
        for document in serde_yaml::Deserializer::from_str(content) {
            let value =
                Yaml::deserialize(document).map_err(|_| "无法校验 Mihomo 配置中的文件引用")?;
            check_config_value(&value, "", false)?;
        }
    } else {
        let value = serde_json::from_str::<Yaml>(content)
            .map_err(|_| "无法校验自写 JSON 配置中的文件引用")?;
        check_config_value(&value, "", false)?;
    }
    Ok(())
}

fn check_config_value(value: &serde_yaml::Value, key: &str, url_path: bool) -> Result<(), String> {
    use serde_yaml::Value as Yaml;
    match value {
        Yaml::String(text) => {
            let text = text.trim();
            let extended = text.strip_prefix("ext:").unwrap_or(text);
            let path = Path::new(extended);
            let path_field = matches!(
                key,
                "path"
                    | "access"
                    | "error"
                    | "output"
                    | "external-ui"
                    | "file"
                    | "certificateFile"
                    | "keyFile"
                    | "data_directory"
            ) || ["_path", "-path", "_file", "-file"]
                .iter()
                .any(|suffix| key.ends_with(suffix))
                || extended != text;
            let matcher = matches!(
                key,
                "process_path" | "process-path" | "process_path_regex" | "process-path-regex"
            ) || text.starts_with("PROCESS-PATH,")
                || text.starts_with("PROCESS-PATH-REGEX,");
            let windows_path = matches!(path.components().next(), Some(Component::Prefix(_)))
                || extended.starts_with('\\')
                || extended.to_ascii_lowercase().starts_with("file:");
            let relative = if extended != text {
                extended.split(':').next().unwrap_or_default()
            } else {
                extended
            };
            let unsafe_path = path_field
                && (path.has_root()
                    || relative.split(['/', '\\']).any(|part| part == "..")
                    || relative.contains(':')
                    || relative.starts_with('~')
                    || relative.starts_with('%'));
            if matches!(key, "executable_path" | "executable-path") && !text.is_empty() {
                return Err("自写配置引用外部可执行文件，请先移除该文件引用再迁移".into());
            }
            if !matcher && !url_path && (windows_path || unsafe_path) {
                return Err("配置包含外部文件路径。请整理为预览目录内的相对路径后再迁移".into());
            }
        }
        Yaml::Sequence(items) => {
            for item in items {
                check_config_value(item, key, url_path)?;
            }
        }
        Yaml::Mapping(entries) => {
            let transport = matches!(
                key,
                "ws-opts"
                    | "http-opts"
                    | "h2-opts"
                    | "wsSettings"
                    | "httpSettings"
                    | "httpupgradeSettings"
            ) || (key == "transport"
                && matches!(
                    value.get("type").and_then(Yaml::as_str),
                    Some("ws" | "http" | "httpupgrade")
                ));
            for (key, item) in entries {
                let key = key.as_str().unwrap_or_default();
                check_config_value(item, key, transport && key == "path")?;
            }
        }
        Yaml::Tagged(tagged) => check_config_value(&tagged.value, key, url_path)?,
        _ => {}
    }
    Ok(())
}

fn stage_preferences(
    source: &mut Snapshot,
    stage: &mut Stage,
    patch: &mut Map<String, Value>,
) -> Result<(), String> {
    let mut staged = Vec::new();
    for (file, key) in NATIVE_PREFS {
        let relative = Path::new(file);
        if let Some(data) = source.read(relative, 256)? {
            stage.write(relative, &data)?;
            let valid_mode = key != "mode"
                || std::str::from_utf8(&data).is_ok_and(|mode| {
                    ["pro", "simple"]
                        .iter()
                        .any(|known| mode.trim().eq_ignore_ascii_case(known))
                });
            staged.push((relative, key, valid_mode));
        }
    }
    let native = serde_json::to_value(Preferences::read(&stage.root)?)
        .map_err(|_| "无法编码正式版界面偏好")?;
    for (_, key, valid) in &staged {
        if *valid && native.get(*key).is_some_and(|value| !value.is_null()) {
            patch.remove(*key);
        }
    }
    for file in ["data/flutter_ui.json", "data/flutter_ui.json.tmp"] {
        stage.files.push(stage.root.join(file));
    }
    stage.ensure_dir(Path::new("data"))?;
    Preferences::update(&stage.root, &Value::Object(std::mem::take(patch)))?;
    OpenOptions::new()
        .write(true)
        .open(stage.root.join("data/flutter_ui.json"))
        .and_then(|file| file.sync_all())
        .map_err(|_| "无法同步迁移后的界面偏好")?;
    for (file, _, _) in staged {
        fs::remove_file(stage.root.join(file)).map_err(|_| "无法整理迁移界面偏好")?;
    }
    Ok(())
}

fn apply_ui_export(
    store: &mut Value,
    export: &Map<String, Value>,
    warnings: &mut Vec<&'static str>,
) -> Map<String, Value> {
    let setting = store["settings"]
        .as_object_mut()
        .expect("validated settings");
    // The first preview launch must not take over the network or register
    // a second startup entry because of a different executable's preferences.
    if ["auto_start_proxy", "launch_at_login"]
        .iter()
        .any(|key| setting.get(*key) == Some(&json!(true)))
    {
        warnings.push("预览首次启动保持代理关闭。可在预览设置中重新启用自动运行或开机启动。");
    }
    setting.insert("auto_start_proxy".into(), json!(false));
    setting.insert("launch_at_login".into(), json!(false));
    setting.remove("clash_api_secret");
    for (key, formal, preview) in [("mixed_port", 2080, 42080), ("api_port", 19090, 42090)] {
        if setting
            .get(key)
            .and_then(Value::as_u64)
            .is_none_or(|port| port == formal)
        {
            setting.insert(key.into(), json!(preview));
        }
    }

    let read = |key: &str| export.get(key).and_then(Value::as_str);
    let ui_decoded = |key: &str| -> Option<Value> {
        let value = export.get(key)?;
        match value.as_str() {
            Some(raw) if raw.len() <= 4096 => serde_json::from_str(raw).ok(),
            Some(_) => None,
            None => Some(value.clone()),
        }
    };
    let mut ui = Map::new();
    if let Some(mode @ ("simple" | "pro")) = read("satelite.uiMode") {
        ui.insert("mode".into(), json!(mode));
    }
    for (key, field) in [
        ("satelite.simpleWindowSize", "simple_window"),
        ("satelite.proWindowSize", "pro_window"),
    ] {
        if let Some(value) = ui_decoded(key) {
            if let (Some(w), Some(h)) = (value["width"].as_f64(), value["height"].as_f64()) {
                if w.is_finite() && h.is_finite() && w > 0.0 && h > 0.0 {
                    ui.insert(field.into(), json!({"width": w, "height": h}));
                }
            }
        }
    }
    for (key, field) in [
        ("simple.nodes.sortMode", "simple_server_sort"),
        ("nodes.sortMode", "pro_node_sort"),
    ] {
        if let Some(sort @ ("default" | "name" | "latency")) = read(key) {
            ui.insert(field.into(), json!(sort));
        }
    }
    if let Some(mode @ ("list" | "grid")) = read("nodes.viewMode") {
        ui.insert("pro_node_grid".into(), json!(mode == "grid"));
    }
    if let Some(value @ ("0" | "1")) = read("nodes.favoritesOnly") {
        ui.insert("pro_favorites_only".into(), json!(value == "1"));
    }
    for (key, field, allowed) in [
        ("satelite.theme", "theme", &["day", "aerospace"][..]),
        (
            "satelite.heroStyle",
            "hero_style",
            &["particle", "classic", "smiley"][..],
        ),
    ] {
        if let Some(value) = read(key).filter(|value| allowed.contains(value)) {
            setting.insert(field.into(), json!(value));
        }
    }
    for (key, field) in [
        ("satelite.accent", "accent"),
        ("satelite.glow", "glow_color"),
    ] {
        if let Some(value) = read(key).map(|value| value.trim().to_ascii_lowercase()) {
            let hex = value
                .strip_prefix('#')
                .is_some_and(|hex| hex.len() == 6 && hex.bytes().all(|b| b.is_ascii_hexdigit()));
            if hex
                || ["green", "blue", "purple", "pink", "orange", "cyan"].contains(&value.as_str())
                || (field == "glow_color" && value == "accent")
            {
                setting.insert(field.into(), json!(value));
            }
        }
    }
    if let Some(motion) = export
        .get("satelite.uiMotion")
        .and_then(|value| UiMotion::deserialize(value).ok())
    {
        setting.insert("ui_motion".into(), json!(motion));
    }
    if let Some(Value::Array(values)) = ui_decoded("satelite.serviceStatus.visibleIds") {
        let mut ids = Vec::new();
        for id in values.iter().filter_map(Value::as_str) {
            if ids.len() == 4 {
                break;
            }
            let id = id.to_owned();
            if !ids.contains(&id)
                && crate::services::service_status::validate_preview_service_ids(
                    std::slice::from_ref(&id),
                )
                .is_ok()
            {
                ids.push(id);
            }
        }
        if !ids.is_empty() {
            setting.insert("flutter_service_card_ids".into(), json!(ids));
        }
    }
    ui
}

#[repr(C)]
struct ProcessEntry {
    size: u32,
    usage: u32,
    pid: u32,
    default_heap: usize,
    module: u32,
    threads: u32,
    parent: u32,
    priority: i32,
    flags: u32,
    exe: [u16; 260],
}

#[link(name = "kernel32")]
extern "system" {
    fn CreateToolhelp32Snapshot(flags: u32, pid: u32) -> *mut c_void;
    fn Process32FirstW(snapshot: *mut c_void, entry: *mut ProcessEntry) -> i32;
    fn Process32NextW(snapshot: *mut c_void, entry: *mut ProcessEntry) -> i32;
    fn CloseHandle(handle: *mut c_void) -> i32;
    fn MoveFileExW(from: *const u16, to: *const u16, flags: u32) -> i32;
}

fn ensure_legacy_closed() -> Result<(), String> {
    // Toolhelp's process-only snapshot needs no process handles or elevation.
    let handle = unsafe { CreateToolhelp32Snapshot(2, 0) };
    if handle as isize == -1 {
        return Err("无法确认正式版是否已退出".into());
    }
    let mut entry: ProcessEntry = unsafe { std::mem::zeroed() };
    entry.size = std::mem::size_of::<ProcessEntry>() as u32;
    let result = if unsafe { Process32FirstW(handle, &mut entry) } == 0 {
        Err("无法确认正式版是否已退出".into())
    } else {
        loop {
            let len = entry
                .exe
                .iter()
                .position(|character| *character == 0)
                .unwrap_or(entry.exe.len());
            let name = String::from_utf16_lossy(&entry.exe[..len]);
            if entry.pid != std::process::id()
                && ["satelite-proxy.exe", "satelite.exe"]
                    .iter()
                    .any(|exe| name.eq_ignore_ascii_case(exe))
            {
                break Err("检测到其他 Satelite 正在运行，请完全退出后重试".into());
            }
            if unsafe { Process32NextW(handle, &mut entry) } == 0 {
                break if io::Error::last_os_error().raw_os_error() == Some(18) {
                    Ok(())
                } else {
                    Err("无法确认正式版是否已退出".into())
                };
            }
        }
    };
    unsafe { CloseHandle(handle) };
    result
}
