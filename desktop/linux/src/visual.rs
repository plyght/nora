use eframe::egui::{
    self, Align2, Color32, FontId, Frame, Pos2, Rect, Response, Shape, Stroke, Ui, Vec2, pos2, vec2,
};

use crate::health::{BATTERY_HISTORY_SECS, BatteryReading, battery_timestamp};

pub const CANVAS: Color32 = Color32::from_rgb(16, 17, 24);
pub const SURFACE: Color32 = Color32::from_rgb(27, 29, 39);
pub const LINE: Color32 = Color32::from_rgb(48, 51, 65);
pub const TEXT: Color32 = Color32::from_rgb(244, 240, 248);
pub const SECONDARY: Color32 = Color32::from_rgb(172, 171, 190);
pub const HEART: Color32 = Color32::from_rgb(250, 137, 159);
pub const SLEEP: Color32 = Color32::from_rgb(162, 158, 250);
pub const ACTIVITY: Color32 = Color32::from_rgb(121, 212, 179);
pub const READINESS: Color32 = Color32::from_rgb(228, 191, 141);

#[derive(Clone, Copy)]
pub enum Finish {
    Silver,
    Gold,
    Rose,
    Black,
    Titanium,
    CeramicWhite,
    CeramicNavy,
    CeramicGreen,
    CeramicPink,
}

impl Finish {
    pub const VALUES: [Self; 9] = [
        Self::Silver,
        Self::Gold,
        Self::Rose,
        Self::Black,
        Self::Titanium,
        Self::CeramicWhite,
        Self::CeramicNavy,
        Self::CeramicGreen,
        Self::CeramicPink,
    ];

    pub fn title(self) -> &'static str {
        match self {
            Self::Silver => "Silver",
            Self::Gold => "Gold",
            Self::Rose => "Rose gold",
            Self::Black => "Stealth",
            Self::Titanium => "Titanium",
            Self::CeramicWhite => "Ceramic white",
            Self::CeramicNavy => "Ceramic navy",
            Self::CeramicGreen => "Ceramic green",
            Self::CeramicPink => "Ceramic pink",
        }
    }

    pub fn color(self) -> Color32 {
        match self {
            Self::Silver => Color32::from_rgb(192, 202, 221),
            Self::Gold => Color32::from_rgb(230, 184, 111),
            Self::Rose => Color32::from_rgb(227, 165, 151),
            Self::Black => Color32::from_rgb(127, 137, 158),
            Self::Titanium => Color32::from_rgb(197, 193, 181),
            Self::CeramicWhite => Color32::from_rgb(235, 232, 230),
            Self::CeramicNavy => Color32::from_rgb(122, 141, 200),
            Self::CeramicGreen => Color32::from_rgb(124, 180, 163),
            Self::CeramicPink => Color32::from_rgb(216, 157, 178),
        }
    }
}

pub fn install(context: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.panel_fill = CANVAS;
    visuals.override_text_color = Some(TEXT);
    visuals.window_fill = SURFACE;
    visuals.faint_bg_color = SURFACE;
    visuals.extreme_bg_color = CANVAS;
    visuals.selection.bg_fill = Color32::from_rgb(82, 67, 132);
    visuals.widgets.noninteractive.bg_stroke = Stroke::new(1.0, LINE);
    visuals.widgets.inactive.bg_fill = SURFACE;
    visuals.widgets.hovered.bg_fill = Color32::from_rgb(47, 46, 63);
    visuals.widgets.active.bg_fill = Color32::from_rgb(66, 59, 96);
    context.set_theme(egui::Theme::Dark);
    context.set_visuals(visuals);
    context.global_style_mut(|style| {
        style.spacing.item_spacing = vec2(10.0, 9.0);
        style.spacing.button_padding = vec2(12.0, 8.0);
    });
}

pub fn card(ui: &mut Ui, content: impl FnOnce(&mut Ui)) {
    Frame::new()
        .fill(SURFACE)
        .stroke(Stroke::new(1.0, LINE))
        .corner_radius(17)
        .inner_margin(16)
        .show(ui, |ui| {
            ui.set_min_width(ui.available_width());
            content(ui);
        });
}

pub fn section(ui: &mut Ui, title: &str) {
    ui.label(egui::RichText::new(title).size(17.0).strong());
}

pub fn hint(ui: &mut Ui, label: impl Into<String>) {
    ui.label(egui::RichText::new(label.into()).color(SECONDARY));
}

pub fn ring(
    ui: &mut Ui,
    finish: Finish,
    value: Option<f64>,
    beat: Option<i64>,
    reduce_motion: bool,
) {
    let size = ui.available_width().clamp(140.0, 192.0);
    let (rect, _) = ui.allocate_exact_size(vec2(size, size), egui::Sense::hover());
    let painter = ui.painter_at(rect);
    let center = rect.center();
    let radius = rect.width() * 0.36;
    let tint = finish.color();
    painter.circle_filled(center, radius * 1.19, tint.gamma_multiply(0.07));
    painter.circle_filled(center, radius * 1.10, tint.gamma_multiply(0.08));

    let now = ui.input(|input| input.time);
    let pulse = match beat.filter(|_| !reduce_motion) {
        Some(beat) => {
            let started = ui.data_mut(|data| {
                let state =
                    data.get_temp_mut_or_insert_with(ui.scope_id().with("beat"), || (beat, now));
                if state.0 != beat {
                    *state = (beat, now);
                }
                state.1
            });
            let age = ((now - started) / 0.32).clamp(0.0, 1.0) as f32;
            if age < 1.0 {
                ui.ctx()
                    .request_repaint_after(std::time::Duration::from_millis(35));
            }
            (age * std::f32::consts::PI).sin().max(0.0)
        }
        None => 0.0,
    };
    let target = value.map_or(0.0, |number| (number / 100.0).clamp(0.0, 1.0) as f32);
    let progress = if reduce_motion {
        target
    } else {
        ui.ctx()
            .animate_value_with_time(ui.scope_id().with("gauge"), target, 0.28)
    };
    let width = 0.15 * radius + pulse * 0.9;
    for (offset, thickness, shade) in [
        (0.0, width + 5.0, 0.20),
        (0.0, width, 0.36),
        (-width / 3.0, 1.0, 0.63),
        (width / 3.0, 1.6, 0.86),
    ] {
        painter.circle_stroke(
            center,
            radius + offset,
            Stroke::new(thickness, tint.gamma_multiply(shade)),
        );
    }
    if progress > 0.0 {
        let points: Vec<_> = (0..=64)
            .map(|step| {
                let angle = -std::f32::consts::FRAC_PI_2
                    + step as f32 / 64.0 * std::f32::consts::TAU * progress;
                center + vec2(angle.cos(), angle.sin()) * radius
            })
            .collect();
        painter.add(Shape::line(
            points.clone(),
            Stroke::new(width + 4.0, HEART.gamma_multiply(0.26)),
        ));
        painter.add(Shape::line(points, Stroke::new(width - 2.0, HEART)));
    }
}

#[derive(Clone)]
struct ValueTransition {
    previous: String,
    value: String,
    changed: f64,
}

pub fn sliding_value(
    ui: &mut Ui,
    id: &str,
    value: &str,
    size: f32,
    color: Color32,
    reduce_motion: bool,
) {
    let font = FontId::proportional(size);
    let now = ui.input(|input| input.time);
    let key = ui.scope_id().with(id);
    let change = ui.data_mut(|data| {
        let state = data.get_temp_mut_or_insert_with(key, || ValueTransition {
            previous: value.to_owned(),
            value: value.to_owned(),
            changed: now - 1.0,
        });
        if state.value != value {
            state.previous = std::mem::replace(&mut state.value, value.to_owned());
            state.changed = now;
        }
        state.clone()
    });
    let width = ui.fonts_mut(|fonts| {
        fonts
            .layout_no_wrap(change.value.clone(), font.clone(), color)
            .size()
            .x
            .max(
                fonts
                    .layout_no_wrap(change.previous.clone(), font.clone(), color)
                    .size()
                    .x,
            )
    });
    let (rect, response) =
        ui.allocate_exact_size(vec2(width.max(14.0), size + 8.0), egui::Sense::hover());
    response.widget_info(|| egui::WidgetInfo::labeled(egui::Role::Label, true, value));
    let elapsed = if reduce_motion {
        1.0
    } else {
        ((now - change.changed) / 0.20).clamp(0.0, 1.0) as f32
    };
    let progress = 1.0 - (1.0 - elapsed).powi(3);
    let painter = ui.painter_at(rect);
    if elapsed < 1.0 {
        ui.ctx()
            .request_repaint_after(std::time::Duration::from_millis(16));
        painter.text(
            rect.left_center() - vec2(0.0, progress * size),
            Align2::LEFT_CENTER,
            change.previous,
            font.clone(),
            color.gamma_multiply(1.0 - progress),
        );
    }
    painter.text(
        rect.left_center() + vec2(0.0, (1.0 - progress) * size),
        Align2::LEFT_CENTER,
        value,
        font,
        color.gamma_multiply(progress),
    );
}

pub struct PlotTime {
    pub bounds: (f64, f64),
    pub labels: [String; 3],
    pub minimum_y_span: f64,
}

pub fn plot(
    ui: &mut Ui,
    samples: &[Option<(f64, f64)>],
    height: f32,
    color: Color32,
    maximum_gap: Option<f64>,
) -> Response {
    paint_plot(ui, samples, height, color, maximum_gap, None)
}

pub fn timed_plot(
    ui: &mut Ui,
    samples: &[Option<(f64, f64)>],
    height: f32,
    color: Color32,
    maximum_gap: f64,
    time: &PlotTime,
) -> Response {
    paint_plot(ui, samples, height, color, Some(maximum_gap), Some(time))
}

fn paint_plot(
    ui: &mut Ui,
    samples: &[Option<(f64, f64)>],
    height: f32,
    color: Color32,
    maximum_gap: Option<f64>,
    time: Option<&PlotTime>,
) -> Response {
    let (rect, response) = ui.allocate_exact_size(
        Vec2::new(ui.available_width(), height),
        egui::Sense::hover(),
    );
    let painter = ui.painter_at(rect);
    let bottom_padding = if time.is_some() { 22.0 } else { 8.0 };
    let area = Rect::from_min_max(
        rect.min + vec2(31.0, 5.0),
        rect.max - vec2(5.0, bottom_padding),
    );
    if let Some(time) = time {
        for (index, (alignment, label)) in [
            Align2::LEFT_BOTTOM,
            Align2::CENTER_BOTTOM,
            Align2::RIGHT_BOTTOM,
        ]
        .into_iter()
        .zip(&time.labels)
        .enumerate()
        {
            let x = area.left() + area.width() * index as f32 / 2.0;
            painter.text(
                pos2(x, rect.bottom()),
                alignment,
                label,
                FontId::monospace(10.0),
                SECONDARY,
            );
        }
    }
    let in_range = |x: f64| time.is_none_or(|time| x >= time.bounds.0 && x <= time.bounds.1);
    let valid: Vec<_> = samples
        .iter()
        .flatten()
        .copied()
        .filter(|(x, y)| x.is_finite() && y.is_finite() && in_range(*x))
        .collect();
    if valid.is_empty() {
        painter.text(
            rect.center(),
            Align2::CENTER_CENTER,
            "No readings yet",
            FontId::proportional(13.0),
            SECONDARY,
        );
        return response;
    }
    let (mut min_x, mut max_x, mut min_y, mut max_y) = (
        f64::INFINITY,
        f64::NEG_INFINITY,
        f64::INFINITY,
        f64::NEG_INFINITY,
    );
    for (x, y) in valid {
        min_x = min_x.min(x);
        max_x = max_x.max(x);
        min_y = min_y.min(y);
        max_y = max_y.max(y);
    }
    if let Some(time) = time {
        (min_x, max_x) = time.bounds;
    }
    let span = max_y - min_y;
    let minimum_span = time.map_or(4.0, |axis| axis.minimum_y_span);
    let padding = (span * 0.1).max((minimum_span - span) * 0.5);
    min_y -= padding;
    max_y += padding;
    for index in 0..=3 {
        let ratio = index as f32 / 3.0;
        let y = area.bottom() - ratio * area.height();
        painter.line_segment(
            [pos2(area.left(), y), pos2(area.right(), y)],
            Stroke::new(0.8, LINE),
        );
        let label = format!("{:.0}", min_y + (max_y - min_y) * f64::from(ratio));
        painter.text(
            pos2(rect.left() + 23.0, y),
            Align2::RIGHT_CENTER,
            label,
            FontId::monospace(10.0),
            SECONDARY,
        );
    }
    let map = |(x, y): (f64, f64)| {
        Pos2::new(
            area.left() + ((x - min_x) / (max_x - min_x).max(1.0)) as f32 * area.width(),
            area.bottom() - ((y - min_y) / (max_y - min_y)) as f32 * area.height(),
        )
    };
    let mut line = Vec::new();
    let mut previous = None;
    let draw = |line: &mut Vec<Pos2>| match line.len() {
        0 => (),
        1 => {
            painter.circle_filled(line[0], 3.0, color);
            line.clear();
        }
        _ => {
            painter.add(Shape::line(std::mem::take(line), Stroke::new(2.1, color)));
        }
    };
    for sample in samples {
        if let Some((x, y)) = sample.filter(|(x, y)| x.is_finite() && y.is_finite() && in_range(*x))
        {
            if previous
                .zip(maximum_gap)
                .is_some_and(|(prior, limit)| x - prior > limit)
            {
                draw(&mut line);
            }
            previous = Some(x);
            line.push(map((x, y)));
        } else {
            draw(&mut line);
            previous = None;
        }
    }
    draw(&mut line);
    response
}

pub fn battery_plot(ui: &mut Ui, readings: &[BatteryReading], now: f64) {
    let (rect, response) =
        ui.allocate_exact_size(vec2(ui.available_width(), 142.0), egui::Sense::hover());
    let painter = ui.painter_at(rect);
    let area = Rect::from_min_max(rect.min + vec2(37.0, 8.0), rect.max - vec2(5.0, 18.0));
    let font = FontId::monospace(10.0);
    for percent in [0, 25, 50, 75, 100] {
        let y = area.bottom() - percent as f32 / 100.0 * area.height();
        painter.line_segment(
            [pos2(area.left(), y), pos2(area.right(), y)],
            Stroke::new(0.8, LINE),
        );
        painter.text(
            pos2(area.left() - 6.0, y),
            Align2::RIGHT_CENTER,
            format!("{percent}%"),
            font.clone(),
            SECONDARY,
        );
    }
    for (x, alignment, label) in [
        (area.left(), Align2::LEFT_BOTTOM, "7 days ago"),
        (area.right(), Align2::RIGHT_BOTTOM, "Now"),
    ] {
        painter.text(
            pos2(x, rect.bottom()),
            alignment,
            label,
            font.clone(),
            SECONDARY,
        );
    }
    let point = |reading: &BatteryReading| {
        pos2(
            area.right()
                - ((now - reading.unix_seconds) / BATTERY_HISTORY_SECS) as f32 * area.width(),
            area.bottom() - (reading.percent / 100.0) as f32 * area.height(),
        )
    };
    for pair in readings.windows(2) {
        if pair[1].unix_seconds - pair[0].unix_seconds <= 12.0 * 3600.0 {
            let color = if pair[1].percent > pair[0].percent {
                ACTIVITY
            } else {
                SLEEP
            };
            painter.line_segment([point(&pair[0]), point(&pair[1])], Stroke::new(2.0, color));
        }
    }
    for reading in readings {
        painter.circle_filled(point(reading), 1.6, SLEEP);
    }
    if let Some(pointer) = response.hover_pos()
        && let Some(reading) = readings.iter().min_by(|a, b| {
            (point(a).x - pointer.x)
                .abs()
                .total_cmp(&(point(b).x - pointer.x).abs())
        })
        && (point(reading).x - pointer.x).abs() <= 12.0
    {
        painter.circle_filled(point(reading), 4.0, TEXT);
        let time = battery_timestamp(reading.unix_seconds);
        response.on_hover_text(format!("{:.0}% · {time}", reading.percent));
    }
}

pub fn stage_plot(ui: &mut Ui, stages: &[serde_json::Value]) {
    let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), 90.0), egui::Sense::hover());
    let painter = ui.painter_at(rect);
    let stage_color = |stage| match stage {
        1 => Color32::from_rgb(113, 98, 213),
        2 => SLEEP,
        3 => Color32::from_rgb(178, 137, 241),
        _ => READINESS,
    };
    for index in 0..4 {
        let y = rect.top() + (index as f32 + 0.5) * rect.height() / 4.0;
        let text = ["Awake", "REM", "Light", "Deep"][index];
        painter.text(
            pos2(rect.left() + 30.0, y),
            Align2::RIGHT_CENTER,
            text,
            FontId::proportional(10.0),
            SECONDARY,
        );
        painter.line_segment(
            [pos2(rect.left() + 39.0, y), pos2(rect.right(), y)],
            Stroke::new(0.7, LINE),
        );
    }
    let x0 = rect.left() + 39.0;
    let width = (rect.right() - x0) / stages.len().max(1) as f32;
    let mut run_start = 0;
    while run_start < stages.len() {
        let stage = stages[run_start].as_u64();
        let end = (run_start + 1..stages.len())
            .find(|index| stages[*index].as_u64() != stage)
            .unwrap_or(stages.len());
        if let Some(stage @ 1..=4) = stage {
            let y = rect.top() + (4.5 - stage as f32) * rect.height() / 4.0;
            painter.rect_filled(
                Rect::from_min_max(
                    pos2(x0 + run_start as f32 * width, y - 3.0),
                    pos2(x0 + end as f32 * width, y + 3.0),
                ),
                2.0,
                stage_color(stage),
            );
        }
        run_start = end;
    }
}
