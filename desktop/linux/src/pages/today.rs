use chrono::Timelike;
use gpui::{
    AnyElement, Context, FontWeight, HighlightStyle, IntoElement, ParentElement, SharedString,
    Styled, StyledText, div, prelude::*, px,
};
use nora_desktop::{Command, Phase, Reading};

use crate::{
    app::{ChartRange, Frame, Nora, Page, columns, page_header, problem_line, unix_seconds},
    components::{
        self, ButtonKind, Icon, button, caption, card, card_header, changing,
        charts::{LineSpec, line_chart},
        contributor, reveal,
        rings::{RingValue, score_rings},
        segmented, tile,
    },
    health::{self, Score},
    pages::{hour_labels, prior_activity},
    theme::{Metric, SERIF_FONT, Theme, space, tabular, text},
};

pub struct DayScores {
    pub readiness: Score,
    pub sleep: Score,
    pub activity: Score,
}

pub fn scores(frame: &Frame<'_>, day: health::Day<'_>) -> DayScores {
    let summary = &frame.snapshot.summary;
    let sleep = health::sleep_score(summary, day);
    let readiness = health::readiness(summary, day, &frame.days, &sleep);
    let activity = health::activity_score(
        summary,
        day,
        prior_activity(summary, &frame.days, day.date),
        health::workouts(summary, day.date).len(),
    );
    DayScores {
        readiness,
        sleep,
        activity,
    }
}

/// The Joi-style sentence: grey connective words, the facts in full strength.
fn summary_sentence(
    frame: &Frame<'_>,
    day: health::Day<'_>,
    scores: &DayScores,
) -> Vec<(String, bool)> {
    let latest = frame.days.last().map(String::as_str) == Some(day.date);
    let mut parts: Vec<(String, bool)> = Vec::new();
    if latest {
        let hour = chrono::Local::now().hour();
        let greeting = match hour {
            5..12 => "Good morning.",
            12..18 => "Good afternoon.",
            _ => "Good evening.",
        };
        parts.push((format!("{greeting} "), false));
    } else {
        let weekday = chrono::NaiveDate::parse_from_str(day.date, "%Y-%m-%d")
            .map(|date| date.format("%A").to_string())
            .unwrap_or_default();
        parts.push((format!("On {weekday}, "), false));
    }
    let asleep = day.night.and_then(health::sleep_time);
    let readiness = scores.readiness.value;
    match (asleep, latest) {
        (Some(seconds), true) => {
            parts.push(("You slept ".into(), false));
            parts.push((health::duration(Some(seconds)), true));
        }
        (Some(seconds), false) => {
            parts.push(("you slept ".into(), false));
            parts.push((health::duration(Some(seconds)), true));
        }
        (None, true) => parts.push(("There's no sleep recorded for last night".into(), false)),
        (None, false) => parts.push(("no sleep was recorded".into(), false)),
    }
    if let Some(value) = readiness {
        // Never "push" in the same breath as HRV below the usual (as on iPhone).
        let hrv_down = day
            .night
            .and_then(|night| health::number(&night["hrv_ms"]))
            .zip(
                health::number(&frame.snapshot.summary["vitals"]["hrv"]["baseline"])
                    .filter(|b| *b > 0.0),
            )
            .is_some_and(|(hrv, baseline)| hrv / baseline <= 0.92);
        let value = if hrv_down { value.min(84.0) } else { value };
        let (word, advice) = match value {
            85.0.. => ("strong", "A good day to push."),
            70.0..85.0 => ("steady", "Train as planned."),
            60.0..70.0 => ("a little low", "Keep it light today."),
            _ => ("low", "Rest is the best training today."),
        };
        parts.push((
            if latest {
                " and recovery is ".into()
            } else {
                " and recovery was ".into()
            },
            false,
        ));
        parts.push((word.into(), true));
        parts.push((". ".into(), false));
        if latest {
            parts.push((advice.into(), true));
        }
    } else {
        parts.push((".".into(), false));
    }
    parts
}

fn sentence_element(t: &Theme, parts: Vec<(String, bool)>) -> StyledText {
    let mut text = String::new();
    let mut highlights = Vec::new();
    for (part, strong) in parts {
        let start = text.len();
        text.push_str(&part);
        if strong {
            highlights.push((
                start..text.len(),
                HighlightStyle {
                    color: Some(t.text),
                    ..Default::default()
                },
            ));
        }
    }
    StyledText::new(SharedString::from(text)).with_highlights(highlights)
}

impl Nora {
    pub fn today(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let Some(day) = frame.day() else {
            return self.welcome(frame, cx);
        };
        let scores = scores(frame, day);
        let sentence = div()
            .max_w(px(760.0))
            .font_family(SERIF_FONT)
            .text_size(text::DISPLAY)
            .line_height(px(40.0))
            .text_color(t.text_secondary)
            .child(sentence_element(&t, summary_sentence(frame, day, &scores)));
        let sentence = reveal(
            sentence,
            SharedString::from(format!("sentence-{}", day.date)),
            700,
            frame.reduce_motion,
            |el, delta| el.opacity(delta),
        );

        let mut page = div()
            .flex()
            .flex_col()
            .gap(space(3.0))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(space(2.0))
                    .child(page_header(self, frame, None, cx))
                    .child(sentence)
                    .children(problem_line(self, frame)),
            )
            .child(columns(
                frame,
                vec![
                    self.score_card(frame, day.date, &scores, cx)
                        .into_any_element(),
                    self.contributor_card(frame, day.date, &scores)
                        .into_any_element(),
                ],
            ))
            .child(self.heart_card(frame, day.date, cx));
        if let Some(night) = day.night {
            page = page.child(vitals_card(frame, night, "Last night"));
        }
        page.into_any_element()
    }

    fn score_card(
        &mut self,
        frame: &Frame<'_>,
        date: &str,
        scores: &DayScores,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = frame.t;
        let entries = [
            (Metric::Readiness, scores.readiness.value),
            (Metric::Sleep, scores.sleep.value),
            (Metric::Activity, scores.activity.value),
        ];
        let focus = self.focus;
        let rings: Vec<(Option<f32>, gpui::Hsla, gpui::Hsla, bool)> = entries
            .iter()
            .map(|(metric, value)| {
                let color = t.metric(*metric);
                (
                    value.map(|value| (value / 100.0) as f32),
                    color,
                    t.track(color),
                    *metric != focus,
                )
            })
            .collect();
        let size = 208.0;
        let focused_value = entries
            .iter()
            .find(|(metric, _)| *metric == focus)
            .and_then(|(_, value)| *value);
        let ring_canvas = reveal(
            div().size(px(size)).flex_none(),
            SharedString::from(format!("rings-{date}")),
            1100,
            frame.reduce_motion,
            move |el, delta| {
                el.child(score_rings(
                    rings
                        .iter()
                        .map(|(fraction, color, track, dimmed)| RingValue {
                            fraction: *fraction,
                            color: *color,
                            track: *track,
                            dimmed: *dimmed,
                        })
                        .collect(),
                    size,
                    delta,
                ))
            },
        );
        let center = div()
            .absolute()
            .inset_0()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(2.0))
            .child(changing(
                div()
                    .text_size(px(44.0))
                    .line_height(px(48.0))
                    .font_weight(FontWeight::SEMIBOLD)
                    .font_features(tabular())
                    .text_color(t.text)
                    .child(health::rounded(focused_value)),
                SharedString::from(format!("ring-value-{focus:?}-{date}")),
                frame.reduce_motion,
            ))
            .child(
                div()
                    .text_size(text::LABEL)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(t.text_secondary)
                    .child(focus.title()),
            );
        let legend = div()
            .flex()
            .flex_col()
            .gap(px(4.0))
            .flex_1()
            .min_w(px(150.0))
            .children(entries.iter().map(|(metric, value)| {
                let metric = *metric;
                let active = metric == focus;
                let color = t.metric(metric);
                let hover = t.wash(0.04);
                div()
                    .id(("score-focus", metric as usize))
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(space(2.0))
                    .h(px(44.0))
                    .px(px(12.0))
                    .rounded(px(10.0))
                    .cursor_pointer()
                    .when(active, |this| this.bg(t.selected()))
                    .when(!active, |this| this.hover(move |style| style.bg(hover)))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(10.0))
                            .child(div().size(px(8.0)).rounded_full().bg(color))
                            .child(
                                div()
                                    .text_size(text::BODY)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(if active { t.text } else { t.text_secondary })
                                    .child(metric.title()),
                            ),
                    )
                    .child(
                        div()
                            .text_size(px(17.0))
                            .font_weight(FontWeight::SEMIBOLD)
                            .font_features(tabular())
                            .text_color(if active { t.text } else { t.text_secondary })
                            .child(health::rounded(*value)),
                    )
                    .on_click(self.click(cx, move |this, _, cx| {
                        this.focus = metric;
                        cx.notify();
                    }))
            }));
        card(&t)
            .when(frame.columns > 1, |this| this.h_full())
            .child(card_header(&t, "Scores", None))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(space(3.0))
                    .flex_wrap()
                    .child(
                        div()
                            .relative()
                            .size(px(size))
                            .flex_none()
                            .child(ring_canvas)
                            .child(center),
                    )
                    .child(legend),
            )
    }

    fn contributor_card(&self, frame: &Frame<'_>, date: &str, scores: &DayScores) -> gpui::Div {
        let (score, metric) = match self.focus {
            Metric::Sleep => (&scores.sleep, Metric::Sleep),
            Metric::Activity => (&scores.activity, Metric::Activity),
            Metric::Readiness => (&scores.readiness, Metric::Readiness),
        };
        contributors(
            frame,
            &format!("{} contributors", metric.title()),
            score,
            metric,
            &format!("contributors-{date}-{metric:?}"),
        )
        .when(frame.columns > 1, |this| this.h_full())
    }

    fn heart_card(&mut self, frame: &Frame<'_>, date: &str, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let Some((start, end)) = health::day_plot_bounds(date) else {
            return div().into_any_element();
        };
        let readings: &[&Reading] = frame.live.get(date).map(Vec::as_slice).unwrap_or_default();
        let range = self.day_range;
        let (series, x_range, labels, gap, bucket) = if range == ChartRange::Day {
            let mut labels = vec![(start, "00:00".to_owned())];
            labels.extend(hour_labels(start, end, 6, false));
            labels.push((end, "24:00".to_owned()));
            (
                health::hourly_values(&frame.snapshot.hourly_hr, date),
                (start, end),
                labels,
                5_400.0,
                300,
            )
        } else {
            let now = unix_seconds();
            let (window_end, end_label) = if (start..end).contains(&now) {
                (now, "Now".to_owned())
            } else {
                let last = readings
                    .last()
                    .map(|reading| reading.unix_ms as f64 / 1000.0);
                (
                    last.unwrap_or(end),
                    last.map(crate::pages::clock)
                        .unwrap_or_else(|| "End of day".into()),
                )
            };
            let minutes = f64::from(range.minutes());
            let window = (window_end - minutes * 60.0, window_end);
            (
                health::recent_trace(readings, window, 5, |reading| Some(reading.bpm)),
                window,
                vec![
                    (window.0, format!("−{} min", range.minutes())),
                    (
                        window.0 + minutes * 30.0,
                        format!("−{} min", range.minutes() / 2),
                    ),
                    (window.1, end_label),
                ],
                20.0,
                5,
            )
        };
        let values: Vec<f64> = series.iter().flatten().map(|(_, bpm)| *bpm).collect();
        let stats = if values.is_empty() {
            None
        } else {
            let low = values.iter().copied().fold(f64::INFINITY, f64::min);
            let high = values.iter().copied().fold(f64::NEG_INFINITY, f64::max);
            Some(format!("{low:.0}–{high:.0} bpm"))
        };
        let mut spec = LineSpec::new(series, x_range, t.heart);
        spec.gap = gap;
        spec.height = 180.0;
        spec.x_labels = labels;
        spec.minimum_span = 30.0;
        spec.end_dot =
            range != ChartRange::Day || frame.days.last().map(String::as_str) == Some(date);
        spec.empty = if range == ChartRange::Day {
            "No heart rate recorded this day"
        } else {
            "No live readings in this window"
        };
        let control = segmented(
            &t,
            "day-range",
            &[
                (ChartRange::Day, "Day"),
                (ChartRange::TenMinutes, "10 min"),
                (ChartRange::TwoMinutes, "2 min"),
            ],
            range,
            {
                let entity = cx.entity().downgrade();
                move |value, _, cx| {
                    let _ = entity.update(cx, |this, cx| {
                        this.day_range = value;
                        cx.notify();
                    });
                }
            },
        );
        let stress = health::recent_trace(readings, x_range, bucket, |reading| {
            reading.stress.filter(|value| (0.0..=100.0).contains(value))
        });
        let mut body = card(&t)
            .child(card_header(
                &t,
                "Heart rate",
                Some(control.into_any_element()),
            ))
            .when_some(stats, |this, stats| {
                this.child(caption(&t, stats).mt(px(-12.0)))
            })
            .child(line_chart(&t, spec));
        let stress_points: Vec<f64> = stress.iter().flatten().map(|(x, _)| *x).collect();
        let stress_span = match (stress_points.first(), stress_points.last()) {
            (Some(first), Some(last)) => last - first,
            _ => 0.0,
        };
        // Only worth a chart when it covers a meaningful part of the window.
        if stress_points.len() >= 3 && stress_span >= (x_range.1 - x_range.0) * 0.15 {
            let mut stress_spec = LineSpec::new(stress, x_range, t.stress);
            stress_spec.gap = if bucket == 300 { 450.0 } else { gap };
            stress_spec.height = 90.0;
            stress_spec.minimum_span = 20.0;
            body = body
                .child(components::label(&t, "Stress").mt(px(8.0)))
                .child(line_chart(&t, stress_spec));
        }
        body.into_any_element()
    }

    fn welcome(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let snapshot = frame.snapshot;
        let relay = snapshot.relay_url.is_some();
        let configured = relay || snapshot.paired;
        let (title, message) = if relay {
            (
                "Waiting for your iPhone",
                "Readings from Nora on your iPhone will appear here as soon as it's reachable.",
            )
        } else if configured {
            (
                "Waiting for your first readings",
                "Your ring is set up. Readings appear here after the next sync.",
            )
        } else {
            (
                "Welcome to Nora",
                "See your sleep, readiness and heart rate on this computer — straight from your ring, or shared from Nora on your iPhone.",
            )
        };
        let mut page = div().flex().flex_col().gap(space(3.0)).child(
            div()
                .flex()
                .flex_col()
                .gap(space(2.0))
                .pt(space(4.0))
                .child(
                    div()
                        .font_family(SERIF_FONT)
                        .text_size(px(36.0))
                        .line_height(px(44.0))
                        .child(title),
                )
                .child(
                    div()
                        .max_w(px(560.0))
                        .text_size(px(15.0))
                        .line_height(px(23.0))
                        .text_color(t.text_secondary)
                        .child(message),
                )
                .children(problem_line(self, frame)),
        );
        if configured {
            page = page.child(div().flex().child(button(
                &t,
                "welcome-sync",
                if relay { "Try again" } else { "Sync now" },
                ButtonKind::Secondary,
                !snapshot.syncing && (relay || snapshot.phase == Phase::Connected),
                self.click(cx, |this, _, cx| this.command(Command::Sync, cx)),
            )));
            return page.into_any_element();
        }
        let option = |glyph: Icon, heading: &str, detail: &str, action: AnyElement| {
            card(&t)
                .when(frame.columns > 1, |this| this.h_full())
                .gap(space(1.0))
                .child(
                    div()
                        .size(px(36.0))
                        .rounded(px(10.0))
                        .bg(t.raised)
                        .flex()
                        .items_center()
                        .justify_center()
                        .mb(space(1.0))
                        .child(components::icon(glyph, 18.0, t.text_secondary)),
                )
                .child(
                    div()
                        .text_size(text::TITLE)
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(heading.to_owned()),
                )
                .child(
                    div()
                        .flex_1()
                        .text_size(text::LABEL)
                        .line_height(px(19.0))
                        .text_color(t.text_secondary)
                        .child(detail.to_owned()),
                )
                .child(div().flex().pt(space(1.0)).child(action))
                .into_any_element()
        };
        let ring = option(
            Icon::Bluetooth,
            "Straight from your ring",
            "Pair over Bluetooth and Nora syncs whenever your ring is nearby. Live heart rate included.",
            button(
                &t,
                "welcome-ring",
                "Connect your ring",
                ButtonKind::Primary,
                true,
                self.click(cx, |this, _, cx| {
                    this.navigate(Page::Settings, cx);
                    this.command(Command::Scan, cx);
                }),
            )
            .into_any_element(),
        );
        let phone = option(
            Icon::Phone,
            "From Nora on your iPhone",
            "Already use Nora on your iPhone? Read its measurements here over your private Tailscale network.",
            button(
                &t,
                "welcome-phone",
                "Find my iPhone",
                ButtonKind::Secondary,
                true,
                self.click(cx, |this, _, cx| {
                    this.navigate(Page::Settings, cx);
                    this.command(Command::FindRelay, cx);
                }),
            )
            .into_any_element(),
        );
        page.child(columns(frame, vec![ring, phone]))
            .into_any_element()
    }
}

/// A card listing a score's contributors as thin bars, revealed with a short sweep.
pub fn contributors(
    frame: &Frame<'_>,
    title: &str,
    score: &Score,
    metric: Metric,
    key: &str,
) -> gpui::Div {
    let t = frame.t;
    let color = t.metric(metric);
    let rows: Vec<(String, String, f64)> = score
        .contributors
        .iter()
        .map(|item| (item.label.clone(), item.value.clone(), item.quality))
        .collect();
    let body: AnyElement = if rows.is_empty() {
        div()
            .text_size(text::LABEL)
            .text_color(t.text_secondary)
            .child("Not enough data for this score yet.")
            .into_any_element()
    } else {
        reveal(
            div().flex().flex_col().gap(space(2.0)),
            SharedString::from(key.to_owned()),
            800,
            frame.reduce_motion,
            move |el, delta| {
                el.children(rows.iter().map(|(name, value, quality)| {
                    contributor(&t, name, value, *quality, color, delta)
                }))
            },
        )
    };
    card(&t)
        .child(card_header(&t, title.to_owned(), None))
        .child(body)
}

/// Overnight vitals as a row of tiles.
pub fn vitals_card(frame: &Frame<'_>, night: &serde_json::Value, title: &str) -> gpui::Div {
    let t = frame.t;
    let vitals = &frame.snapshot.summary["vitals"];
    let baseline_note = |value: Option<f64>, baseline: Option<f64>, unit: &str| {
        let (value, baseline) = (value?, baseline?);
        let delta = value - baseline;
        Some(if delta.abs() < 1.0 {
            "At your baseline".to_owned()
        } else {
            format!("{delta:+.0} {unit} vs. baseline")
        })
    };
    let rhr = health::number(&night["rhr"]);
    let hrv = health::number(&night["hrv_ms"]);
    let spo2 = health::number(&night["spo2_mean"])
        .or_else(|| health::number(&night["spo2_pct"]))
        .or_else(|| health::number(&night["spo2"]));
    let breathing = health::number(&night["breath_rate"]);
    let units = health::Units::from(&frame.snapshot.summary);
    let temperature = health::temperature_change(night);
    let mut tiles = vec![
        tile(
            &t,
            "Resting HR",
            health::rounded(rhr),
            "bpm",
            t.heart,
            baseline_note(rhr, health::number(&vitals["rhr"]["baseline"]), "bpm"),
        ),
        tile(
            &t,
            "HRV",
            health::rounded(hrv),
            "ms",
            t.readiness,
            baseline_note(hrv, health::number(&vitals["hrv"]["baseline"]), "ms"),
        ),
        tile(
            &t,
            "Blood oxygen",
            health::rounded(spo2),
            "%",
            t.oxygen,
            Some("Average overnight".into()),
        ),
    ];
    if breathing.is_some() {
        tiles.push(tile(
            &t,
            "Breathing",
            breathing.map_or_else(|| "—".into(), |value| format!("{value:.1}")),
            "/min",
            t.sleep,
            None,
        ));
    }
    tiles.push(tile(
        &t,
        "Temperature",
        temperature.map_or_else(
            || "—".into(),
            |celsius| health::signed(units.temperature_delta(celsius)),
        ),
        units.temperature_symbol(),
        t.temperature,
        Some("vs. your baseline".into()),
    ));
    card(&t)
        .child(card_header(&t, title.to_owned(), None))
        .child(
            div()
                .grid()
                .grid_cols(if frame.columns > 1 {
                    tiles.len() as u16
                } else {
                    3
                })
                .gap(space(3.0))
                .children(tiles),
        )
}
