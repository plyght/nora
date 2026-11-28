//! Charts: a smoothed line chart with a real time axis, a bar chart and the hypnogram.
//!
//! Plots are painted on a canvas; axis labels are ordinary text laid over it so they
//! use the same font and colours as everything else.

use std::{cell::RefCell, collections::HashMap};

use gpui::{
    Bounds, Corners, Div, FontWeight, Hsla, InteractiveElement, IntoElement, ParentElement,
    PathBuilder, PathStyle, Pixels, Point, SharedString, StatefulInteractiveElement, StrokeOptions,
    Styled, Window, canvas, div, fill, point, px, relative, size,
};
use lyon::tessellation::{LineCap, LineJoin};

use crate::theme::{Theme, tabular, text};

const Y_GUTTER: f32 = 36.0;
const X_AXIS: f32 = 22.0;

pub struct LineSpec {
    pub series: Vec<Option<(f64, f64)>>,
    pub x_range: (f64, f64),
    pub color: Hsla,
    /// Gaps longer than this (in x units) break the line.
    pub gap: f64,
    pub height: f32,
    pub x_labels: Vec<(f64, String)>,
    pub minimum_span: f64,
    /// A dashed reference line (baseline / average).
    pub reference: Option<f64>,
    /// Mark the final point (e.g. "now").
    pub end_dot: bool,
    /// Shown inside the plot when there's nothing to draw.
    pub empty: &'static str,
    /// Formats y-axis ticks.
    pub decimals: usize,
    /// Smooth dense series; daily values are drawn straight with a dot per day.
    pub smooth: bool,
    pub dots: bool,
    /// Scrubbing: hover or drag across the chart to read any moment.
    pub scrub: Option<Scrub>,
}

/// How a scrubbed chart names itself and reads out a point.
pub struct Scrub {
    /// Unique per chart on screen (the hover position is kept under it).
    pub id: SharedString,
    pub unit: &'static str,
    /// One value per day (dates without a time) rather than through a day.
    pub daily: bool,
    /// Names for index-based x values (trends: one per day); empty when x is a time.
    pub names: Vec<String>,
}

impl Scrub {
    pub fn new(id: impl Into<SharedString>, unit: &'static str, daily: bool) -> Self {
        Self {
            id: id.into(),
            unit,
            daily,
            names: Vec::new(),
        }
    }

    pub fn named(mut self, names: Vec<String>) -> Self {
        self.names = names;
        self
    }
}

thread_local! {
    /// Where the pointer is over each scrubbed chart, as a fraction of its width.
    static HOVER: RefCell<HashMap<SharedString, f32>> = RefCell::new(HashMap::new());
    /// Each scrubbed chart's plot bounds from its last paint, to place the pointer.
    static PLOTS: RefCell<HashMap<SharedString, Bounds<Pixels>>> = RefCell::new(HashMap::new());
}

fn hover(id: &SharedString) -> Option<f32> {
    HOVER.with(|hover| hover.borrow().get(id).copied())
}

fn remember_plot(id: &SharedString, bounds: Bounds<Pixels>) {
    PLOTS.with(|plots| {
        plots.borrow_mut().insert(id.clone(), bounds);
    });
}

/// The plot area: tracks the pointer for scrubbing and lays the readout over it.
fn plot_area(
    t: &Theme,
    height: f32,
    plot: impl IntoElement,
    scrub: Option<&SharedString>,
    readout: Option<(f32, String)>,
) -> gpui::AnyElement {
    let base = div().relative().flex_1().h(px(height)).child(plot);
    let Some(id) = scrub.cloned() else {
        return base.into_any_element();
    };
    let leave = id.clone();
    let overlay = readout.map(|(fraction, label)| {
        // A small pill above the plot at the reading, kept inside the chart.
        div()
            .absolute()
            .top(px(-26.0))
            .left(relative(fraction.clamp(0.12, 0.88)))
            .ml(px(-70.0))
            .w(px(140.0))
            .flex()
            .justify_center()
            .child(
                div()
                    .px(px(8.0))
                    .py(px(3.0))
                    .rounded(px(8.0))
                    .bg(t.raised)
                    .text_size(px(12.0))
                    .font_weight(FontWeight::SEMIBOLD)
                    .font_features(tabular())
                    .text_color(t.text)
                    .child(label),
            )
    });
    base.id(id.clone())
        .children(overlay)
        .on_mouse_move(move |event, window, _| {
            let Some(bounds) = PLOTS.with(|plots| plots.borrow().get(&id).copied()) else {
                return;
            };
            if !bounds.contains(&event.position) && hover(&id).is_none() {
                return;
            }
            let fraction = ((event.position.x - bounds.left()) / bounds.size.width).clamp(0.0, 1.0);
            let changed = hover(&id).is_none_or(|old| (old - fraction).abs() > 0.002);
            if changed {
                HOVER.with(|hover| {
                    hover.borrow_mut().insert(id.clone(), fraction);
                });
                window.refresh();
            }
        })
        .on_hover(move |hovered, window, _| {
            if !*hovered {
                HOVER.with(|hover| {
                    hover.borrow_mut().remove(&leave);
                });
                window.refresh();
            }
        })
        .into_any_element()
}

fn moment(x: f64, daily: bool) -> String {
    use chrono::TimeZone;
    chrono::Local
        .timestamp_opt(x as i64, 0)
        .single()
        .map(|time| {
            if daily {
                time.format("%a %-d %b").to_string()
            } else {
                time.format("%-I:%M %p").to_string()
            }
        })
        .unwrap_or_default()
}

impl LineSpec {
    pub fn new(series: Vec<Option<(f64, f64)>>, x_range: (f64, f64), color: Hsla) -> Self {
        Self {
            series,
            x_range,
            color,
            gap: f64::INFINITY,
            height: 160.0,
            x_labels: Vec::new(),
            minimum_span: 10.0,
            reference: None,
            end_dot: false,
            empty: "No readings in this range",
            decimals: 0,
            smooth: true,
            dots: false,
            scrub: None,
        }
    }

    pub fn scrub(mut self, scrub: Scrub) -> Self {
        self.scrub = Some(scrub);
        self
    }
}

/// Averages a dense series into `step`-wide buckets (keeps gaps as gaps).
pub fn resample(series: &[Option<(f64, f64)>], step: f64) -> Vec<Option<(f64, f64)>> {
    let mut out: Vec<Option<(f64, f64)>> = Vec::new();
    let mut bucket: Option<(i64, f64, f64, u32)> = None;
    let flush = |bucket: &mut Option<(i64, f64, f64, u32)>, out: &mut Vec<Option<(f64, f64)>>| {
        if let Some((_, x, y, count)) = bucket.take() {
            out.push(Some((x / f64::from(count), y / f64::from(count))));
        }
    };
    for sample in series {
        match sample {
            Some((x, y)) => {
                let key = (x / step).floor() as i64;
                if bucket.is_some_and(|(current, ..)| current != key) {
                    flush(&mut bucket, &mut out);
                }
                let entry = bucket.get_or_insert((key, 0.0, 0.0, 0));
                entry.1 += x;
                entry.2 += y;
                entry.3 += 1;
            }
            None => {
                flush(&mut bucket, &mut out);
                out.push(None);
            }
        }
    }
    flush(&mut bucket, &mut out);
    out
}

/// "Nice" y ticks covering `[min, max]`: about three steps of 1, 2, 2.5 or 5 × 10ⁿ.
pub fn nice_ticks(min: f64, max: f64, minimum_span: f64) -> Vec<f64> {
    let (mut lo, mut hi) = (min, max);
    if hi - lo < minimum_span {
        let mid = (hi + lo) / 2.0;
        lo = mid - minimum_span / 2.0;
        hi = mid + minimum_span / 2.0;
    }
    let raw = (hi - lo) / 2.0;
    let magnitude = 10f64.powf(raw.log10().floor());
    let step = [1.0, 2.0, 2.5, 5.0, 10.0]
        .iter()
        .map(|factor| factor * magnitude)
        .find(|step| *step >= raw)
        .unwrap_or(10.0 * magnitude);
    let start = (lo / step).floor() * step;
    let end = (hi / step).ceil() * step;
    let mut ticks = Vec::new();
    let mut value = start;
    while value <= end + step * 0.001 && ticks.len() < 8 {
        ticks.push(value);
        value += step;
    }
    ticks
}

fn format_tick(value: f64, decimals: usize) -> String {
    let text = format!("{value:.decimals$}");
    if text.starts_with("-0") && value.abs() < 0.5 * 10f64.powi(-(decimals as i32)) {
        text[1..].to_owned()
    } else {
        text
    }
}

fn axis_text(t: &Theme, value: impl Into<SharedString>) -> Div {
    div()
        .text_size(px(12.0))
        .font_weight(FontWeight::MEDIUM)
        .line_height(px(16.0))
        .font_features(tabular())
        .text_color(t.text_secondary)
        .child(value.into())
}

/// X labels positioned at fractions of the plot width; the outermost hug the edges.
fn x_axis(t: &Theme, labels: Vec<(f32, String)>) -> Div {
    div()
        .flex()
        .child(
            div()
                .relative()
                .flex_1()
                .h(px(X_AXIS))
                .children(labels.into_iter().map(|(fraction, label)| {
                    let label_el = axis_text(t, label).absolute().top(px(6.0));
                    if fraction <= 0.03 {
                        label_el.left_0()
                    } else if fraction >= 0.97 {
                        label_el.right_0()
                    } else {
                        label_el
                            .left(relative(fraction))
                            .ml(px(-24.0))
                            .w(px(48.0))
                            .text_center()
                    }
                })),
        )
        .child(div().w(px(Y_GUTTER)).flex_none())
}

fn y_axis(
    t: &Theme,
    ticks: &[f64],
    lo: f64,
    hi: f64,
    height: f32,
    decimals: usize,
    suffix: &str,
) -> Div {
    div()
        .relative()
        .w(px(Y_GUTTER))
        .h(px(height))
        .flex_none()
        .children(ticks.iter().map(|tick| {
            let fraction = ((tick - lo) / (hi - lo)) as f32;
            axis_text(t, format!("{}{suffix}", format_tick(*tick, decimals)))
                .absolute()
                .left(px(10.0))
                .top(px((1.0 - fraction) * height - 8.0))
        }))
}

fn grid_lines(window: &mut Window, bounds: Bounds<Pixels>, fractions: &[f32], color: Hsla) {
    for fraction in fractions {
        let y = bounds.bottom() - bounds.size.height * *fraction;
        window.paint_quad(fill(
            Bounds::new(
                point(bounds.left(), y.floor()),
                size(bounds.size.width, px(1.0)),
            ),
            color,
        ));
    }
}

fn dashed_line(window: &mut Window, bounds: Bounds<Pixels>, fraction: f32, color: Hsla) {
    let y = (bounds.bottom() - bounds.size.height * fraction).floor();
    let mut x = bounds.left();
    while x < bounds.right() {
        let width = px(4.0).min(bounds.right() - x);
        window.paint_quad(fill(Bounds::new(point(x, y), size(width, px(1.5))), color));
        x += px(8.0);
    }
}

fn stroke(width: f32) -> PathBuilder {
    PathBuilder::stroke(px(width)).with_style(PathStyle::Stroke(
        StrokeOptions::default()
            .with_line_width(width)
            .with_line_join(LineJoin::Round)
            .with_line_cap(LineCap::Round),
    ))
}

fn dot(window: &mut Window, center: Point<Pixels>, radius: f32, color: Hsla) {
    window.paint_quad(
        fill(
            Bounds::new(
                point(center.x - px(radius), center.y - px(radius)),
                size(px(radius * 2.0), px(radius * 2.0)),
            ),
            color,
        )
        .corner_radii(px(radius)),
    );
}

/// Catmull-Rom smoothing through the points of one unbroken run.
fn smooth_run(path: &mut PathBuilder, run: &[Point<Pixels>]) {
    path.move_to(run[0]);
    if run.len() == 2 {
        path.line_to(run[1]);
        return;
    }
    for index in 0..run.len() - 1 {
        let p0 = run[index.saturating_sub(1)];
        let p1 = run[index];
        let p2 = run[index + 1];
        let p3 = run[(index + 2).min(run.len() - 1)];
        let tension = 1.0 / 6.0;
        let c1 = point(
            p1.x + (p2.x - p0.x) * tension,
            p1.y + (p2.y - p0.y) * tension,
        );
        let c2 = point(
            p2.x - (p3.x - p1.x) * tension,
            p2.y - (p3.y - p1.y) * tension,
        );
        // Keep the curve inside the vertical span of its two points (no overshoot bumps).
        let (low, high) = (p1.y.min(p2.y), p1.y.max(p2.y));
        let c1 = point(c1.x, c1.y.clamp(low, high));
        let c2 = point(c2.x, c2.y.clamp(low, high));
        path.cubic_bezier_to(p2, c1, c2);
    }
}

pub fn line_chart(t: &Theme, spec: LineSpec) -> Div {
    let (x0, x1) = spec.x_range;
    let visible: Vec<(f64, f64)> = spec
        .series
        .iter()
        .flatten()
        .copied()
        .filter(|(x, y)| (x0..=x1).contains(x) && y.is_finite())
        .collect();
    let height = spec.height;
    let labels: Vec<(f32, String)> = spec
        .x_labels
        .iter()
        .map(|(x, label)| (((x - x0) / (x1 - x0)) as f32, label.clone()))
        .collect();
    if visible.is_empty() || x1 <= x0 {
        return div()
            .flex()
            .flex_col()
            .child(
                div()
                    .h(px(height))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded(px(10.0))
                    .border_1()
                    .border_dashed()
                    .border_color(t.hairline)
                    .child(axis_text(t, spec.empty).text_size(text::LABEL)),
            )
            .child(x_axis(t, labels).mr(px(-Y_GUTTER)));
    }
    let (min, max) = visible
        .iter()
        .fold((f64::INFINITY, f64::NEG_INFINITY), |(lo, hi), (_, y)| {
            (lo.min(*y), hi.max(*y))
        });
    let (min, max) = match spec.reference {
        Some(reference) => (min.min(reference), max.max(reference)),
        None => (min, max),
    };
    let ticks = nice_ticks(min, max, spec.minimum_span);
    let lo = *ticks.first().unwrap_or(&min);
    let hi = ticks
        .last()
        .copied()
        .filter(|hi| *hi > lo)
        .unwrap_or(lo + 1.0);
    let color = spec.color;
    let surface = t.surface;
    // Readable, not a hairline: the iPhone's secondary text at 75%.
    let reference_color = t.text_secondary.opacity(0.75);
    let reference = spec
        .reference
        .map(|value| ((value - lo) / (hi - lo)) as f32);
    let gap = spec.gap;
    let end_dot = spec.end_dot;
    let smooth = spec.smooth;
    let dots = spec.dots;
    let series = spec.series;
    let scrub_id = spec.scrub.as_ref().map(|scrub| scrub.id.clone());
    // The reading under the pointer: the nearest sample to it.
    let scrubbed = spec.scrub.as_ref().and_then(|scrub| {
        let fraction = hover(&scrub.id)?;
        let target = x0 + (x1 - x0) * f64::from(fraction);
        visible
            .iter()
            .min_by(|a, b| (a.0 - target).abs().total_cmp(&(b.0 - target).abs()))
            .copied()
    });
    let readout = spec.scrub.as_ref().zip(scrubbed).map(|(scrub, (x, y))| {
        let value = format!("{y:.prec$}", prec = spec.decimals);
        let unit = if scrub.unit.is_empty() {
            String::new()
        } else {
            format!(" {}", scrub.unit)
        };
        (
            ((x - x0) / (x1 - x0)) as f32,
            format!(
                "{value}{unit} · {}",
                if scrub.names.is_empty() {
                    moment(x, scrub.daily)
                } else {
                    scrub
                        .names
                        .get(x.round() as usize)
                        .cloned()
                        .unwrap_or_default()
                }
            ),
        )
    });
    let cursor = t.text_secondary;
    let paint_id = scrub_id.clone();
    let plot = canvas(
        move |_, _, _| (),
        move |bounds, _, window, _| {
            if let Some(id) = &paint_id {
                remember_plot(id, bounds);
            }
            if let Some(reference) = reference {
                dashed_line(window, bounds, reference, reference_color);
            }
            let to_point = |(x, y): (f64, f64)| {
                point(
                    bounds.left() + bounds.size.width * ((x - x0) / (x1 - x0)) as f32,
                    bounds.bottom() - bounds.size.height * ((y - lo) / (hi - lo)) as f32,
                )
            };
            let mut runs: Vec<Vec<Point<Pixels>>> = Vec::new();
            let mut current: Vec<Point<Pixels>> = Vec::new();
            let mut previous_x: Option<f64> = None;
            for sample in &series {
                match sample {
                    Some((x, y)) if (x0..=x1).contains(x) && y.is_finite() => {
                        if previous_x.is_some_and(|previous| x - previous > gap) {
                            runs.push(std::mem::take(&mut current));
                        }
                        current.push(to_point((*x, *y)));
                        previous_x = Some(*x);
                    }
                    _ => {
                        runs.push(std::mem::take(&mut current));
                        previous_x = None;
                    }
                }
            }
            runs.push(current);
            let mut path = stroke(2.0);
            let mut any = false;
            for run in runs.iter().filter(|run| !run.is_empty()) {
                if run.len() == 1 {
                    dot(window, run[0], 2.0, color);
                } else {
                    if smooth {
                        smooth_run(&mut path, run);
                    } else {
                        path.move_to(run[0]);
                        for point in &run[1..] {
                            path.line_to(*point);
                        }
                    }
                    any = true;
                }
            }
            if any && let Ok(path) = path.build() {
                window.paint_path(path, color);
            }
            if dots {
                for point in runs.iter().flatten() {
                    dot(window, *point, 3.5, surface);
                    dot(window, *point, 2.5, color);
                }
            }
            if end_dot && let Some(last) = runs.iter().rev().find_map(|run| run.last()) {
                dot(window, *last, 5.0, surface);
                dot(window, *last, 3.5, color);
            }
            // Scrubbing: a cursor down the plot and a ringed dot on the reading.
            if let Some(reading) = scrubbed {
                let at = to_point(reading);
                window.paint_quad(fill(
                    Bounds::new(
                        point(at.x - px(0.75), bounds.top()),
                        size(px(1.5), bounds.size.height),
                    ),
                    cursor,
                ));
                dot(window, at, 6.0, surface);
                dot(window, at, 4.0, color);
            }
        },
    )
    .size_full();
    div()
        .flex()
        .flex_col()
        .child(
            div()
                .flex()
                .child(plot_area(t, height, plot, scrub_id.as_ref(), readout))
                .child(y_axis(t, &ticks, lo, hi, height, spec.decimals, "")),
        )
        .child(x_axis(t, labels))
}

pub struct BarSpec {
    pub values: Vec<Option<f64>>,
    pub color: Hsla,
    pub height: f32,
    pub x_labels: Vec<(usize, String)>,
    pub reference: Option<f64>,
    pub highlight_last: bool,
    pub decimals: usize,
    pub zero_based: bool,
    /// Hide the numeric y-axis when the values have no meaningful unit.
    pub y_axis: bool,
    pub y_suffix: &'static str,
    /// Scrubbing: hover a bar to read it; `labels` names each bar in the readout.
    pub scrub: Option<(Scrub, Vec<String>)>,
}

pub fn bar_chart(t: &Theme, spec: BarSpec) -> Div {
    let count = spec.values.len().max(1);
    let present: Vec<f64> = spec.values.iter().flatten().copied().collect();
    let height = spec.height;
    let labels: Vec<(f32, String)> = spec
        .x_labels
        .iter()
        .map(|(index, label)| ((*index as f32 + 0.5) / count as f32, label.clone()))
        .collect();
    let (mut min, mut max) = present
        .iter()
        .fold((f64::INFINITY, f64::NEG_INFINITY), |(lo, hi), value| {
            (lo.min(*value), hi.max(*value))
        });
    if present.is_empty() {
        (min, max) = (0.0, 1.0);
    }
    if let Some(reference) = spec.reference {
        min = min.min(reference);
        max = max.max(reference);
    }
    if spec.zero_based {
        min = min.min(0.0);
    } else {
        let pad = ((max - min) * 0.35).max(1.0);
        min -= pad;
    }
    let ticks = nice_ticks(min, max, 1.0);
    let lo = *ticks.first().unwrap_or(&min);
    let hi = if spec.y_axis {
        ticks
            .last()
            .copied()
            .filter(|hi| *hi > lo)
            .unwrap_or(lo + 1.0)
    } else {
        // No axis to line up with: the tallest bar uses the full height.
        (max * 1.04).max(lo + 1.0)
    };
    let values = spec.values;
    let color = spec.color;
    let quiet = color.opacity(0.55);
    let hairline = t.hairline;
    let reference_color = t.text_secondary.opacity(0.75);
    let reference = spec
        .reference
        .map(|value| ((value - lo) / (hi - lo)) as f32);
    let highlight_last = spec.highlight_last;
    let zero_skip = spec.zero_based;
    let scrub_id = spec.scrub.as_ref().map(|(scrub, _)| scrub.id.clone());
    let scrubbed = spec.scrub.as_ref().and_then(|(scrub, _)| {
        let fraction = hover(&scrub.id)?;
        let index = ((fraction * count as f32) as usize).min(count - 1);
        values
            .get(index)
            .copied()
            .flatten()
            .map(|value| (index, value))
    });
    let readout = spec
        .scrub
        .as_ref()
        .zip(scrubbed)
        .map(|((scrub, names), (index, value))| {
            let unit = if scrub.unit.is_empty() {
                String::new()
            } else {
                format!(" {}", scrub.unit)
            };
            let name = names.get(index).cloned().unwrap_or_default();
            (
                (index as f32 + 0.5) / count as f32,
                format!("{}{unit} · {name}", crate::health::grouped(value)),
            )
        });
    let scrubbed_index = scrubbed.map(|(index, _)| index);
    let paint_id = scrub_id.clone();
    let plot = canvas(
        move |_, _, _| (),
        move |bounds, _, window, _| {
            if let Some(id) = &paint_id {
                remember_plot(id, bounds);
            }
            // Only the zero line under the bars; no gridlines (as on iPhone).
            grid_lines(window, bounds, &[0.0], hairline);
            let slot = bounds.size.width / count as f32;
            let width = (slot * 0.58).min(px(28.0)).max(px(2.0));
            let last = values.iter().rposition(Option::is_some);
            for (index, value) in values.iter().enumerate() {
                let Some(value) = value.filter(|value| *value > lo || !zero_skip) else {
                    continue;
                };
                let fraction = (((value - lo) / (hi - lo)) as f32).clamp(0.0, 1.0);
                let bar_height = (bounds.size.height * fraction).max(px(2.0));
                let x = bounds.left() + slot * index as f32 + (slot - width) / 2.0;
                let radius = (width / 2.0).min(px(3.0));
                window.paint_quad(
                    fill(
                        Bounds::new(
                            point(x, bounds.bottom() - bar_height),
                            size(width, bar_height),
                        ),
                        // While scrubbing, the bar under the pointer is the bright one.
                        if scrubbed_index
                            .map_or(!highlight_last || Some(index) == last, |at| at == index)
                        {
                            color
                        } else {
                            quiet
                        },
                    )
                    .corner_radii(Corners {
                        top_left: radius,
                        top_right: radius,
                        bottom_left: px(0.0),
                        bottom_right: px(0.0),
                    }),
                );
            }
            if let Some(reference) = reference {
                dashed_line(window, bounds, reference, reference_color);
            }
        },
    )
    .size_full();
    div()
        .flex()
        .flex_col()
        .child(
            div()
                .flex()
                .child(plot_area(t, height, plot, scrub_id.as_ref(), readout))
                .child(if spec.y_axis {
                    y_axis(t, &ticks, lo, hi, height, spec.decimals, spec.y_suffix)
                } else {
                    div().w(px(Y_GUTTER)).flex_none()
                }),
        )
        .child(x_axis(t, labels))
}

/// Sleep stages over the night: four lanes (Awake, REM, Light, Deep) with a time axis.
/// `stages` holds one entry per 30-second epoch: 1 deep, 2 light, 3 REM, 4 awake.
pub fn hypnogram(
    t: &Theme,
    stages: Vec<u8>,
    start_unix: f64,
    end_unix: f64,
    x_labels: Vec<(f64, String)>,
) -> Div {
    const LANE: f32 = 30.0;
    const GUTTER: f32 = 62.0;
    let lanes = [
        ("Awake", t.stage_awake),
        ("REM", t.stage_rem),
        ("Light", t.stage_light),
        ("Deep", t.stage_deep),
    ];
    let colors = lanes.map(|(_, color)| color);
    let span = (end_unix - start_unix).max(1.0);
    let epochs = stages.len().max(1);
    let plot = canvas(
        move |_, _, _| (),
        move |bounds, _, window, _| {
            let epoch_width = bounds.size.width / epochs as f32;
            let lane_of = |stage: u8| match stage {
                4 => Some(0usize),
                3 => Some(1),
                2 => Some(2),
                1 => Some(3),
                _ => None,
            };
            let mut index = 0;
            let mut previous: Option<(usize, Pixels)> = None;
            while index < stages.len() {
                let stage = stages[index];
                let end = (index + 1..stages.len())
                    .find(|next| stages[*next] != stage)
                    .unwrap_or(stages.len());
                if let Some(lane) = lane_of(stage) {
                    let x = bounds.left() + epoch_width * index as f32;
                    let width = (epoch_width * (end - index) as f32).max(px(1.5));
                    let block = px(LANE * 0.56);
                    let top = bounds.top() + px(LANE * lane as f32) + (px(LANE) - block) / 2.0;
                    if let Some((previous_lane, previous_top)) = previous
                        && previous_lane != lane
                    {
                        let (from, to) = if previous_top < top {
                            (previous_top + block / 2.0, top + block / 2.0)
                        } else {
                            (top + block / 2.0, previous_top + block / 2.0)
                        };
                        window.paint_quad(fill(
                            Bounds::new(point(x - px(0.5), from), size(px(1.0), to - from)),
                            colors[lane].opacity(0.35),
                        ));
                    }
                    window.paint_quad(
                        fill(Bounds::new(point(x, top), size(width, block)), colors[lane])
                            .corner_radii(px(3.0).min(width / 2.0)),
                    );
                    previous = Some((lane, top));
                } else {
                    previous = None;
                }
                index = end;
            }
        },
    )
    .size_full();
    let labels: Vec<(f32, String)> = x_labels
        .into_iter()
        .map(|(unix, label)| (((unix - start_unix) / span) as f32, label))
        .collect();
    div()
        .flex()
        .flex_col()
        .child(
            div()
                .flex()
                .child(div().w(px(GUTTER)).flex_none().flex().flex_col().children(
                    lanes.iter().map(|(name, color)| {
                        div()
                            .h(px(LANE))
                            .flex()
                            .items_center()
                            .gap(px(6.0))
                            .child(div().size(px(6.0)).rounded_full().bg(*color))
                            .child(axis_text(t, *name))
                    }),
                ))
                .child(div().relative().flex_1().h(px(LANE * 4.0)).child(plot)),
        )
        .child(
            div()
                .flex()
                .child(div().w(px(GUTTER)).flex_none())
                .child(x_axis(t, labels).flex_1().mr(px(-Y_GUTTER))),
        )
}
