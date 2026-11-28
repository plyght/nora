use gpui::{
    AnyElement, Context, FontWeight, IntoElement, ParentElement, SharedString, Styled, div,
    prelude::FluentBuilder as _, px,
};
use serde_json::Value;

use crate::{
    app::{Frame, Nora, columns, page_header, problem_line},
    components::{
        Icon, caption, card, card_header, changing,
        charts::{LineSpec, Scrub, hypnogram, line_chart, resample},
        empty, figure, label,
        rings::score_badge,
    },
    health,
    pages::{clock, hour_labels, today::contributors},
    theme::{Metric, space, tabular, text},
};

impl Nora {
    pub fn sleep(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let header = div()
            .flex()
            .flex_col()
            .gap(space(2.0))
            .child(page_header(self, frame, Some("Sleep"), cx))
            .children(problem_line(self, frame));
        let Some(day) = frame.day() else {
            return div()
                .flex()
                .flex_col()
                .gap(space(3.0))
                .child(header)
                .child(empty(
                    &t,
                    Icon::Sleep,
                    "No sleep yet",
                    "Wear your ring overnight and your sleep will appear here in the morning.",
                ))
                .into_any_element();
        };
        let score = health::sleep_score(&frame.snapshot.summary, day);
        let mut page = div().flex().flex_col().gap(space(3.0)).child(header);
        let Some(night) = day.night else {
            return page
                .child(empty(
                    &t,
                    Icon::Sleep,
                    "No sleep recorded for this night",
                    "Pick another day, or wear your ring tonight.",
                ))
                .into_any_element();
        };

        let asleep = health::sleep_time(night);
        let mut facts: Vec<(String, String)> = Vec::new();
        if let (Some(start), Some(end)) = (night["start"].as_str(), night["end"].as_str()) {
            facts.push(("In bed".into(), format!("{start} – {end}")));
        }
        if let Some(efficiency) = health::night_efficiency(night) {
            facts.push(("Efficiency".into(), format!("{efficiency:.0}%")));
        }
        if let Some(latency) = health::number(&night["metrics"]["sol_min"]) {
            facts.push(("Fell asleep in".into(), format!("{latency:.0} min")));
        }
        let hero = card(&t)
            .when(frame.columns > 1, |this| this.h_full())
            .child(
                div()
                    .flex()
                    .items_start()
                    .justify_between()
                    .gap(space(2.0))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(4.0))
                            .child(
                                div()
                                    .text_size(text::TITLE)
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .min_h(px(28.0))
                                    .flex()
                                    .items_center()
                                    .child("Asleep"),
                            )
                            .child(changing(
                                figure(&t, health::duration(asleep), None, text::HERO, t.text),
                                SharedString::from(format!("asleep-{}", day.date)),
                                frame.reduce_motion,
                            )),
                    )
                    .children(score.value.map(|value| {
                        score_badge(
                            &t,
                            value,
                            t.sleep,
                            "Sleep score",
                            SharedString::from(format!("sleep-badge-{}", day.date)),
                            frame.reduce_motion,
                        )
                    })),
            )
            .children(stage_bar(frame, night))
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap(space(4.0))
                    .pt(space(1.0))
                    .children(facts.into_iter().map(|(name, value)| {
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(4.0))
                            .child(label(&t, name))
                            .child(
                                div()
                                    .text_size(px(17.0))
                                    .font_weight(FontWeight::MEDIUM)
                                    .font_features(tabular())
                                    .child(value),
                            )
                    })),
            );
        page = page.child(super::today::page_sentence(
            &t,
            crate::sentences::runs(&crate::sentences::sleep(
                crate::sentences::Night::from(night),
                day.date,
            )),
        ));
        page = page.child(columns(
            frame,
            vec![
                hero.into_any_element(),
                contributors(
                    frame,
                    "Sleep contributors",
                    &score,
                    Metric::Sleep,
                    &format!("sleep-contributors-{}", day.date),
                )
                .when(frame.columns > 1, |this| this.h_full())
                .into_any_element(),
            ],
        ));
        page = page.child(stages_card(frame, night));
        let vitals = vitals_charts(frame, night);
        if !vitals.is_empty() {
            let mut section = div().flex().flex_col().gap(space(3.0)).child(
                div()
                    .text_size(text::TITLE)
                    .font_weight(FontWeight::SEMIBOLD)
                    .mt(space(1.0))
                    .mb(space(-1.0))
                    .child("Overnight vitals"),
            );
            let mut cards = vitals.into_iter();
            loop {
                let row: Vec<AnyElement> = cards.by_ref().take(frame.columns).collect();
                if row.is_empty() {
                    break;
                }
                section = section.child(columns(frame, row));
            }
            page = page.child(section);
        }
        page.into_any_element()
    }
}

/// The night's stage mix as one segmented bar: deep, light, REM, awake.
fn stage_bar(frame: &Frame<'_>, night: &Value) -> Option<gpui::Div> {
    let t = frame.t;
    let stages = night["stages_full"].as_array()?;
    let count = |code: u64| {
        stages
            .iter()
            .filter(|stage| stage.as_u64() == Some(code))
            .count()
    };
    let parts = [
        (count(1), t.stage_deep),
        (count(2), t.stage_light),
        (count(3), t.stage_rem),
        (count(4), t.stage_awake),
    ];
    let total: usize = parts.iter().map(|(count, _)| count).sum();
    (total > 0).then(|| {
        div().flex().gap(px(3.0)).h(px(8.0)).w_full().children(
            parts
                .into_iter()
                .filter(|(count, _)| *count > 0)
                .map(|(count, color)| {
                    div()
                        .h_full()
                        .flex_basis(px(0.0))
                        .flex_grow(count as f32)
                        .rounded(px(2.0))
                        .bg(color)
                }),
        )
    })
}

fn stages_card(frame: &Frame<'_>, night: &Value) -> AnyElement {
    let t = frame.t;
    let Some(stages) = night["stages_full"].as_array() else {
        return card(&t)
            .child(card_header(&t, "Sleep stages", None))
            .child(label(&t, "Stages weren't recorded for this night."))
            .into_any_element();
    };
    let stages: Vec<u8> = stages
        .iter()
        .map(|stage| stage.as_u64().unwrap_or(0) as u8)
        .collect();
    let start = health::number(&night["start_unix"]);
    let end = health::number(&night["end_unix"]);
    let (Some(start), Some(end)) = (start, end) else {
        return div().into_any_element();
    };
    let count = |code: u8| stages.iter().filter(|stage| **stage == code).count() as f64 * 30.0;
    let total: f64 = [1, 2, 3, 4]
        .iter()
        .map(|code| count(*code))
        .sum::<f64>()
        .max(1.0);
    let legend = [
        ("Awake", 4u8, t.stage_awake),
        ("REM", 3, t.stage_rem),
        ("Light", 2, t.stage_light),
        ("Deep", 1, t.stage_deep),
    ];
    let span_hours = (end - start) / 3600.0;
    let step = if span_hours > 7.0 { 2 } else { 1 };
    card(&t)
        .child(card_header(
            &t,
            "Sleep stages",
            Some(caption(&t, format!("{} – {}", clock(start), clock(end))).into_any_element()),
        ))
        .child(hypnogram(
            &t,
            stages.clone(),
            start,
            end,
            hour_labels(start, end, step, true),
        ))
        .child(
            div()
                .flex()
                .flex_wrap()
                .gap(space(3.0))
                .pt(space(1.0))
                .children(legend.into_iter().map(|(name, code, color)| {
                    let seconds = count(code);
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(4.0))
                        .min_w(px(96.0))
                        .flex_1()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap(px(8.0))
                                .child(div().size(px(8.0)).rounded(px(2.0)).bg(color))
                                .child(label(&t, name)),
                        )
                        .child(
                            div()
                                .flex()
                                .items_baseline()
                                .gap(px(6.0))
                                .child(
                                    div()
                                        .text_size(px(17.0))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .font_features(tabular())
                                        .child(health::duration(Some(seconds))),
                                )
                                .child(caption(&t, format!("{:.0}%", 100.0 * seconds / total))),
                        )
                })),
        )
        .into_any_element()
}

fn vitals_charts(frame: &Frame<'_>, night: &Value) -> Vec<AnyElement> {
    let t = frame.t;
    let (Some(start), Some(end)) = (
        health::number(&night["start_unix"]),
        health::number(&night["end_unix"]),
    ) else {
        return Vec::new();
    };
    let mut cards = Vec::new();
    let units = health::Units::from(&frame.snapshot.summary);
    for (title, key, unit, color, decimals, span) in [
        ("Heart rate", "hr", "bpm", t.heart, 0usize, 12.0),
        ("Heart rate variability", "hrv", "ms", t.readiness, 0, 20.0),
        (
            "Skin temperature",
            "temp",
            units.temperature_symbol(),
            t.temperature,
            1,
            units.temperature_delta(1.0),
        ),
        ("Blood oxygen", "spo2", "%", t.oxygen, 0, 6.0),
    ] {
        let mut samples = health::timed_values(&night["series_t"][key]);
        if key == "temp" {
            // Absolute skin temperature, so the full conversion (not a difference).
            for (_, value) in samples.iter_mut().flatten() {
                *value = units.temperature_absolute(*value);
            }
        }
        let values: Vec<f64> = samples.iter().flatten().map(|(_, value)| *value).collect();
        if values.is_empty() {
            continue;
        }
        let average = values.iter().sum::<f64>() / values.len() as f64;
        let mut spec = LineSpec::new(resample(&samples, 900.0), (start, end), color);
        spec.height = 110.0;
        spec.gap = 2_700.0;
        spec.minimum_span = span;
        spec.decimals = decimals;
        spec.x_labels = vec![(start, clock(start)), (end, clock(end))];
        cards.push(
            card(&t)
                .child(card_header(
                    &t,
                    title,
                    Some(
                        figure(
                            &t,
                            format!("{average:.decimals$}"),
                            Some(unit),
                            px(17.0),
                            t.text,
                        )
                        .into_any_element(),
                    ),
                ))
                .child(line_chart(
                    &t,
                    spec.scrub(Scrub::new(format!("sleep-{key}"), unit, false)),
                ))
                .into_any_element(),
        );
    }
    cards
}
