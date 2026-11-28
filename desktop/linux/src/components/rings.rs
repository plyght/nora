//! Ring shapes: the concentric score rings and the shared arc band with gently
//! rounded (not pill) ends, ported from the iPhone app's `ArcBand`.

use std::f32::consts::{FRAC_PI_2, TAU};

use gpui::{
    AnyElement, Bounds, FontWeight, Hsla, IntoElement, ParentElement, PathBuilder, Pixels, Point,
    SharedString, Styled, Window, canvas, div, point, px,
};

use crate::theme::{Theme, tabular, text};

/// A small single score ring with its number inside, for page heroes.
pub fn score_badge(
    t: &Theme,
    value: f64,
    color: Hsla,
    caption: &'static str,
    key: SharedString,
    reduce_motion: bool,
) -> AnyElement {
    const SIZE: f32 = 64.0;
    const BAND: f32 = 6.0;
    let track = t.track(color);
    let ring = super::reveal(
        div().size(px(SIZE)).flex_none(),
        key,
        900,
        reduce_motion,
        move |el, delta| {
            el.child(
                canvas(
                    move |_, _, _| (),
                    move |bounds: Bounds<Pixels>, _, window, _| {
                        let center = bounds.center();
                        paint_annulus(window, center, SIZE / 2.0, BAND, track);
                        let end = (((value / 100.0) as f32).clamp(0.0, 1.0) * delta).max(0.004);
                        paint_arc_band(window, center, SIZE / 2.0, BAND, 0.0, end, color);
                    },
                )
                .size(px(SIZE)),
            )
        },
    );
    div()
        .flex()
        .flex_col()
        .items_center()
        .gap(px(6.0))
        .flex_none()
        .child(
            div().relative().size(px(SIZE)).child(ring).child(
                div()
                    .absolute()
                    .inset_0()
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_size(px(19.0))
                    .font_weight(FontWeight::SEMIBOLD)
                    .font_features(tabular())
                    .text_color(t.text)
                    .child(format!("{value:.0}")),
            ),
        )
        .child(
            div()
                .text_size(text::CAPTION)
                .text_color(t.text_secondary)
                .child(caption),
        )
        .into_any_element()
}

/// Fills the section of a ring band between `start` and `end` (fractions of a turn,
/// clockwise from 12 o'clock). `outer` is the outer radius, `thickness` the band width.
pub fn paint_arc_band(
    window: &mut Window,
    center: Point<Pixels>,
    outer: f32,
    thickness: f32,
    start: f32,
    end: f32,
    color: Hsla,
) {
    let span = end - start;
    if span <= 0.0005 {
        return;
    }
    let inner = (outer - thickness).max(1.0);
    let origin = -FRAC_PI_2;
    let a0 = origin + start * TAU;
    let a1 = origin + end * TAU;
    // Corner radius 30 % of the band, shrunk for short segments so corners never overlap.
    let arc_length = span * TAU * inner;
    let k = (thickness * 0.3).min(arc_length / 2.2).min(thickness / 2.0);
    let co = k / outer;
    let ci = k / inner;
    let at = |radius: f32, angle: f32| {
        point(
            center.x + px(radius * angle.cos()),
            center.y + px(radius * angle.sin()),
        )
    };
    let mut path = PathBuilder::fill();
    path.move_to(at(outer, a0 + co));
    arc(&mut path, &at, outer, a0 + co, a1 - co);
    path.curve_to(at(outer - k, a1), at(outer, a1));
    path.line_to(at(inner + k, a1));
    path.curve_to(at(inner, a1 - ci), at(inner, a1));
    arc(&mut path, &at, inner, a1 - ci, a0 + ci);
    path.curve_to(at(inner + k, a0), at(inner, a0));
    path.line_to(at(outer - k, a0));
    path.curve_to(at(outer, a0 + co), at(outer, a0));
    path.close();
    if let Ok(path) = path.build() {
        window.paint_path(path, color);
    }
}

/// A full ring (no ends), for tracks.
pub fn paint_annulus(
    window: &mut Window,
    center: Point<Pixels>,
    outer: f32,
    thickness: f32,
    color: Hsla,
) {
    let inner = (outer - thickness).max(1.0);
    let at = |radius: f32, angle: f32| {
        point(
            center.x + px(radius * angle.cos()),
            center.y + px(radius * angle.sin()),
        )
    };
    let mut path = PathBuilder::fill();
    path.move_to(at(outer, 0.0));
    arc(&mut path, &at, outer, 0.0, TAU);
    path.close();
    path.move_to(at(inner, 0.0));
    arc(&mut path, &at, inner, TAU, 0.0);
    path.close();
    if let Ok(path) = path.build() {
        window.paint_path(path, color);
    }
}

fn arc(
    path: &mut PathBuilder,
    at: &impl Fn(f32, f32) -> Point<Pixels>,
    radius: f32,
    from: f32,
    to: f32,
) {
    let steps = (((to - from).abs() * radius) / 3.0)
        .ceil()
        .clamp(2.0, 720.0) as usize;
    for step in 1..=steps {
        let angle = from + (to - from) * step as f32 / steps as f32;
        path.line_to(at(radius, angle));
    }
}

pub struct RingValue {
    pub fraction: Option<f32>,
    pub color: Hsla,
    pub track: Hsla,
    pub dimmed: bool,
}

/// Concentric score rings, outermost first. `shown` (0…1) animates the sweep.
pub fn score_rings(rings: Vec<RingValue>, size: f32, shown: f32) -> impl IntoElement {
    canvas(
        move |_, _, _| (),
        move |bounds: Bounds<Pixels>, _, window, _| {
            let center = bounds.center();
            let band = size * 0.075;
            let gap = size * 0.022;
            for (index, ring) in rings.iter().enumerate() {
                let outer = size / 2.0 - index as f32 * (band + gap);
                paint_annulus(window, center, outer, band, ring.track);
                if let Some(fraction) = ring.fraction {
                    let end = (fraction.clamp(0.0, 1.0) * shown).max(0.004);
                    let color = if ring.dimmed {
                        ring.color.opacity(0.72)
                    } else {
                        ring.color
                    };
                    paint_arc_band(window, center, outer, band, 0.0, end, color);
                }
            }
        },
    )
    .size(px(size))
    .flex_none()
}
