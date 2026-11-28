use gpui::{
    AnyElement, Context, FontWeight, IntoElement, ParentElement, SharedString, Styled, div,
    prelude::*, px,
};

use crate::{
    app::{Frame, Nora, columns, page_header, problem_line},
    components::{
        Icon, caption, card, card_header, changing,
        charts::{BarSpec, Scrub, bar_chart},
        empty, figure, label,
        rings::score_badge,
    },
    health,
    pages::{prior_activity, today::contributors},
    theme::{Metric, space, tabular, text},
};

use health::grouped as thousands;

impl Nora {
    pub fn activity(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let header = div()
            .flex()
            .flex_col()
            .gap(space(2.0))
            .child(page_header(self, frame, Some("Activity"), cx))
            .children(problem_line(self, frame));
        let mut page = div().flex().flex_col().gap(space(3.0)).child(header);
        let Some(day) = frame.day() else {
            return page
                .child(empty(
                    &t,
                    Icon::Activity,
                    "No activity yet",
                    "Steps and energy appear here once your ring has synced.",
                ))
                .into_any_element();
        };
        let summary = &frame.snapshot.summary;
        let workouts = health::workouts(summary, day.date);
        let score = health::activity_score(
            summary,
            day,
            prior_activity(summary, &frame.days, day.date),
            workouts.len(),
        );
        let Some(activity) = day.activity else {
            if score.value.is_none() && workouts.is_empty() {
                return page
                    .child(empty(
                        &t,
                        Icon::Activity,
                        "No activity recorded",
                        "Nothing was recorded for this day.",
                    ))
                    .into_any_element();
            }
            return page
                .child(contributors(
                    frame,
                    "Activity contributors",
                    &score,
                    Metric::Activity,
                    &format!("activity-contributors-{}", day.date),
                ))
                .into_any_element();
        };

        let steps = health::number(&activity["steps"]);
        let active = health::number(&activity["active_kcal"]);
        let total = health::number(&activity["total_kcal"]);
        let distance = health::number(&activity["distance_m"]);
        let units = health::Units::from(&frame.snapshot.summary);
        let mut facts: Vec<(&str, String, &str)> = Vec::new();
        if let Some(active) = active {
            facts.push((
                "Active energy",
                thousands(units.energy(active)),
                units.energy_symbol(),
            ));
        }
        if let Some(total) = total {
            facts.push((
                "Total energy",
                thousands(units.energy(total)),
                units.energy_symbol(),
            ));
        }
        if let Some(distance) = distance {
            facts.push((
                "Distance",
                format!("{:.1}", units.distance(distance)),
                units.distance_symbol(),
            ));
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
                                    .child("Steps"),
                            )
                            .child(changing(
                                figure(
                                    &t,
                                    steps.map_or_else(|| "—".into(), thousands),
                                    None,
                                    text::HERO,
                                    t.text,
                                ),
                                SharedString::from(format!("steps-{}", day.date)),
                                frame.reduce_motion,
                            )),
                    )
                    .children(score.value.map(|value| {
                        score_badge(
                            &t,
                            value,
                            t.activity,
                            "Activity score",
                            SharedString::from(format!("activity-badge-{}", day.date)),
                            frame.reduce_motion,
                        )
                    })),
            )
            .child(
                div()
                    .flex()
                    .flex_wrap()
                    .gap(space(4.0))
                    .pt(space(1.0))
                    .children(facts.into_iter().map(|(name, value, unit)| {
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(4.0))
                            .child(label(&t, name))
                            .child(figure(&t, value, Some(unit), px(17.0), t.text))
                    })),
            );
        let latest = frame.days.last().map(String::as_str) == Some(day.date);
        let workout = workouts
            .first()
            .and_then(|w| w["name"].as_str().or_else(|| w["label"].as_str()));
        let energy_phrase = match units.energy {
            health::Energy::Calories => "calories",
            health::Energy::Kilocalories => "kcal",
            health::Energy::Kilojoules => "kJ",
        };
        page = page.child(super::today::page_sentence(
            &t,
            crate::sentences::runs(&crate::sentences::activity(&crate::sentences::Activity {
                day: day.date,
                today: latest,
                steps: steps.unwrap_or(0.0),
                energy: units.energy(active.unwrap_or(0.0)),
                energy_phrase,
                goal_progress: active.unwrap_or(0.0) / units.calorie_goal,
                workout,
            })),
        ));
        page = page.child(columns(
            frame,
            vec![
                hero.into_any_element(),
                contributors(
                    frame,
                    "Activity contributors",
                    &score,
                    Metric::Activity,
                    &format!("activity-contributors-{}", day.date),
                )
                .when(frame.columns > 1, |this| this.h_full())
                .into_any_element(),
            ],
        ));

        if let Some(profile) = day.profile.as_array().filter(|profile| !profile.is_empty()) {
            let slots = profile.len().max(96);
            let mut values: Vec<Option<f64>> = profile.iter().map(health::number).collect();
            values.resize(slots, None);
            let per_hour = slots / 24;
            let labels = (0..=4)
                .map(|quarter| {
                    let index = (quarter * 6 * per_hour).min(slots - 1);
                    (index, format!("{:02}:00", quarter * 6))
                })
                .collect();
            page = page.child(
                card(&t)
                    .child(card_header(
                        &t,
                        "Through the day",
                        Some(caption(&t, "Movement in 15-minute steps").into_any_element()),
                    ))
                    .child(bar_chart(
                        &t,
                        BarSpec {
                            values,
                            color: t.activity,
                            height: 140.0,
                            x_labels: labels,
                            reference: None,
                            highlight_last: false,
                            decimals: 0,
                            zero_based: true,
                            y_axis: false,
                            y_suffix: "",
                            scrub: Some((
                                Scrub::new("activity-movement", "", false),
                                (0..slots)
                                    .map(|slot| {
                                        let minutes = slot * 24 * 60 / slots;
                                        format!("{:02}:{:02}", minutes / 60, minutes % 60)
                                    })
                                    .collect(),
                            )),
                        },
                    )),
            );
        }

        if !workouts.is_empty() {
            page = page.child(card(&t).child(card_header(&t, "Workouts", None)).children(
                workouts.into_iter().map(|workout| {
                    let name = workout["name"]
                        .as_str()
                        .or_else(|| workout["label"].as_str())
                        .or_else(|| workout["type"].as_str())
                        .unwrap_or("Activity")
                        .to_owned();
                    let time = workout["start"]
                        .as_str()
                        .and_then(|start| start.split_once([' ', 'T']))
                        .map(|(_, time)| time.chars().take(5).collect::<String>());
                    let mut details = Vec::new();
                    if let Some(minutes) = health::number(&workout["duration_min"]) {
                        details.push(format!("{minutes:.0} min"));
                    }
                    if let Some(kcal) = health::number(&workout["active_kcal"]) {
                        details.push(format!(
                            "{:.0} {}",
                            units.energy(kcal),
                            units.energy_symbol()
                        ));
                    }
                    div()
                        .flex()
                        .items_center()
                        .justify_between()
                        .py(px(6.0))
                        .child(
                            div()
                                .flex()
                                .flex_col()
                                .gap(px(2.0))
                                .child(
                                    div()
                                        .text_size(text::BODY)
                                        .font_weight(FontWeight::MEDIUM)
                                        .child(name),
                                )
                                .when_some(time, |this, time| this.child(caption(&t, time))),
                        )
                        .child(
                            div()
                                .text_size(text::LABEL)
                                .font_features(tabular())
                                .text_color(t.text_secondary)
                                .child(details.join(" · ")),
                        )
                }),
            ));
        }
        page.into_any_element()
    }
}
