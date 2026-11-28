use std::time::Duration;

use gpui::{
    Animation, AnimationExt as _, AnyElement, Context, FontWeight, IntoElement, ParentElement,
    SharedString, Styled, Transformation, div, prelude::FluentBuilder as _, px, size,
};
use nora_desktop::{Command, Phase, Snapshot};

use crate::{
    app::{ChartRange, Frame, Nora, columns, problem_line, unix_ms},
    components::{
        ButtonKind, Icon, button, card, card_header, changing,
        charts::{LineSpec, Scrub, line_chart},
        icon, segmented, tile,
    },
    health,
    pages::clock,
    theme::{space, tabular, text},
};

/// How long ago, in plain words.
fn ago(milliseconds: u64) -> String {
    let minutes = milliseconds / 60_000;
    match minutes {
        0 => "just now".into(),
        1 => "a minute ago".into(),
        2..60 => format!("{minutes} min ago"),
        60..120 => "an hour ago".into(),
        120..1440 => format!("{} hours ago", minutes / 60),
        _ => format!("{} days ago", minutes / 1440),
    }
}

fn waiting_label(snapshot: &Snapshot) -> &'static str {
    if !snapshot.live_enabled {
        "Live readings are paused"
    } else if snapshot.phase != Phase::Connected {
        if snapshot.relay_url.is_some() {
            "Waiting for your iPhone"
        } else {
            "Waiting for your ring"
        }
    } else {
        "Waiting for a reading"
    }
}

impl Nora {
    pub fn live(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let snapshot = frame.snapshot;
        let last = snapshot.history.last();
        let bpm = snapshot.bpm.or_else(|| last.map(|reading| reading.bpm));
        let now_ms = unix_ms();
        let fresh = snapshot.live_enabled
            && snapshot.phase == Phase::Connected
            && last.is_some_and(|reading| {
                reading.unix_ms > 0 && now_ms.saturating_sub(reading.unix_ms as u64) < 9_000
            });

        let status: SharedString = if fresh {
            "Live".into()
        } else if let Some(reading) = last.filter(|reading| reading.unix_ms > 0) {
            let at = reading.unix_ms as u64;
            format!(
                "Last reading {} · {}",
                health::clock(at).unwrap_or_default(),
                ago(now_ms.saturating_sub(at))
            )
            .into()
        } else {
            waiting_label(snapshot).into()
        };

        let heart_size = 40.0;
        let heart = icon(
            Icon::HeartFilled,
            heart_size,
            if fresh { t.heart } else { t.text_tertiary },
        );
        let heart: AnyElement = match bpm.filter(|_| fresh && !frame.reduce_motion) {
            Some(bpm) => {
                let period = Duration::from_secs_f64(60.0 / bpm.clamp(30.0, 220.0));
                heart
                    .with_animation(
                        SharedString::from(format!("beat-{:.0}", bpm)),
                        Animation::new(period).repeat(),
                        |svg, delta| {
                            let pulse = if delta < 0.14 {
                                delta / 0.14
                            } else {
                                (1.0 - (delta - 0.14) / 0.4).max(0.0)
                            };
                            let scale = 1.0 + 0.13 * pulse;
                            svg.with_transformation(Transformation::scale(size(scale, scale)))
                        },
                    )
                    .into_any_element()
            }
            None => heart.into_any_element(),
        };

        let dot_color = if fresh { t.readiness } else { t.text_tertiary };
        let hero = card(&t)
            .gap(space(3.0))
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(8.0))
                            .child(div().size(px(7.0)).rounded_full().bg(dot_color))
                            .child(
                                div()
                                    .text_size(text::LABEL)
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(if fresh { t.text } else { t.text_secondary })
                                    .child(status),
                            ),
                    )
                    .child(button(
                        &t,
                        "live-toggle",
                        if snapshot.live_enabled {
                            "Pause"
                        } else {
                            "Resume"
                        },
                        ButtonKind::Secondary,
                        snapshot.paired || snapshot.relay_url.is_some(),
                        self.click(cx, |this, _, cx| {
                            let enabled = this.snapshot.live_enabled;
                            this.command(Command::SetLive(!enabled), cx);
                        }),
                    )),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(space(3.0))
                    .py(space(1.0))
                    .child(
                        div()
                            .size(px(72.0))
                            .flex_none()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(t.track(if fresh { t.heart } else { t.text_tertiary }))
                            .child(heart),
                    )
                    .child(
                        div()
                            .flex()
                            .items_end()
                            .gap(px(10.0))
                            .child(changing(
                                div()
                                    .text_size(px(88.0))
                                    .line_height(px(92.0))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .font_features(tabular())
                                    .text_color(if fresh { t.text } else { t.text_secondary })
                                    .child(health::rounded(bpm)),
                                SharedString::from(format!("bpm-{}", health::rounded(bpm))),
                                frame.reduce_motion,
                            ))
                            .child(
                                div()
                                    .pb(px(16.0))
                                    .text_size(px(17.0))
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(t.text_secondary)
                                    .child("bpm"),
                            ),
                    ),
            );

        // Trace
        let (end, end_label) = match last.filter(|reading| !fresh && reading.unix_ms > 0) {
            Some(reading) => (
                reading.unix_ms as f64 / 1000.0,
                clock(reading.unix_ms as f64 / 1000.0),
            ),
            None => (now_ms as f64 / 1000.0, "Now".to_owned()),
        };
        let minutes = self.live_range.minutes();
        let window = (end - f64::from(minutes * 60), end);
        let readings: Vec<_> = snapshot.history.iter().collect();
        let mut spec = LineSpec::new(
            health::recent_trace(&readings, window, 5, |reading| Some(reading.bpm)),
            window,
            t.heart,
        );
        spec.height = 200.0;
        spec.gap = 20.0;
        spec.minimum_span = 30.0;
        spec.end_dot = true;
        spec.empty = "No readings yet";
        spec.x_labels = vec![
            (window.0, format!("−{minutes} min")),
            (
                window.0 + f64::from(minutes * 30),
                format!("−{} min", minutes / 2),
            ),
            (window.1, end_label),
        ];
        let entity = cx.entity().downgrade();
        let trace = card(&t)
            .child(card_header(
                &t,
                "Heart rate",
                Some(
                    segmented(
                        &t,
                        "live-range",
                        &[
                            (ChartRange::TwoMinutes, "2 min"),
                            (ChartRange::TenMinutes, "10 min"),
                        ],
                        self.live_range,
                        move |value, _, cx| {
                            let _ = entity.update(cx, |this, cx| {
                                this.live_range = value;
                                cx.notify();
                            });
                        },
                    )
                    .into_any_element(),
                ),
            ))
            .child(line_chart(
                &t,
                spec.scrub(Scrub::new("live-heart", "bpm", false)),
            ));

        let hrv = snapshot
            .hrv
            .or_else(|| last.and_then(|reading| reading.hrv));
        let stress = snapshot
            .stress
            .or_else(|| last.and_then(|reading| reading.stress));
        let extras = card(&t)
            .when(frame.columns > 1, |this| this.h_full())
            .child(card_header(
                &t,
                if fresh {
                    "Right now"
                } else {
                    "At the last reading"
                },
                None,
            ))
            .child(
                div()
                    .grid()
                    .grid_cols(2)
                    .gap(space(3.0))
                    .child(tile(
                        &t,
                        "HRV",
                        health::rounded(hrv),
                        "ms",
                        t.readiness,
                        None,
                    ))
                    .child(tile(
                        &t,
                        "Stress",
                        health::rounded(stress),
                        "/ 100",
                        t.stress,
                        Some("Estimated from HRV".into()),
                    )),
            );

        div()
            .flex()
            .flex_col()
            .gap(space(3.0))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(space(2.0))
                    .child(
                        div()
                            .text_size(px(24.0))
                            .line_height(px(30.0))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child("Live"),
                    )
                    .children(problem_line(self, frame)),
            )
            .child(columns(
                frame,
                vec![
                    hero.when(frame.columns > 1, |this| this.h_full())
                        .into_any_element(),
                    extras.into_any_element(),
                ],
            ))
            .child(trace)
            .into_any_element()
    }
}
