//! Flutter presentation preferences use a separate document from the Rust store.
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{fs, io::ErrorKind, path::Path};

#[derive(Clone, Copy, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Mode {
    #[default]
    Pro,
    Simple,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Sort {
    Default,
    Name,
    Latency,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum GroupBy {
    Default,
    Sub,
    Proto,
    Country,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct WindowSize {
    width: f64,
    height: f64,
}

impl WindowSize {
    fn validated(mut self, min_width: f64, min_height: f64) -> Result<Self, String> {
        if !self.width.is_finite()
            || !self.height.is_finite()
            || self.width <= 0.0
            || self.height <= 0.0
        {
            return Err("窗口尺寸无效".into());
        }
        self.width = self.width.clamp(min_width, 8192.0);
        self.height = self.height.clamp(min_height, 8192.0);
        Ok(self)
    }
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct Preferences {
    mode: Mode,
    simple_window: Option<WindowSize>,
    pro_window: Option<WindowSize>,
    simple_server_sort: Option<Sort>,
    pro_node_sort: Option<Sort>,
    pro_node_grid: Option<bool>,
    pro_favorites_only: Option<bool>,
    pro_sidebar_collapsed: Option<bool>,
    pro_node_group_by: Option<GroupBy>,
    pro_collapsed_groups: Option<Vec<String>>,
    last_rule_set_id: Option<String>,
    pure_black: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Patch {
    mode: Option<Mode>,
    simple_window: Option<WindowSize>,
    pro_window: Option<WindowSize>,
    simple_server_sort: Option<Sort>,
    pro_node_sort: Option<Sort>,
    pro_node_grid: Option<bool>,
    pro_favorites_only: Option<bool>,
    pro_sidebar_collapsed: Option<bool>,
    pro_node_group_by: Option<GroupBy>,
    pro_collapsed_groups: Option<Vec<String>>,
    last_rule_set_id: Option<String>,
    pure_black: Option<bool>,
}

impl Preferences {
    pub(crate) fn read(root: &Path) -> Result<Self, String> {
        let path = root.join("data/flutter_ui.json");
        match fs::read(path) {
            Ok(bytes) if bytes.len() <= 32768 => {
                serde_json::from_slice(&bytes).map_err(|_| "Flutter 界面偏好格式无效".into())
            }
            Ok(_) => Err("Flutter 界面偏好文件过大".into()),
            Err(error) if error.kind() == ErrorKind::NotFound => {
                let mut prefs = Self::default();
                // These two sidecar files are part of the formal desktop data.
                if crate::window_ctrl::read_ui_mode(root) == "simple" {
                    prefs.mode = Mode::Simple;
                }
                prefs.simple_window = Self::formal_size(root, "simple", 320.0, 480.0);
                prefs.pro_window = Self::formal_size(root, "pro", 960.0, 720.0);
                Ok(prefs)
            }
            Err(error) => Err(format!("无法读取界面偏好：{error}")),
        }
    }

    fn formal_size(root: &Path, mode: &str, width: f64, height: f64) -> Option<WindowSize> {
        let path = root.join("data").join(format!("window_size_{mode}"));
        if fs::metadata(&path).ok()?.len() > 256 {
            return None;
        }
        let raw = fs::read_to_string(path).ok()?;
        let mut parts = raw.split_whitespace();
        WindowSize {
            width: parts.next()?.parse().ok()?,
            height: parts.next()?.parse().ok()?,
        }
        .validated(width, height)
        .ok()
    }

    pub(crate) fn update(root: &Path, params: &Value) -> Result<Self, String> {
        let patch = Patch::deserialize(params).map_err(|_| "界面偏好参数无效")?;
        let mut prefs = Self::read(root)?;
        if let Some(mode) = patch.mode {
            prefs.mode = mode;
        }
        if let Some(size) = patch.simple_window {
            prefs.simple_window = Some(size.validated(320.0, 480.0)?);
        }
        if let Some(size) = patch.pro_window {
            prefs.pro_window = Some(size.validated(960.0, 720.0)?);
        }
        if let Some(groups) = patch.pro_collapsed_groups {
            if groups.len() > 256
                || groups
                    .iter()
                    .any(|item| item.len() > 128 || item.chars().any(char::is_control))
            {
                return Err("分组折叠偏好无效".into());
            }
            prefs.pro_collapsed_groups = Some(groups);
        }
        if let Some(rule_set_id) = patch.last_rule_set_id {
            if rule_set_id.len() > 128 || rule_set_id.chars().any(char::is_control) {
                return Err("规则集偏好无效".into());
            }
            prefs.last_rule_set_id = if rule_set_id.is_empty() {
                None
            } else {
                Some(rule_set_id)
            };
        }
        prefs.simple_server_sort = patch.simple_server_sort.or(prefs.simple_server_sort);
        prefs.pro_node_sort = patch.pro_node_sort.or(prefs.pro_node_sort);
        prefs.pro_node_grid = patch.pro_node_grid.or(prefs.pro_node_grid);
        prefs.pro_favorites_only = patch.pro_favorites_only.or(prefs.pro_favorites_only);
        prefs.pro_sidebar_collapsed = patch.pro_sidebar_collapsed.or(prefs.pro_sidebar_collapsed);
        prefs.pro_node_group_by = patch.pro_node_group_by.or(prefs.pro_node_group_by);
        prefs.pure_black = patch.pure_black.or(prefs.pure_black);
        prefs.save(root)?;
        Ok(prefs)
    }

    pub(crate) fn save(&self, root: &Path) -> Result<(), String> {
        let dir = root.join("data");
        fs::create_dir_all(&dir).map_err(|error| error.to_string())?;
        let target = dir.join("flutter_ui.json");
        let temp = dir.join("flutter_ui.json.tmp");
        let bytes = serde_json::to_vec(self).map_err(|error| error.to_string())?;
        fs::write(&temp, bytes).map_err(|error| error.to_string())?;
        if let Err(error) = fs::rename(&temp, target) {
            let _ = fs::remove_file(&temp);
            return Err(format!("无法保存界面偏好：{error}"));
        }
        Ok(())
    }
}
