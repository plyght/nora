//! Small, reusable building blocks. Everything takes the [`Theme`] explicitly so
//! components stay plain functions.

pub mod charts;
pub mod qr;
pub mod rings;
pub mod text_input;

use std::time::Duration;

use gpui::{
    Animation, AnimationExt as _, AnyElement, App, ClickEvent, Div, ElementId, FontWeight, Hsla,
    IntoElement, ParentElement, SharedString, Stateful, Styled, Transformation, Window, div,
    ease_out_quint, prelude::*, px, svg,
};

use crate::theme::{RADIUS_CARD, RADIUS_CONTROL, Theme, space, tabular, text};

/// Icons from Lucide (ISC), bundled in `assets/icons`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Icon {
    Today,
    Sleep,
    Activity,
    Trends,
    Live,
    Settings,
    ChevronLeft,
    ChevronRight,
    ChevronDown,
    Info,
    Phone,
    Bluetooth,
    HeartFilled,
    Sparkles,
}

impl Icon {
    pub fn path(self) -> &'static str {
        match self {
            Self::Today => "icons/sun.svg",
            Self::Sleep => "icons/moon.svg",
            Self::Activity => "icons/footprints.svg",
            Self::Trends => "icons/chart-spline.svg",
            Self::Live => "icons/heart.svg",
            Self::Settings => "icons/settings.svg",
            Self::ChevronLeft => "icons/chevron-left.svg",
            Self::ChevronRight => "icons/chevron-right.svg",
            Self::ChevronDown => "icons/chevron-down.svg",
            Self::Info => "icons/info.svg",
            Self::Phone => "icons/smartphone.svg",
            Self::Bluetooth => "icons/bluetooth.svg",
            Self::HeartFilled => "icons/heart-filled.svg",
            Self::Sparkles => "icons/sparkles.svg",
        }
    }
}

pub fn icon(icon: Icon, size: f32, color: Hsla) -> gpui::Svg {
    svg()
        .path(icon.path())
        .size(px(size))
        .flex_none()
        .text_color(color)
}

/// A surface card: the one container shape in the app.
pub fn card(t: &Theme) -> Div {
    div()
        .flex()
        .flex_col()
        .bg(t.surface)
        .border_1()
        .border_color(t.hairline)
        .rounded(RADIUS_CARD)
        .p(space(3.0))
        .gap(space(2.0))
        .min_w_0()
}

/// Card heading with an optional trailing accessory (a control or a quiet value).
pub fn card_header(
    t: &Theme,
    title: impl Into<SharedString>,
    accessory: Option<AnyElement>,
) -> Div {
    div()
        .flex()
        .items_center()
        .justify_between()
        .gap(space(2.0))
        .min_h(px(28.0))
        .child(
            div()
                .text_size(text::TITLE)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(t.text)
                .child(title.into()),
        )
        .children(accessory)
}

pub fn caption(t: &Theme, value: impl Into<SharedString>) -> Div {
    div()
        .text_size(text::CAPTION)
        .font_weight(FontWeight::MEDIUM)
        .text_color(t.text_secondary)
        .child(value.into())
}

pub fn label(t: &Theme, value: impl Into<SharedString>) -> Div {
    div()
        .text_size(text::LABEL)
        .font_weight(FontWeight::MEDIUM)
        .text_color(t.text_secondary)
        .child(value.into())
}

pub fn body(t: &Theme, value: impl Into<SharedString>) -> Div {
    div()
        .text_size(text::BODY)
        .line_height(px(21.0))
        .text_color(t.text_secondary)
        .child(value.into())
}

/// A number with its unit, in tabular figures. The unit sits on the baseline, quieter.
pub fn figure(
    t: &Theme,
    value: impl Into<SharedString>,
    unit: Option<&str>,
    size: gpui::Pixels,
    color: Hsla,
) -> Div {
    div()
        .flex()
        .items_baseline()
        .gap(px(4.0))
        .child(
            div()
                .text_size(size)
                .line_height(size * 1.1)
                .font_weight(FontWeight::SEMIBOLD)
                .font_features(tabular())
                .text_color(color)
                .child(value.into()),
        )
        .when_some(unit.filter(|unit| !unit.is_empty()), |this, unit| {
            this.child(
                div()
                    .text_size(text::LABEL)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(t.text_secondary)
                    .child(SharedString::from(unit.to_owned())),
            )
        })
}

/// A labelled figure for grids of vitals.
pub fn tile(
    t: &Theme,
    name: &str,
    value: String,
    unit: &str,
    accent: Hsla,
    footnote: Option<String>,
) -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(6.0))
        .min_w_0()
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(8.0))
                .child(div().size(px(6.0)).rounded_full().bg(accent))
                .child(label(t, name.to_owned())),
        )
        .child(figure(t, value, Some(unit), text::FIGURE, t.text))
        .when_some(footnote, |this, note| this.child(caption(t, note)))
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ButtonKind {
    Primary,
    Secondary,
    Quiet,
}

pub fn button(
    t: &Theme,
    id: impl Into<ElementId>,
    title: impl Into<SharedString>,
    kind: ButtonKind,
    enabled: bool,
    on_click: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    let (bg, fg, hover) = match kind {
        ButtonKind::Primary => (t.text, t.canvas, t.text.opacity(0.88)),
        ButtonKind::Secondary => (t.selected(), t.text, t.selected().blend(t.wash(0.06))),
        ButtonKind::Quiet => (gpui::transparent_black(), t.text_secondary, t.wash(0.06)),
    };
    div()
        .id(id.into())
        .flex()
        .flex_none()
        .items_center()
        .justify_center()
        .h(px(32.0))
        .px(px(14.0))
        .rounded(RADIUS_CONTROL)
        .bg(bg)
        .text_size(text::LABEL)
        .font_weight(FontWeight::MEDIUM)
        .text_color(fg)
        .child(title.into())
        .when(enabled, |this| {
            this.cursor_pointer()
                .hover(move |style| style.bg(hover))
                .on_click(on_click)
        })
        .when(!enabled, |this| this.opacity(0.45))
}

/// A compact segmented control for filters (never used for navigation).
pub fn segmented<T: Copy + PartialEq + 'static>(
    t: &Theme,
    id: &'static str,
    options: &[(T, &'static str)],
    selected: T,
    on_select: impl Fn(T, &mut Window, &mut App) + Clone + 'static,
) -> Div {
    let t = *t;
    div()
        .flex()
        .flex_none()
        .p(px(2.0))
        .gap(px(2.0))
        .rounded(RADIUS_CONTROL)
        .bg(t.selected())
        .children(options.iter().enumerate().map(|(index, (value, title))| {
            let value = *value;
            let active = value == selected;
            let on_select = on_select.clone();
            div()
                .id((id, index))
                .h(px(26.0))
                .px(px(10.0))
                .flex()
                .items_center()
                .rounded(px(6.0))
                .text_size(text::CAPTION)
                .font_weight(FontWeight::MEDIUM)
                .text_color(if active { t.text } else { t.text_secondary })
                .when(active, |this| this.bg(t.surface).shadow_sm())
                .when(!active, |this| {
                    this.cursor_pointer()
                        .hover(move |style| style.text_color(t.text_secondary))
                })
                .on_click(move |_, window, cx| on_select(value, window, cx))
                .child(*title)
        }))
}

/// An on/off switch.
pub fn switch(
    t: &Theme,
    id: impl Into<ElementId>,
    on: bool,
    on_toggle: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    div()
        .id(id.into())
        .flex_none()
        .w(px(36.0))
        .h(px(20.0))
        .p(px(2.0))
        .rounded_full()
        .cursor_pointer()
        .bg(if on { t.readiness } else { t.raised })
        .border_1()
        .border_color(if on {
            gpui::transparent_black()
        } else {
            t.hairline
        })
        .flex()
        .when(on, |this| this.justify_end())
        .child(
            div()
                .size(px(14.0))
                .rounded_full()
                .bg(if on { t.canvas } else { t.text_secondary }),
        )
        .on_click(on_toggle)
}

/// A settings row: label (and an optional quiet detail) on the left, a value or control on the right.
pub fn row(t: &Theme, name: impl Into<SharedString>, detail: Option<String>) -> Div {
    div()
        .flex()
        .items_center()
        .justify_between()
        .gap(space(2.0))
        .min_h(px(44.0))
        .py(px(6.0))
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(2.0))
                .min_w_0()
                .flex_1()
                .child(
                    div()
                        .text_size(text::BODY)
                        .text_color(t.text)
                        .child(name.into()),
                )
                .when_some(detail, |this, detail| {
                    this.child(
                        div()
                            .text_size(text::LABEL)
                            .line_height(px(18.0))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(t.text_secondary)
                            .child(detail),
                    )
                }),
        )
}

pub fn value_text(t: &Theme, value: impl Into<SharedString>) -> Div {
    div()
        .flex_none()
        .text_size(text::BODY)
        .font_features(tabular())
        .text_color(t.text_secondary)
        .child(value.into())
}

pub fn divider(t: &Theme) -> Div {
    div().h(px(1.0)).w_full().flex_none().bg(t.hairline)
}

/// A disclosure header ("Advanced", "Enter details manually").
pub fn disclosure(
    t: &Theme,
    id: impl Into<ElementId>,
    title: impl Into<SharedString>,
    open: bool,
    reduce_motion: bool,
    on_toggle: impl Fn(&ClickEvent, &mut Window, &mut App) + 'static,
) -> Stateful<Div> {
    let id = id.into();
    let chevron = icon(Icon::ChevronDown, 14.0, t.text_tertiary);
    let chevron = if open {
        chevron.with_transformation(Transformation::rotate(gpui::radians(0.0)))
    } else {
        chevron.with_transformation(Transformation::rotate(gpui::radians(
            -std::f32::consts::FRAC_PI_2,
        )))
    };
    let _ = reduce_motion;
    div()
        .id(id)
        .flex()
        .items_center()
        .gap(px(6.0))
        .h(px(32.0))
        .cursor_pointer()
        .text_size(text::LABEL)
        .font_weight(FontWeight::MEDIUM)
        .text_color(t.text_secondary)
        .hover({
            let color = t.text;
            move |style| style.text_color(color)
        })
        .child(chevron)
        .child(title.into())
        .on_click(on_toggle)
}

/// A calm empty state inside a card.
pub fn empty(t: &Theme, icon_kind: Icon, title: &str, message: &str) -> Div {
    card(t)
        .items_center()
        .py(space(6.0))
        .gap(space(1.0))
        .child(
            div()
                .size(px(40.0))
                .rounded_full()
                .bg(t.raised)
                .flex()
                .items_center()
                .justify_center()
                .mb(space(1.0))
                .child(icon(icon_kind, 18.0, t.text_secondary)),
        )
        .child(
            div()
                .text_size(text::TITLE)
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(t.text)
                .child(title.to_owned()),
        )
        .child(
            div()
                .max_w(px(360.0))
                .text_center()
                .text_size(text::LABEL)
                .line_height(px(19.0))
                .text_color(t.text_secondary)
                .child(message.to_owned()),
        )
}

/// A quiet inline status line (offline, stale data). Never red.
pub fn notice(t: &Theme, message: impl Into<SharedString>) -> Div {
    div()
        .flex()
        .items_center()
        .gap(px(8.0))
        .text_size(text::LABEL)
        .font_weight(FontWeight::MEDIUM)
        .text_color(t.text_secondary)
        .child(icon(Icon::Info, 14.0, t.text_secondary))
        .child(message.into())
}

/// Thin contributor bar: label and value above, a 4 px bar below.
pub fn contributor(
    t: &Theme,
    name: &str,
    value: &str,
    quality: f64,
    color: Hsla,
    shown: f32,
) -> Div {
    let fraction = (quality.clamp(0.0, 1.0) as f32 * shown).max(0.015);
    div()
        .flex()
        .flex_col()
        .gap(px(7.0))
        .child(
            div()
                .flex()
                .justify_between()
                .gap(space(2.0))
                .child(
                    div()
                        .text_size(text::LABEL)
                        .text_color(t.text_secondary)
                        .child(name.to_owned()),
                )
                .child(
                    div()
                        .text_size(text::LABEL)
                        .font_features(tabular())
                        .text_color(t.text)
                        .child(value.to_owned()),
                ),
        )
        .child(
            div()
                .h(px(4.0))
                .w_full()
                .rounded(px(2.0))
                .bg(t.track(color))
                .child(
                    div()
                        .h_full()
                        .w(gpui::relative(fraction))
                        .rounded(px(2.0))
                        .bg(color),
                ),
        )
}

/// Runs `animate` over `duration` (eased), or straight to the end with reduced motion.
pub fn reveal<E: IntoElement + 'static>(
    element: E,
    id: impl Into<ElementId>,
    duration_ms: u64,
    reduce_motion: bool,
    animate: impl Fn(E, f32) -> E + 'static,
) -> AnyElement {
    if reduce_motion {
        animate(element, 1.0).into_any_element()
    } else {
        element
            .with_animation(
                id.into(),
                Animation::new(Duration::from_millis(duration_ms)).with_easing(ease_out_quint()),
                animate,
            )
            .into_any_element()
    }
}

/// A figure that eases in when its value changes (fade and a 4 px rise).
pub fn changing(element: Div, key: SharedString, reduce_motion: bool) -> AnyElement {
    reveal(
        element,
        ElementId::Name(key),
        360,
        reduce_motion,
        |el, delta| el.opacity(0.25 + 0.75 * delta).mt(px(4.0 * (1.0 - delta))),
    )
}
