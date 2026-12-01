use crate::domain::{AppSettings, UiMotion};
use crate::error::AppError;
use crate::state::AppState;
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct AppearancePatch {
    theme: Option<String>,
    accent: Option<String>,
    glow_color: Option<String>,
    glass_frost: Option<bool>,
    hero_style: Option<String>,
    ui_motion: Option<UiMotion>,
}

#[derive(Serialize)]
pub(crate) struct Appearance {
    theme: String,
    accent: String,
    glow_color: String,
    glass_frost: bool,
    hero_style: String,
    ui_motion: UiMotion,
}

impl From<&AppSettings> for Appearance {
    fn from(settings: &AppSettings) -> Self {
        Self {
            theme: settings.theme.clone(),
            accent: settings.accent.clone(),
            glow_color: settings.glow_color.clone(),
            glass_frost: settings.glass_frost,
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
        if let Some(theme) = patch.theme {
            if !matches!(theme.as_str(), "day" | "aerospace") {
                return Err(AppError::Config("界面主题无效".into()));
            }
            store.settings.theme = theme;
        }
        if let Some(accent) = patch.accent {
            store.settings.accent = appearance_color(accent, false)?;
        }
        if let Some(glow) = patch.glow_color {
            store.settings.glow_color = appearance_color(glow, true)?;
        }
        if let Some(frost) = patch.glass_frost {
            store.settings.glass_frost = frost;
        }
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

fn appearance_color(value: String, allow_follow: bool) -> Result<String, AppError> {
    let value = value.trim().to_ascii_lowercase();
    let presets = ["green", "blue", "purple", "pink", "orange", "cyan"];
    let hex = value.strip_prefix('#').is_some_and(|number| {
        number.len() == 6 && number.bytes().all(|byte| byte.is_ascii_hexdigit())
    });
    if presets.contains(&value.as_str()) || hex || (allow_follow && value == "accent") {
        Ok(value)
    } else {
        Err(AppError::Config("界面颜色无效".into()))
    }
}
