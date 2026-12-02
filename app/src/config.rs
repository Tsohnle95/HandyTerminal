//! User configuration, read once at launch from
//! `~/.config/handy-terminal/config` (`key = value`, `#` comments).
//!
//! Environment variables (`HT_FONT`, `HT_FONT_SIZE`) override the file for
//! quick experiments. Out-of-range values are clamped to safe limits.

use std::sync::OnceLock;

#[derive(Clone, Debug, PartialEq)]
pub struct Config {
    /// PostScript font name; `None` means the system monospaced font.
    pub font: Option<String>,
    pub font_size: f64,
    /// Horizontal inset of the grid, in points.
    pub padding: f64,
    /// Panel height as a fraction of the usable screen height.
    pub height_fraction: f64,
    /// Opacity of the panel's own background fill (vibrancy shows through).
    pub opacity: f64,
    /// Scrollback history in lines.
    pub scrollback: usize,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            font: None,
            font_size: 12.0,
            padding: 14.0,
            height_fraction: 0.42,
            opacity: 0.55,
            scrollback: 2000,
        }
    }
}

static CONFIG: OnceLock<Config> = OnceLock::new();

pub fn get() -> &'static Config {
    CONFIG.get_or_init(load)
}

fn config_path() -> Option<std::path::PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(std::path::PathBuf::from(home).join(".config/handy-terminal/config"))
}

fn load() -> Config {
    let mut config = Config::default();
    if let Some(path) = config_path() {
        if let Ok(text) = std::fs::read_to_string(path) {
            apply(&mut config, &text);
        }
    }
    if let Ok(font) = std::env::var("HT_FONT") {
        if !font.is_empty() {
            config.font = Some(font);
        }
    }
    apply_env(&mut config);
    config
}

/// Quick experiment overrides; the config file is the durable setting.
fn apply_env(config: &mut Config) {
    for (key, value) in std::env::vars() {
        let value = value.trim().to_string();
        let numeric = value.parse::<f64>().ok();
        match key.as_str() {
            "HT_FONT_SIZE" => {
                if let Some(size) = numeric {
                    if (6.0..=72.0).contains(&size) {
                        config.font_size = size;
                    }
                }
            }
            "HT_PADDING" => {
                if let Some(padding) = numeric {
                    config.padding = padding.clamp(0.0, 64.0);
                }
            }
            "HT_HEIGHT" => {
                if let Some(height) = numeric {
                    config.height_fraction = height.clamp(0.15, 0.95);
                }
            }
            "HT_OPACITY" => {
                if let Some(opacity) = numeric {
                    config.opacity = opacity.clamp(0.0, 1.0);
                }
            }
            "HT_SCROLLBACK" => {
                if let Ok(lines) = value.parse::<usize>() {
                    config.scrollback = lines.clamp(100, 100_000);
                }
            }
            _ => {}
        }
    }
    if let Ok(font) = std::env::var("HT_FONT") {
        if !font.is_empty() {
            config.font = Some(font);
        }
    }
}

fn apply(config: &mut Config, text: &str) {
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim().to_ascii_lowercase();
        let value = value.trim().trim_matches('"');
        match key.as_str() {
            "font" => {
                if !value.is_empty() {
                    config.font = Some(value.to_string());
                }
            }
            "font_size" => {
                if let Ok(size) = value.parse::<f64>() {
                    if (6.0..=72.0).contains(&size) {
                        config.font_size = size;
                    }
                }
            }
            "padding" => {
                if let Ok(padding) = value.parse::<f64>() {
                    config.padding = padding.clamp(0.0, 64.0);
                }
            }
            "height" | "height_fraction" => {
                if let Ok(height) = value.parse::<f64>() {
                    config.height_fraction = height.clamp(0.15, 0.95);
                }
            }
            "opacity" => {
                if let Ok(opacity) = value.parse::<f64>() {
                    config.opacity = opacity.clamp(0.0, 1.0);
                }
            }
            "scrollback" => {
                if let Ok(lines) = value.parse::<usize>() {
                    config.scrollback = lines.clamp(100, 100_000);
                }
            }
            _ => {}
        }
    }
}

/// Parse an in-memory config body (used by `apply` and tests).
#[allow(dead_code)]
pub fn parse(text: &str) -> Config {
    let mut config = Config::default();
    apply(&mut config, text);
    config
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_are_sane() {
        let config = Config::default();
        assert_eq!(config.font, None);
        assert_eq!(config.font_size, 12.0);
        assert_eq!(config.padding, 14.0);
        assert!((config.height_fraction - 0.42).abs() < f64::EPSILON);
        assert_eq!(config.scrollback, 2000);
    }

    #[test]
    fn parses_values_comments_and_quotes() {
        let config = parse(
            "# comment\n\
             font = \"Menlo\"\n\
             font_size = 14\n\
             padding = 20\n\
             height = 0.5\n\
             opacity = 0.8\n\
             scrollback = 5000\n",
        );
        assert_eq!(config.font.as_deref(), Some("Menlo"));
        assert_eq!(config.font_size, 14.0);
        assert_eq!(config.padding, 20.0);
        assert_eq!(config.height_fraction, 0.5);
        assert_eq!(config.opacity, 0.8);
        assert_eq!(config.scrollback, 5000);
    }

    #[test]
    fn clamps_and_ignores_garbage() {
        let config = parse(
            "font_size = 999\npadding = -5\nheight = 2\nopacity = 9\nscrollback = 1\nnonsense = yes\n",
        );
        assert_eq!(config.font_size, 12.0); // out of range is ignored
        assert_eq!(config.padding, 0.0);
        assert_eq!(config.height_fraction, 0.95);
        assert_eq!(config.opacity, 1.0);
        assert_eq!(config.scrollback, 100);
    }

    #[test]
    fn duplicate_keys_last_wins() {
        let config = parse("font_size = 13\nfont_size = 15\n");
        assert_eq!(config.font_size, 15.0);
    }
}
