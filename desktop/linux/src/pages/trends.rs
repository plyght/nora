use gpui::{
    AnyElement, Context, FontWeight, Hsla, IntoElement, ParentElement, Styled, div, prelude::*, px,
};

use crate::{
    app::{Frame, Nora, columns, problem_line},
    components::{
        Icon, card, card_header,
        charts::{BarSpec, LineSpec, Scrub, bar_chart, line_chart},
        empty, figure, label, segmented,
    },
    health,
    theme::{Theme, space, tabular, text},
};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Trend {
    Readiness,
    Sleep,
    RestingHeart,
    Hrv,
    Heart,
    Temperature,
    Stress,
    Steps,
    Activity,
}

impl Trend {
    const ALL: [Self; 9] = [
        Self::Readiness,
        Self::Sleep,
        Self::RestingHeart,
        Self::Hrv,
        Self::Heart,
        Self::Temperature,
        Self::Stress,
        Self::Steps,
        Self::Activity,
    ];

    fn title(self) -> &'static str {
        match self {
            Self::Readiness => "Readiness",
            Self::Sleep => "Total sleep",
            Self::RestingHeart => "Resting heart rate",
            Self::Hrv => "HRV",
            Self::Heart => "Average heart rate",
            Self::Temperature => "Temperature",
            Self::Stress => "Stress",
            Self::Steps => "Steps",
            Self::Activity => "Active energy",
        }
    }

    fn unit(self, units: &health::Units) -> &'static str {
        match self {
            Self::Readiness | Self::Steps => "",
            Self::Heart | Self::RestingHeart => "bpm",
            Self::Hrv => "ms",
            Self::Sleep => "",
            Self::Temperature => units.temperature_symbol(),
            Self::Stress => "/ 100",
            Self::Activity => units.energy_symbol(),
        }
    }

    fn color(self, t: &Theme) -> Hsla {
        match self {
            Self::Readiness | Self::Hrv => t.readiness,
            Self::Sleep => t.sleep,
            Self::RestingHeart | Self::Heart => t.heart,
            Self::Temperature => t.temperature,
            Self::Stress => t.stress,
            Self::Steps | Self::Activity => t.activity,
        }
    }

    fn bars(self) -> bool {
        matches!(
            self,
            Self::Readiness | Self::Sleep | Self::Steps | Self::Activity
        )
    }

    fn format(self, value: f64) -> String {
        match self {
            Self::Sleep => health::duration(Some(value * 3600.0)),
            Self::Temperature => health::signed(value),
            Self::Steps | Self::Activity => health::grouped(value),
            _ => format!("{value:.0}"),
        }
    }

    fn value(self, frame: &Frame<'_>, date: &str) -> Option<f64> {
        let summary = &frame.snapshot.summary;
        let record = health::date(summary, date);
        match self {
            Self::Readiness => {
                let sleep = health::sleep_score(summary, record);
                health::readiness(summary, record, &frame.days, &sleep).value
            }
            Self::Sleep => record
                .night
                .and_then(health::sleep_time)
                .map(|seconds| seconds / 3600.0),
            Self::RestingHeart => record.night.and_then(|night| health::number(&night["rhr"])),
            Self::Hrv => record
                .night
                .and_then(|night| health::number(&night["hrv_ms"])),
            Self::Heart => {
                // The day's hourly medians, so a few minutes of 1 Hz live view can't
                // outweigh the whole day; live readings only when there are no hours.
                let hourly = health::hourly_values(&frame.snapshot.hourly_hr, date);
                if hourly.iter().any(Option::is_some) {
                    mean(hourly.into_iter().flatten().map(|(_, value)| value))
                } else {
                    let readings = frame.live.get(date).map(Vec::as_slice).unwrap_or_default();
                    mean(
                        health::heart_values(&frame.snapshot.hourly_hr, date, readings)
                            .into_iter()
                            .flatten()
                            .map(|(_, value)| value),
                    )
                }
            }
            Self::Temperature => record
                .night
                .and_then(health::temperature_change)
                .map(|celsius| health::Units::from(summary).temperature_delta(celsius)),
            Self::Stress => frame.live.get(date).and_then(|readings| {
                mean(
                    health::stress_values(readings)
                        .into_iter()
                        .flatten()
                        .map(|(_, value)| value),
                )
            }),
            Self::Steps => record
                .activity
                .and_then(|activity| health::number(&activity["steps"])),
            Self::Activity => record
                .activity
                .and_then(|activity| health::number(&activity["active_kcal"]))
                .map(|kcal| health::Units::from(summary).energy(kcal)),
        }
    }

    fn baseline(self, frame: &Frame<'_>) -> Option<f64> {
        let vitals = &frame.snapshot.summary["vitals"];
        match self {
            Self::RestingHeart => health::number(&vitals["rhr"]["baseline"]),
            Self::Hrv => health::number(&vitals["hrv"]["baseline"]),
            // The step goal, as on iPhone.
            Self::Steps => Some(health::Units::from(&frame.snapshot.summary).step_goal),
            _ => None,
        }
    }
}

fn mean(values: impl Iterator<Item = f64>) -> Option<f64> {
    let (sum, count) = values.fold((0.0, 0u32), |(sum, count), value| (sum + value, count + 1));
    (count > 0).then(|| sum / f64::from(count))
}

fn day_label(day: &str) -> String {
    chrono::NaiveDate::parse_from_str(day, "%Y-%m-%d")
        .map(|date| date.format("%-d %b").to_string())
        .unwrap_or_else(|_| day.to_owned())
}

impl Nora {
    pub fn trends(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let entity = cx.entity().downgrade();
        let range = segmented(
            &t,
            "trend-range",
            &[(14usize, "2 weeks"), (30usize, "Month")],
            self.trend_days,
            move |value, _, cx| {
                let _ = entity.update(cx, |this, cx| {
                    this.trend_days = value;
                    cx.notify();
                });
            },
        );
        let header = div()
            .flex()
            .flex_col()
            .gap(space(2.0))
            .child(
                div()
                    .flex()
                    .items_end()
                    .justify_between()
                    .gap(space(2.0))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(4.0))
                            .child(
                                div()
                                    .text_size(px(24.0))
                                    .line_height(px(30.0))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .child("Trends"),
                            )
                            .child(
                                div()
                                    .text_size(text::LABEL)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(t.text_secondary)
                                    .child(if self.trend_days == 14 {
                                        "The last two weeks"
                                    } else {
                                        "The last 30 days"
                                    }),
                            ),
                    )
                    .child(range),
            )
            .children(problem_line(self, frame));
        let page = div().flex().flex_col().gap(space(3.0)).child(header);
        if frame.days.is_empty() {
            return page
                .child(empty(
                    &t,
                    Icon::Trends,
                    "Trends need a few days",
                    "Once you have a few days of readings, you'll see how they move here.",
                ))
                .into_any_element();
        }
        let days: Vec<String> =
            frame.days[frame.days.len().saturating_sub(self.trend_days)..].to_vec();

        // Metric list with the latest value for each.
        let mut list = card(&t).gap(px(2.0)).p(px(8.0));
        for trend in Trend::ALL {
            let active = trend == self.trend;
            let latest = days
                .iter()
                .rev()
                .find_map(|day| trend.value(frame, day))
                .map(|value| trend.format(value))
                .unwrap_or_else(|| "—".into());
            let hover = t.wash(0.04);
            list = list.child(
                div()
                    .id(("trend", trend as usize))
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap(space(2.0))
                    .h(px(40.0))
                    .px(px(12.0))
                    .rounded(px(8.0))
                    .cursor_pointer()
                    .when(active, |this| this.bg(t.selected()))
                    .when(!active, |this| this.hover(move |style| style.bg(hover)))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(10.0))
                            .child(div().size(px(7.0)).rounded_full().bg(trend.color(&t)))
                            .child(
                                div()
                                    .text_size(text::BODY)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(if active { t.text } else { t.text_secondary })
                                    .child(trend.title()),
                            ),
                    )
                    .child(
                        div()
                            .text_size(text::LABEL)
                            .font_features(tabular())
                            .text_color(if active { t.text } else { t.text_secondary })
                            .child(latest),
                    )
                    .on_click(self.click(cx, move |this, _, cx| {
                        this.trend = trend;
                        cx.notify();
                    })),
            );
        }

        let trend = self.trend;
        let values: Vec<Option<f64>> = days.iter().map(|day| trend.value(frame, day)).collect();
        let present: Vec<f64> = values.iter().flatten().copied().collect();
        let color = trend.color(&t);
        let labels: Vec<(usize, String)> = if days.is_empty() {
            Vec::new()
        } else {
            let last = days.len() - 1;
            let mut labels = vec![(0, day_label(&days[0]))];
            if last >= 4 {
                labels.push((last / 2, day_label(&days[last / 2])));
            }
            if last > 0 {
                labels.push((last, day_label(&days[last])));
            }
            labels
        };
        let detail = if present.is_empty() {
            card(&t).child(card_header(&t, trend.title(), None)).child(
                div()
                    .h(px(220.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_size(text::LABEL)
                    .text_color(t.text_secondary)
                    .child("No readings in this period"),
            )
        } else {
            let average = present.iter().sum::<f64>() / present.len() as f64;
            let low = present.iter().copied().fold(f64::INFINITY, f64::min);
            let high = present.iter().copied().fold(f64::NEG_INFINITY, f64::max);
            let baseline = trend.baseline(frame);
            let units_for_scrub = trend.unit(&health::Units::from(&frame.snapshot.summary));
            let chart = if trend.bars() {
                bar_chart(
                    &t,
                    BarSpec {
                        values: values.clone(),
                        color,
                        height: 220.0,
                        x_labels: labels,
                        reference: (trend != Trend::Readiness).then_some(average),
                        highlight_last: true,
                        decimals: 0,
                        zero_based: true,
                        y_axis: true,
                        y_suffix: if trend == Trend::Sleep { "h" } else { "" },
                        scrub: Some((
                            Scrub::new(format!("trend-{trend:?}"), units_for_scrub, true),
                            days.iter().map(|day| crate::app::short_date(day)).collect(),
                        )),
                    },
                )
            } else {
                let series = values
                    .iter()
                    .enumerate()
                    .map(|(index, value)| value.map(|value| (index as f64, value)))
                    .collect();
                let mut spec = LineSpec::new(series, (0.0, (days.len().max(2) - 1) as f64), color);
                spec.height = 220.0;
                spec.gap = 1.5;
                spec.minimum_span = match trend {
                    Trend::Temperature => 1.0,
                    _ => 10.0,
                };
                spec.decimals = usize::from(trend == Trend::Temperature);
                spec.reference = baseline;
                spec.smooth = false;
                spec.dots = true;
                spec.x_labels = labels
                    .into_iter()
                    .map(|(index, label)| (index as f64, label))
                    .collect();
                line_chart(
                    &t,
                    spec.scrub(
                        Scrub::new(format!("trend-{trend:?}"), units_for_scrub, true)
                            .named(days.iter().map(|day| crate::app::short_date(day)).collect()),
                    ),
                )
            };
            let stat = |name: &str, value: String| {
                div()
                    .flex()
                    .flex_col()
                    .gap(px(4.0))
                    .child(label(&t, name.to_owned()))
                    .child(figure(
                        &t,
                        value,
                        Some(trend.unit(&health::Units::from(&frame.snapshot.summary))),
                        px(17.0),
                        t.text,
                    ))
            };
            let mut stats = div()
                .flex()
                .flex_wrap()
                .gap(space(4.0))
                .child(stat("Average", trend.format(average)))
                .child(stat("Lowest", trend.format(low)))
                .child(stat("Highest", trend.format(high)));
            if let Some(baseline) = baseline {
                stats = stats.child(stat("Your baseline", trend.format(baseline)));
            }
            card(&t)
                .child(card_header(&t, trend.title(), None))
                .child(stats)
                .child(chart)
                .child(
                    div()
                        .text_size(text::CAPTION)
                        .text_color(t.text_secondary)
                        .child(if baseline.is_some() {
                            "Dashed line: your baseline."
                        } else if trend.bars() && trend != Trend::Readiness {
                            "Dashed line: your average for the period."
                        } else {
                            ""
                        }),
                )
        };
        let body = if frame.columns > 1 {
            div()
                .flex()
                .gap(space(3.0))
                .child(div().w(px(300.0)).flex_none().child(list))
                .child(div().flex_1().min_w_0().child(detail))
        } else {
            columns(
                frame,
                vec![detail.into_any_element(), list.into_any_element()],
            )
        };
        page.child(body).into_any_element()
    }
}
