use crate::domain::{AppSettings, UiMotion};
use crate::error::AppError;
use crate::state::AppState;
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AppearancePatch {
    hero_style: Option<String>,
    ui_motion: Option<UiMotion>,
}

#[derive(Serialize)]
pub(crate) struct Appearance {
    hero_style: String,
    ui_motion: UiMotion,
}

impl From<&AppSettings> for Appearance {
    fn from(settings: &AppSettings) -> Self {
        Self {
            hero_style: settings.hero_style.clone(),
            ui_motion: settings.ui_motion,
        }
    }
}

pub(crate) fn get(state: &AppState) -> Result<Appearance, AppError> {
    state.with_store(|store| Ok(Appearance::from(&store.settings)))
}

pub(crate) fn update(state: &AppState, patch: AppearancePatch) -> Result<Appearance, AppError> {
    state.with_store_mut(|store| {
        if let Some(style) = patch.hero_style {
            if !matches!(style.as_str(), "particle" | "classic" | "smiley") {
                return Err(AppError::Config("首页动效样式无效".into()));
            }
            store.settings.hero_style = style;
        }
        if let Some(motion) = patch.ui_motion {
            store.settings.ui_motion = motion;
        }
        Ok(Appearance::from(&store.settings))
    })
}
