use crate::commands::{read_settings, update_store_settings, RequestRebuild, SettingsPatch};
use crate::domain::AppSettings;
use crate::state::AppState;
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdateRequest {
    patch: SettingsPatch,
    #[serde(default)]
    restart: bool,
}

pub(crate) fn update(
    state: &AppState,
    params: &Value,
    rebuild: RequestRebuild<'_>,
) -> Result<AppSettings, String> {
    let args = UpdateRequest::deserialize(params).map_err(|_| "设置保存参数无效")?;
    let (settings, effects) = update_store_settings(state, args.patch)?;
    if let Some(enabled) = effects.launch_changed {
        let resources = state.resource_dir.as_deref().ok_or("找不到预览资源目录")?;
        crate::autostart::set_preview_launch_at_login(enabled, resources)
            .map_err(|error| error.to_string())?;
    }
    if args.restart {
        state
            .restart_if_running(state.resource_dir.as_deref())
            .map_err(|error| error.to_string())?;
    } else if effects.need_restart {
        rebuild();
    }
    Ok(settings)
}

pub(crate) fn read(state: &AppState) -> Result<AppSettings, String> {
    read_settings(state)
}
