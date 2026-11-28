//! Nora's visual language on Linux: the iPhone palette, the type scale and spacing.
//!
//! Colours are the iPhone app's `Palette` values exactly. Spacing sits on an 8 pt grid.

use std::borrow::Cow;

use gpui::{App, FontFeatures, Global, Hsla, Pixels, px, rgb};
use serde::{Deserialize, Serialize};

pub const UI_FONT: &str = "Inter";
pub const SERIF_FONT: &str = "Newsreader";
pub const MONO_FONT: &str = "JetBrains Mono";

/// Fonts bundled with the app (OFL; licences next to the files in `assets/fonts`).
pub fn load_fonts(cx: &mut App) {
    let fonts: Vec<Cow<'static, [u8]>> = vec![
        Cow::Borrowed(include_bytes!("../assets/fonts/Inter-Regular.ttf")),
        Cow::Borrowed(include_bytes!("../assets/fonts/Inter-Medium.ttf")),
        Cow::Borrowed(include_bytes!("../assets/fonts/Inter-SemiBold.ttf")),
        Cow::Borrowed(include_bytes!("../assets/fonts/Newsreader-Regular.ttf")),
        Cow::Borrowed(include_bytes!("../assets/fonts/JetBrainsMono-Medium.ttf")),
    ];
    if let Err(error) = cx.text_system().add_fonts(fonts) {
        eprintln!("Nora: could not load bundled fonts: {error}");
    }
}

/// Tabular figures for anything that updates in place.
pub fn tabular() -> FontFeatures {
    FontFeatures(std::sync::Arc::new(vec![
        ("tnum".into(), 1),
        ("cv11".into(), 1),
    ]))
}

/// 8 pt grid.
pub const fn space(steps: f32) -> Pixels {
    px(steps * 8.0)
}

pub const RADIUS_CARD: Pixels = px(16.0);
pub const RADIUS_CONTROL: Pixels = px(8.0);
pub const CONTENT_MAX: f32 = 1100.0;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum Appearance {
    #[default]
    Dark,
    Light,
}

#[derive(Clone, Copy)]
pub struct Theme {
    pub appearance: Appearance,
    pub canvas: Hsla,
    pub surface: Hsla,
    pub raised: Hsla,
    pub hairline: Hsla,
    pub text: Hsla,
    pub text_secondary: Hsla,
    pub text_tertiary: Hsla,
    pub readiness: Hsla,
    pub sleep: Hsla,
    pub activity: Hsla,
    pub heart: Hsla,
    pub oxygen: Hsla,
    pub temperature: Hsla,
    pub stress: Hsla,
    pub stage_awake: Hsla,
    pub stage_rem: Hsla,
    pub stage_light: Hsla,
    pub stage_deep: Hsla,
}

impl Global for Theme {}

fn hex(value: u32) -> Hsla {
    rgb(value).into()
}

fn hex_alpha(value: u32, alpha: f32) -> Hsla {
    let mut color = hex(value);
    color.a = alpha;
    color
}

impl Theme {
    pub fn new(appearance: Appearance) -> Self {
        match appearance {
            Appearance::Dark => Self {
                appearance,
                canvas: hex(0x0F0F0F),
                surface: hex(0x191918),
                raised: hex(0x242422),
                hairline: hex_alpha(0xFFFFFF, 0.07),
                text: hex(0xF2F1EE),
                text_secondary: hex_alpha(0xF2F1EE, 0.70),
                text_tertiary: hex_alpha(0xF2F1EE, 0.50),
                readiness: hex(0x7FD3A2),
                sleep: hex(0x8E9BFF),
                activity: hex(0xFFA463),
                heart: hex(0xFF7B8C),
                oxygen: hex(0x9FD3DD),
                temperature: hex(0xC9A9E8),
                stress: hex(0xF2A48C),
                stage_awake: hex(0xF1E7D8),
                stage_rem: hex(0xB7C0FF),
                stage_light: hex(0x7486D9),
                stage_deep: hex(0x3F4FA8),
            },
            Appearance::Light => Self {
                appearance,
                canvas: hex(0xF5F3EF),
                surface: hex(0xEDEBE6),
                raised: hex(0xEAE9E6),
                hairline: hex_alpha(0x000000, 0.07),
                text: hex(0x161615),
                text_secondary: hex_alpha(0x161615, 0.62),
                text_tertiary: hex_alpha(0x161615, 0.50),
                readiness: hex(0x2E8A57),
                sleep: hex(0x4A57D6),
                activity: hex(0xD9661E),
                heart: hex(0xD63F58),
                oxygen: hex(0x3B8797),
                temperature: hex(0x7E58B0),
                stress: hex(0xC2553A),
                stage_awake: hex(0xC9B79C),
                stage_rem: hex(0x7C88E6),
                stage_light: hex(0x5466C4),
                stage_deep: hex(0x2E3A86),
            },
        }
    }

    pub fn dark(&self) -> bool {
        self.appearance == Appearance::Dark
    }

    /// The quiet track behind a metric's fill (the iPhone rings use 14 %).
    pub fn track(&self, color: Hsla) -> Hsla {
        color.opacity(if self.dark() { 0.16 } else { 0.18 })
    }

    /// Background of a selected row or nav item. In light mode the raised tone is
    /// too close to the surface, so a neutral wash keeps the selection visible.
    pub fn selected(&self) -> Hsla {
        if self.dark() {
            self.raised
        } else {
            self.text.opacity(0.07)
        }
    }

    /// Selection / hover wash for controls.
    pub fn wash(&self, strength: f32) -> Hsla {
        self.text.opacity(strength)
    }

    pub fn metric(&self, metric: Metric) -> Hsla {
        match metric {
            Metric::Readiness => self.readiness,
            Metric::Sleep => self.sleep,
            Metric::Activity => self.activity,
        }
    }
}

pub fn theme(cx: &App) -> Theme {
    *cx.global::<Theme>()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Metric {
    Readiness,
    Sleep,
    Activity,
}

impl Metric {
    pub fn title(self) -> &'static str {
        match self {
            Self::Readiness => "Readiness",
            Self::Sleep => "Sleep",
            Self::Activity => "Activity",
        }
    }
}

/// Type scale: few sizes with clear jumps.
pub mod text {
    use gpui::{Pixels, px};

    pub const DISPLAY: Pixels = px(30.0);
    pub const HERO: Pixels = px(56.0);
    pub const FIGURE: Pixels = px(28.0);
    pub const TITLE: Pixels = px(15.0);
    pub const BODY: Pixels = px(14.0);
    pub const LABEL: Pixels = px(13.0);
    pub const CAPTION: Pixels = px(13.0);
}
