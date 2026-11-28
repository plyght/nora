use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use eframe::egui::{self, Color32, RichText, Ui};
use nora_desktop::{Command, Desktop, Phase, Reading, Snapshot, mcp};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    health::{self, BatteryStatus, Day, LiveDays, Score},
    visual::{self, ACTIVITY, Finish, HEART, PlotTime, READINESS, SECONDARY, SLEEP},
};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Page {
    Today,
    Sleep,
    Activity,
    Trends,
    Live,
    Ring,
}

impl Page {
    const ALL: [Self; 6] = [
        Self::Today,
        Self::Sleep,
        Self::Activity,
        Self::Trends,
        Self::Live,
        Self::Ring,
    ];

    fn title(self) -> &'static str {
        match self {
            Self::Today => "Today",
            Self::Sleep => "Sleep",
            Self::Activity => "Activity",
            Self::Trends => "Trends",
            Self::Live => "Live",
            Self::Ring => "Settings",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Trend {
    Readiness,
    Heart,
    RestingHeart,
    Hrv,
    Sleep,
    Temperature,
    Stress,
    Steps,
    Activity,
}

impl Trend {
    const ALL: [Self; 9] = [
        Self::Readiness,
        Self::Heart,
        Self::RestingHeart,
        Self::Hrv,
        Self::Sleep,
        Self::Temperature,
        Self::Stress,
        Self::Steps,
        Self::Activity,
    ];

    fn title(self) -> &'static str {
        match self {
            Self::Readiness => "Readiness",
            Self::Heart => "Heart rate",
            Self::RestingHeart => "Resting HR",
            Self::Hrv => "HRV",
            Self::Sleep => "Total sleep",
            Self::Temperature => "Temperature",
            Self::Stress => "Recorded stress",
            Self::Steps => "Steps",
            Self::Activity => "Active energy",
        }
    }

    fn unit(self) -> &'static str {
        match self {
            Self::Readiness => "",
            Self::Heart | Self::RestingHeart => "bpm",
            Self::Hrv => "ms",
            Self::Sleep => "hours",
            Self::Temperature => "°C",
            Self::Stress => "/ 100",
            Self::Steps => "steps",
            Self::Activity => "kcal",
        }
    }

    fn color(self) -> Color32 {
        match self {
            Self::Heart | Self::RestingHeart => HEART,
            Self::Hrv | Self::Readiness | Self::Temperature => READINESS,
            Self::Sleep | Self::Stress => SLEEP,
            Self::Steps | Self::Activity => ACTIVITY,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ScoreFocus {
    Readiness,
    Sleep,
    Activity,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ChartRange {
    Day,
    TwoMinutes,
    TenMinutes,
}

impl ChartRange {
    const RECENT: [Self; 2] = [Self::TwoMinutes, Self::TenMinutes];

    fn title(self) -> &'static str {
        match self {
            Self::Day => "Day",
            Self::TwoMinutes => "2 min",
            Self::TenMinutes => "10 min",
        }
    }

    fn recent_axis(self, end: f64, end_label: String, minimum_y_span: f64) -> PlotTime {
        let minutes = if self == Self::TwoMinutes { 2 } else { 10 };
        PlotTime {
            bounds: (end - f64::from(minutes * 60), end),
            labels: [
                format!("−{minutes} min"),
                format!("−{} min", minutes / 2),
                end_label,
            ],
            minimum_y_span,
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct DisplaySettings {
    reduce_motion: bool,
    finish: usize,
}

enum Confirmation {
    Pair,
    Forget,
    FactoryReset,
}

pub struct Nora {
    desktop: Desktop,
    data_directory: PathBuf,
    snapshot: Arc<Snapshot>,
    next_poll: Instant,
    opened: Instant,
    focused: bool,
    page: Page,
    trend: Trend,
    trend_range: usize,
    score_focus: ScoreFocus,
    day_chart_range: ChartRange,
    live_chart_range: ChartRange,
    day: Option<String>,
    key: String,
    backup: String,
    export: String,
    error: Option<String>,
    mcp_copied_until: Option<Instant>,
    settings: DisplaySettings,
    settings_path: PathBuf,
    confirmation: Option<Confirmation>,
    confirm_serial: String,
    show_relay_setup: bool,
    relay_url: String,
    relay_token: String,
}

impl Nora {
    pub fn new(
        context: &eframe::CreationContext<'_>,
        desktop: Desktop,
        data_directory: PathBuf,
    ) -> Self {
        visual::install(&context.egui_ctx);
        let settings_path = display_settings_path();
        let mut settings: DisplaySettings = fs::read(&settings_path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        settings.finish = settings.finish.min(Finish::VALUES.len() - 1);
        let snapshot = Arc::new(desktop.snapshot());
        let relay_url = snapshot.relay_url.clone().unwrap_or_default();
        Self {
            desktop,
            data_directory,
            snapshot,
            next_poll: Instant::now(),
            opened: Instant::now(),
            focused: false,
            page: Page::Today,
            trend: Trend::Heart,
            trend_range: 14,
            score_focus: ScoreFocus::Readiness,
            day_chart_range: ChartRange::Day,
            live_chart_range: ChartRange::TwoMinutes,
            day: None,
            key: String::new(),
            backup: home_file("nora-backup.sqlite"),
            export: home_file("nora-export.json"),
            error: None,
            mcp_copied_until: None,
            settings,
            settings_path,
            confirmation: None,
            confirm_serial: String::new(),
            show_relay_setup: false,
            relay_url,
            relay_token: String::new(),
        }
    }

    fn command(&mut self, command: Command) {
        self.error = self
            .desktop
            .command(command)
            .err()
            .map(|error| error.to_string());
        self.next_poll = Instant::now();
    }

    fn poll(&mut self, ui: &Ui) {
        let now = Instant::now();
        let (focused, minimized) = ui.input(|input| {
            let viewport = input.viewport();
            (
                viewport.focused == Some(true),
                viewport.minimized == Some(true),
            )
        });
        if now >= self.next_poll || (focused && !self.focused) {
            self.snapshot = Arc::new(self.desktop.snapshot());
            let snapshot = &self.snapshot;
            let interval = if minimized {
                Duration::from_secs(5)
            } else if now.duration_since(self.opened) < Duration::from_secs(2) {
                Duration::from_millis(180)
            } else if self.page == Page::Live
                && snapshot.live_enabled
                && snapshot.phase == Phase::Connected
            {
                Duration::from_millis(350)
            } else if snapshot.relay_discovering
                || snapshot.syncing
                || matches!(snapshot.phase, Phase::Connecting | Phase::Scanning)
            {
                Duration::from_millis(650)
            } else {
                Duration::from_secs(2)
            };
            self.next_poll = now + interval;
        }
        self.focused = focused;
        ui.ctx()
            .request_repaint_after(self.next_poll.saturating_duration_since(now));
    }

    fn render(&mut self, ui: &mut Ui, snapshot: &Snapshot) {
        ui.horizontal(|ui| {
            ui.label(RichText::new("Nora").size(28.0).strong());
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                status(ui, snapshot);
            });
        });
        ui.horizontal_wrapped(|ui| {
            for page in Page::ALL {
                if ui
                    .selectable_label(self.page == page, page.title())
                    .clicked()
                {
                    self.page = page;
                    self.next_poll = Instant::now();
                    ui.ctx().request_repaint();
                }
            }
        });
        ui.separator();
        if let Some(error) = self.error.as_ref().or(snapshot.error.as_ref()) {
            ui.label(RichText::new(error).color(HEART));
        } else if let Some(notice) = &snapshot.notice {
            visual::hint(ui, notice);
        }
        if snapshot.syncing {
            ui.horizontal(|ui| {
                if !self.settings.reduce_motion {
                    ui.spinner();
                }
                visual::hint(
                    ui,
                    if snapshot.relay_url.is_some() {
                        "Refreshing relay history".into()
                    } else if snapshot.events_synced == 0 {
                        "Syncing ring history".into()
                    } else {
                        format!("Syncing ring history · {} events", snapshot.events_synced)
                    },
                );
            });
        }

        let live = if matches!(self.page, Page::Live | Page::Ring) {
            LiveDays::new()
        } else {
            health::live_days(&snapshot.history)
        };
        let day_list = health::days(&snapshot.summary, &snapshot.hourly_hr, &live);
        let day = self
            .day
            .as_deref()
            .and_then(|selected| day_list.iter().find(|day| day.as_str() == selected))
            .or_else(|| day_list.last())
            .map(String::as_str);
        egui::ScrollArea::vertical()
            .auto_shrink([false, false])
            .id_salt(self.page.title())
            .show(ui, |ui| {
                ui.add_space(4.0);
                if matches!(self.page, Page::Today | Page::Sleep | Page::Activity) && day.is_some()
                {
                    self.date_picker(ui, &day_list, day);
                }
                match self.page {
                    Page::Today => self.today(ui, snapshot, day, &day_list, &live),
                    Page::Sleep => self.sleep(
                        ui,
                        day.map(|date| health::date(&snapshot.summary, date)),
                        &snapshot.summary,
                    ),
                    Page::Activity => self.activity(
                        ui,
                        day.map(|date| health::date(&snapshot.summary, date)),
                        &day_list,
                        &snapshot.summary,
                    ),
                    Page::Trends => self.trends(ui, snapshot, &day_list, &live),
                    Page::Live => self.live(ui, snapshot),
                    Page::Ring => self.ring_settings(ui, snapshot),
                }
                ui.add_space(18.0);
            });
    }

    fn date_picker(&mut self, ui: &mut Ui, days: &[String], current: Option<&str>) {
        ui.horizontal(|ui| {
            egui::ComboBox::from_id_salt("reading_date")
                .selected_text(current.unwrap_or("Choose a date"))
                .show_ui(ui, |ui| {
                    for day in days.iter().rev() {
                        if ui.selectable_label(current == Some(day), day).clicked() {
                            self.day = Some(day.clone());
                        }
                    }
                });
        });
    }

    fn today(
        &mut self,
        ui: &mut Ui,
        snapshot: &Snapshot,
        day: Option<&str>,
        days: &[String],
        live: &LiveDays<'_>,
    ) {
        if let Some(date) = day {
            let current = health::date(&snapshot.summary, date);
            let sleep = health::sleep_score(&snapshot.summary, current);
            let readiness = health::readiness(&snapshot.summary, current, days, &sleep);
            let activity = health::activity_score(
                &snapshot.summary,
                current,
                prior_activity(&snapshot.summary, days, date),
                health::workouts(&snapshot.summary, date).len(),
            );
            let day_readings = live.get(date).map(Vec::as_slice).unwrap_or_default();

            visual::card(ui, |ui| {
                ui.horizontal(|ui| {
                    visual::ring(
                        ui,
                        Finish::VALUES[self.settings.finish],
                        match self.score_focus {
                            ScoreFocus::Readiness => readiness.value,
                            ScoreFocus::Sleep => sleep.value,
                            ScoreFocus::Activity => activity.value,
                        },
                        None,
                        self.settings.reduce_motion,
                    );
                    ui.vertical(|ui| {
                        metric(
                            ui,
                            "Readiness",
                            readiness.value,
                            "",
                            READINESS,
                            self.settings.reduce_motion,
                        );
                        metric(
                            ui,
                            "Sleep",
                            sleep.value,
                            "",
                            SLEEP,
                            self.settings.reduce_motion,
                        );
                        metric(
                            ui,
                            "Activity",
                            activity.value,
                            "",
                            ACTIVITY,
                            self.settings.reduce_motion,
                        );
                    });
                });
                ui.horizontal_wrapped(|ui| {
                    ui.selectable_value(&mut self.score_focus, ScoreFocus::Readiness, "Readiness");
                    ui.selectable_value(&mut self.score_focus, ScoreFocus::Sleep, "Sleep");
                    ui.selectable_value(&mut self.score_focus, ScoreFocus::Activity, "Activity");
                });
                let (score, color) = match self.score_focus {
                    ScoreFocus::Readiness => (&readiness, READINESS),
                    ScoreFocus::Sleep => (&sleep, SLEEP),
                    ScoreFocus::Activity => (&activity, ACTIVITY),
                };
                contributor_list(ui, score, color);
            });
            self.day_chart(ui, snapshot, date, day_readings);
            if let Some(night) = current.night {
                visual::card(ui, |ui| {
                    visual::section(ui, "Last night");
                    vital_rows(ui, night, self.settings.reduce_motion);
                });
            }
        } else {
            let relay = snapshot.relay_url.is_some();
            let configured = relay || snapshot.paired;
            visual::card(ui, |ui| {
                visual::section(
                    ui,
                    if configured {
                        "Your ring data"
                    } else {
                        "Set up your ring"
                    },
                );
                visual::hint(
                    ui,
                    if relay {
                        "Readings from your phone will appear after the relay refreshes."
                    } else if configured {
                        "Your readings will appear here after a sync."
                    } else {
                        "Connect your ring to see health data."
                    },
                );
                if !configured && ui.button("Open ring setup").clicked() {
                    self.page = Page::Ring;
                } else if configured
                    && ui
                        .add_enabled(
                            !snapshot.syncing && (relay || snapshot.phase == Phase::Connected),
                            egui::Button::new(if relay {
                                "Refresh from relay"
                            } else {
                                "Sync now"
                            }),
                        )
                        .clicked()
                {
                    self.command(Command::Sync);
                }
            });
        }
    }

    fn sleep(&self, ui: &mut Ui, day: Option<Day<'_>>, summary: &Value) {
        let Some(day) = day else {
            empty(ui, "Sleep", "No sleep data for this day.");
            return;
        };
        let score = health::sleep_score(summary, day);
        let Some(night) = day.night else {
            if score.value.is_some() || !score.contributors.is_empty() {
                visual::card(ui, |ui| {
                    metric(
                        ui,
                        "Sleep score",
                        score.value,
                        "",
                        SLEEP,
                        self.settings.reduce_motion,
                    );
                    contributor_list(ui, &score, SLEEP);
                });
            } else {
                empty(ui, "Sleep", "No sleep data for this day.");
            }
            return;
        };
        visual::card(ui, |ui| {
            visual::section(ui, "Sleep quality");
            ui.horizontal_wrapped(|ui| {
                metric(
                    ui,
                    "Sleep score",
                    score.value,
                    "",
                    SLEEP,
                    self.settings.reduce_motion,
                );
                labeled_value(ui, "Asleep", &health::duration(health::sleep_time(night)));
                if let Some(efficiency) = health::night_efficiency(night) {
                    labeled_value(ui, "Efficiency", &format!("{efficiency:.0}%"));
                }
                if let Some(latency) = health::number(&night["metrics"]["sol_min"]) {
                    labeled_value(ui, "Sleep latency", &format!("{latency:.0} min"));
                }
                labeled_value(
                    ui,
                    "In bed",
                    &health::duration(Some(health::night_span(night))),
                );
                if let (Some(start), Some(end)) = (night["start"].as_str(), night["end"].as_str()) {
                    labeled_value(ui, "Bedtime", &format!("{start} to {end}"));
                }
            });
            contributor_list(ui, &score, SLEEP);
        });
        visual::card(ui, |ui| {
            visual::section(ui, "Sleep stages");
            if let Some(stages) = night["stages_full"].as_array() {
                visual::stage_plot(ui, stages);
                ui.horizontal_wrapped(|ui| {
                    for (label, key) in [
                        ("Deep", "deep_pct"),
                        ("Light", "light_pct"),
                        ("REM", "rem_pct"),
                        ("Awake", "wake_pct"),
                    ] {
                        let text = health::number(&night[key])
                            .map_or_else(|| "—".into(), |value| format!("{value:.0}%"));
                        labeled_value(ui, label, &text);
                    }
                });
            } else {
                visual::hint(ui, "Sleep stages are unavailable for this night.");
            }
        });
        visual::card(ui, |ui| {
            visual::section(ui, "Overnight vitals");
            vital_rows(ui, night, self.settings.reduce_motion);
        });
        for (label, key, unit, color) in [
            ("Overnight heart rate", "hr", "bpm", HEART),
            ("Overnight HRV", "hrv", "ms", READINESS),
            ("Skin temperature", "temp", "°C", READINESS),
            ("Blood oxygen", "spo2", "%", SLEEP),
            ("Movement", "motion", "", ACTIVITY),
        ] {
            let samples = health::timed_values(&night["series_t"][key]);
            if samples.iter().any(Option::is_some) {
                visual::card(ui, |ui| {
                    visual::section(ui, label);
                    if !unit.is_empty() {
                        visual::hint(ui, unit);
                    }
                    visual::plot(ui, &samples, 114.0, color, None);
                });
            }
        }
    }

    fn activity(&self, ui: &mut Ui, day: Option<Day<'_>>, days: &[String], summary: &Value) {
        let Some(day) = day else {
            empty(ui, "Activity", "No activity data for this day.");
            return;
        };
        let workouts = health::workouts(summary, day.date);
        let score = health::activity_score(
            summary,
            day,
            prior_activity(summary, days, day.date),
            workouts.len(),
        );
        if day.activity.is_none()
            && workouts.is_empty()
            && score.value.is_none()
            && score.contributors.is_empty()
        {
            empty(ui, "Activity", "No activity data for this day.");
            return;
        }
        if let Some(activity) = day.activity {
            visual::card(ui, |ui| {
                visual::section(ui, "Activity");
                ui.horizontal_wrapped(|ui| {
                    metric(
                        ui,
                        "Score",
                        score.value,
                        "",
                        ACTIVITY,
                        self.settings.reduce_motion,
                    );
                    metric(
                        ui,
                        "Steps",
                        health::number(&activity["steps"]),
                        "",
                        ACTIVITY,
                        self.settings.reduce_motion,
                    );
                    metric(
                        ui,
                        "Active energy",
                        health::number(&activity["active_kcal"]),
                        "kcal",
                        ACTIVITY,
                        self.settings.reduce_motion,
                    );
                    metric(
                        ui,
                        "Total energy",
                        health::number(&activity["total_kcal"]),
                        "kcal",
                        ACTIVITY,
                        self.settings.reduce_motion,
                    );
                    metric(
                        ui,
                        "Distance",
                        health::number(&activity["distance_m"]).map(|value| value / 1000.0),
                        "km",
                        ACTIVITY,
                        self.settings.reduce_motion,
                    );
                });
                if let Some(active) = health::number(&activity["active_kcal"]) {
                    ui.add(
                        egui::ProgressBar::new((active / 500.0).clamp(0.0, 1.0) as f32)
                            .fill(ACTIVITY),
                    );
                    visual::hint(ui, format!("{active:.0} of 500 kcal daily goal"));
                }
                contributor_list(ui, &score, ACTIVITY);
            });
        } else if score.value.is_some() || !score.contributors.is_empty() {
            visual::card(ui, |ui| {
                metric(
                    ui,
                    "Activity score",
                    score.value,
                    "",
                    ACTIVITY,
                    self.settings.reduce_motion,
                );
                contributor_list(ui, &score, ACTIVITY);
            });
        }
        if let Some(profile) = day.profile.as_array() {
            let points = profile
                .iter()
                .enumerate()
                .map(|(index, value)| Some((index as f64, health::number(value)?)))
                .collect::<Vec<_>>();
            visual::card(ui, |ui| {
                visual::section(ui, "Activity through the day");
                visual::plot(ui, &points, 160.0, ACTIVITY, None);
            });
        }
        if !workouts.is_empty() {
            visual::card(ui, |ui| {
                visual::section(ui, "Workouts");
                for workout in workouts {
                    let name = workout["name"]
                        .as_str()
                        .or_else(|| workout["label"].as_str())
                        .or_else(|| workout["type"].as_str())
                        .unwrap_or("Activity");
                    ui.horizontal_wrapped(|ui| {
                        ui.label(RichText::new(name).strong());
                        if let Some((_, time)) = workout["start"]
                            .as_str()
                            .and_then(|start| start.split_once([' ', 'T']))
                        {
                            visual::hint(ui, time);
                        }
                        if let Some(minutes) = health::number(&workout["duration_min"]) {
                            visual::hint(ui, format!("{minutes:.0} min"));
                        }
                        if let Some(kcal) = health::number(&workout["active_kcal"]) {
                            visual::hint(ui, format!("{kcal:.0} kcal"));
                        }
                    });
                }
            });
        }
    }

    fn trends(
        &mut self,
        ui: &mut Ui,
        snapshot: &Snapshot,
        all_days: &[String],
        live: &LiveDays<'_>,
    ) {
        visual::card(ui, |ui| {
            visual::section(ui, "Trends");
            ui.horizontal_wrapped(|ui| {
                ui.selectable_value(&mut self.trend_range, 14, "2 weeks");
                ui.selectable_value(&mut self.trend_range, 30, "Month");
            });
            let days = &all_days[all_days.len().saturating_sub(self.trend_range)..];
            ui.horizontal_wrapped(|ui| {
                for trend in Trend::ALL {
                    ui.selectable_value(&mut self.trend, trend, trend.title());
                }
            });
            let samples = if self.trend == Trend::Heart {
                days.iter()
                    .flat_map(|day| {
                        health::heart_values(
                            &snapshot.hourly_hr,
                            day,
                            live.get(day).map(Vec::as_slice).unwrap_or_default(),
                        )
                    })
                    .collect::<Vec<_>>()
            } else {
                days.iter()
                    .enumerate()
                    .map(|(index, date)| {
                        let record = health::date(&snapshot.summary, date);
                        let value = match self.trend {
                            Trend::Heart => None,
                            Trend::Readiness => {
                                let sleep = health::sleep_score(&snapshot.summary, record);
                                health::readiness(&snapshot.summary, record, all_days, &sleep).value
                            }
                            Trend::Temperature => record.night.and_then(health::temperature_change),
                            Trend::Stress => live.get(date).and_then(|readings| {
                                let points = health::stress_values(readings);
                                let (sum, count) = points
                                    .into_iter()
                                    .flatten()
                                    .fold((0.0, 0), |(sum, count), (_, value)| {
                                        (sum + value, count + 1)
                                    });
                                (count > 0).then(|| sum / f64::from(count))
                            }),
                            Trend::RestingHeart => {
                                record.night.and_then(|night| health::number(&night["rhr"]))
                            }
                            Trend::Hrv => record
                                .night
                                .and_then(|night| health::number(&night["hrv_ms"])),
                            Trend::Sleep => record
                                .night
                                .and_then(health::sleep_time)
                                .map(|seconds| seconds / 3_600.0),
                            Trend::Steps => record
                                .activity
                                .and_then(|activity| health::number(&activity["steps"])),
                            Trend::Activity => record
                                .activity
                                .and_then(|activity| health::number(&activity["active_kcal"])),
                        };
                        value.map(|value| (index as f64, value))
                    })
                    .collect::<Vec<_>>()
            };
            let last = samples
                .iter()
                .flatten()
                .next_back()
                .map(|(_, value)| *value);
            let value = match (self.trend, last) {
                (Trend::Temperature, Some(value)) => format!("{value:+.1}"),
                (Trend::Sleep, Some(value)) => format!("{value:.1}"),
                _ => health::rounded(last),
            };
            metric_text(
                ui,
                self.trend.title(),
                &value,
                self.trend.unit(),
                self.trend.color(),
                self.settings.reduce_motion,
            );
            visual::plot(
                ui,
                &samples,
                220.0,
                self.trend.color(),
                (self.trend == Trend::Heart).then_some(7_200.0),
            );
            if let (Some(first), Some(last)) = (days.first(), days.last()) {
                visual::hint(
                    ui,
                    if first == last {
                        first.clone()
                    } else {
                        format!("{first} to {last}")
                    },
                );
            }
            let baseline = match self.trend {
                Trend::RestingHeart => {
                    health::number(&snapshot.summary["vitals"]["rhr"]["baseline"])
                }
                Trend::Hrv => health::number(&snapshot.summary["vitals"]["hrv"]["baseline"]),
                _ => None,
            };
            if let Some(baseline) = baseline {
                visual::hint(
                    ui,
                    format!("Your baseline: {baseline:.0} {}", self.trend.unit()),
                );
            }
        });
    }

    fn day_chart(&mut self, ui: &mut Ui, snapshot: &Snapshot, date: &str, readings: &[&Reading]) {
        let Some((start, end)) = health::day_plot_bounds(date) else {
            return;
        };
        visual::card(ui, |ui| {
            visual::section(ui, "Your day");
            ui.horizontal_wrapped(|ui| {
                for range in std::iter::once(ChartRange::Day).chain(ChartRange::RECENT) {
                    ui.selectable_value(&mut self.day_chart_range, range, range.title());
                }
            });
            let (heart, mut axis, gap, bucket) = if self.day_chart_range == ChartRange::Day {
                visual::hint(ui, "Hourly heart rate · bpm");
                let midpoint = health::clock(((start + (end - start) / 2.0) * 1000.0) as u64)
                    .unwrap_or_default();
                (
                    health::hourly_values(&snapshot.hourly_hr, date),
                    PlotTime {
                        bounds: (start, end),
                        labels: ["00:00".into(), midpoint, "24:00".into()],
                        minimum_y_span: 40.0,
                    },
                    5_400.0,
                    300,
                )
            } else {
                visual::hint(ui, "Recorded live heart rate · bpm · 5-second averages");
                let now = unix_ms() as f64 / 1000.0;
                let (window_end, label) = if (start..end).contains(&now) {
                    (now, "Now".into())
                } else {
                    let last = readings
                        .last()
                        .map(|reading| reading.unix_ms as f64 / 1000.0);
                    (
                        last.unwrap_or(end),
                        last.and_then(|timestamp| health::clock((timestamp * 1000.0) as u64))
                            .unwrap_or_else(|| "End of day".into()),
                    )
                };
                let axis = self.day_chart_range.recent_axis(window_end, label, 40.0);
                (
                    health::recent_trace(readings, axis.bounds, 5, |reading| Some(reading.bpm)),
                    axis,
                    20.0,
                    5,
                )
            };
            visual::timed_plot(ui, &heart, 175.0, HEART, gap, &axis);

            let stress = health::recent_trace(readings, axis.bounds, bucket, |reading| {
                reading.stress.filter(|value| (0.0..=100.0).contains(value))
            });
            if !stress.is_empty() {
                visual::hint(
                    ui,
                    if bucket == 300 {
                        "Recorded stress · 5-minute averages"
                    } else {
                        "Recorded stress · 5-second averages"
                    },
                );
                axis.minimum_y_span = 20.0;
                visual::timed_plot(
                    ui,
                    &stress,
                    130.0,
                    SLEEP,
                    if bucket == 300 { 450.0 } else { gap },
                    &axis,
                );
            }
        });
    }

    fn live(&mut self, ui: &mut Ui, snapshot: &Snapshot) {
        let last = snapshot.history.last();
        let bpm = snapshot.bpm.or_else(|| last.map(|reading| reading.bpm));
        let fresh = snapshot.live_enabled
            && snapshot.phase == Phase::Connected
            && last.is_some_and(|reading| {
                reading.unix_ms > 0 && unix_ms().saturating_sub(reading.unix_ms as u64) < 9_000
            });
        visual::card(ui, |ui| {
            ui.horizontal(|ui| {
                visual::ring(
                    ui,
                    Finish::VALUES[self.settings.finish],
                    bpm.map(|bpm| bpm / 1.8),
                    last.filter(|_| fresh).map(|reading| reading.unix_ms),
                    self.settings.reduce_motion,
                );
                ui.vertical(|ui| {
                    visual::section(ui, "Live heart rate");
                    visual::sliding_value(
                        ui,
                        "large-bpm",
                        &health::rounded(bpm),
                        38.0,
                        HEART,
                        self.settings.reduce_motion,
                    );
                    visual::hint(ui, "Beats per minute");
                    visual::hint(ui, live_label(snapshot, fresh));
                    if !fresh
                        && let Some(clock) =
                            last.and_then(|reading| health::clock(reading.unix_ms as u64))
                    {
                        visual::hint(ui, format!("Last reading at {clock}"));
                    }
                    if ui
                        .add_enabled(
                            snapshot.paired || snapshot.relay_url.is_some(),
                            egui::Button::new(if snapshot.live_enabled {
                                "Pause live"
                            } else {
                                "Resume live"
                            }),
                        )
                        .clicked()
                    {
                        self.command(Command::SetLive(!snapshot.live_enabled));
                    }
                });
            });
        });
        visual::card(ui, |ui| {
            visual::section(ui, "Heart rate trace");
            ui.horizontal_wrapped(|ui| {
                for range in ChartRange::RECENT {
                    ui.selectable_value(&mut self.live_chart_range, range, range.title());
                }
            });
            let (end, label) =
                if let Some(last) = last.filter(|reading| !fresh && reading.unix_ms > 0) {
                    (
                        last.unix_ms as f64 / 1000.0,
                        health::clock(last.unix_ms as u64).unwrap_or_else(|| "Last reading".into()),
                    )
                } else {
                    (unix_ms() as f64 / 1000.0, "Now".into())
                };
            let axis = self.live_chart_range.recent_axis(end, label, 40.0);
            let readings = snapshot.history.iter().collect::<Vec<_>>();
            let samples =
                health::recent_trace(&readings, axis.bounds, 5, |reading| Some(reading.bpm));
            visual::timed_plot(ui, &samples, 170.0, HEART, 20.0, &axis);
            visual::hint(ui, "Beats per minute · 5-second averages");
        });
        visual::card(ui, |ui| {
            ui.horizontal_wrapped(|ui| {
                metric(
                    ui,
                    "HRV",
                    snapshot
                        .hrv
                        .or_else(|| last.and_then(|reading| reading.hrv)),
                    "ms",
                    READINESS,
                    self.settings.reduce_motion,
                );
                metric(
                    ui,
                    "Estimated stress",
                    snapshot
                        .stress
                        .or_else(|| last.and_then(|reading| reading.stress)),
                    "/ 100",
                    SLEEP,
                    self.settings.reduce_motion,
                );
            });
        });
    }

    fn connection_source(&mut self, ui: &mut Ui, snapshot: &Snapshot) {
        visual::card(ui, |ui| {
            visual::section(ui, "Tailnet relay");
            ui.horizontal_wrapped(|ui| {
                if ui
                    .add_enabled(!snapshot.relay_discovering, egui::Button::new("Find Relay"))
                    .clicked()
                {
                    self.show_relay_setup = false;
                    self.relay_token.clear();
                    self.command(Command::FindRelay);
                    ui.ctx().request_repaint_after(Duration::from_millis(50));
                }
                if ui
                    .add_enabled(
                        !snapshot.relay_discovering,
                        egui::Button::new("Manual setup"),
                    )
                    .clicked()
                {
                    self.show_relay_setup = !self.show_relay_setup;
                    if let Some(url) = &snapshot.relay_url {
                        self.relay_url.clone_from(url);
                    }
                    self.relay_token.clear();
                }
                if snapshot.relay_url.is_some() && ui.button("Use Bluetooth").clicked() {
                    self.show_relay_setup = false;
                    self.relay_token.clear();
                    self.command(Command::UseDirectBluetooth);
                }
            });
            if !snapshot.relay_discovery_status.is_empty() {
                ui.horizontal_wrapped(|ui| {
                    if snapshot.relay_discovering && !self.settings.reduce_motion {
                        ui.spinner();
                    }
                    visual::hint(ui, &snapshot.relay_discovery_status);
                });
            }
            for candidate in &snapshot.relay_candidates {
                if ui.button(candidate).clicked() {
                    self.show_relay_setup = false;
                    self.relay_token.clear();
                    self.command(Command::SelectRelay(candidate.clone()));
                }
            }
            if let Some(url) = &snapshot.relay_url {
                labeled_value(ui, "Relay", url);
                if !snapshot.relay_status.is_empty() {
                    visual::hint(ui, &snapshot.relay_status);
                }
                ui.horizontal_wrapped(|ui| {
                    if ui.button("Refresh from relay").clicked() {
                        self.command(Command::Sync);
                    }
                    if matches!(
                        snapshot.phase,
                        Phase::Connected | Phase::Connecting | Phase::Reconnecting
                    ) && ui.button("Disconnect").clicked()
                    {
                        self.command(Command::Disconnect);
                    }
                });
            }
            if self.show_relay_setup {
                visual::hint(
                    ui,
                    "Read measurements from Nora on your phone over your tailnet.",
                );
                ui.label("Relay HTTPS URL");
                ui.add(
                    egui::TextEdit::singleline(&mut self.relay_url)
                        .desired_width(270.0)
                        .hint_text("https://your-device.your-tailnet.ts.net"),
                );
                ui.label("Read token");
                ui.add(
                    egui::TextEdit::singleline(&mut self.relay_token)
                        .password(true)
                        .desired_width(270.0),
                );
                if ui
                    .add_enabled(
                        self.relay_url.trim().starts_with("https://")
                            && !self.relay_token.trim().is_empty(),
                        egui::Button::new("Connect to relay"),
                    )
                    .clicked()
                {
                    self.command(Command::ConfigureRelay {
                        url: self.relay_url.trim().to_owned(),
                        token: self.relay_token.trim().to_owned(),
                    });
                    self.relay_token.clear();
                    self.show_relay_setup = false;
                }
            }
        });
    }

    fn ring_settings(&mut self, ui: &mut Ui, snapshot: &Snapshot) {
        if snapshot.relay_url.is_none() {
            self.bluetooth_settings(ui, snapshot);
        } else {
            self.confirmation = None;
            if snapshot.relay_url.is_some() && !self.show_relay_setup {
                self.ring_status(ui, snapshot);
            }
        }
        self.battery_status(ui, snapshot);
        visual::card(ui, |ui| {
            visual::section(ui, "Display");
            let mut changed = ui
                .checkbox(&mut self.settings.reduce_motion, "Reduce motion")
                .changed();
            egui::ComboBox::from_id_salt("ring_finish")
                .selected_text(Finish::VALUES[self.settings.finish].title())
                .show_ui(ui, |ui| {
                    for (index, finish) in Finish::VALUES.iter().enumerate() {
                        changed |= ui
                            .selectable_value(&mut self.settings.finish, index, finish.title())
                            .changed();
                    }
                });
            if changed {
                self.error = save_settings(&self.settings_path, &self.settings)
                    .err()
                    .map(|error| error.to_string());
            }
        });
        self.local_data(ui);
        self.mcp_settings(ui);
        egui::CollapsingHeader::new("Developer Options").show(ui, |ui| {
            self.connection_source(ui, snapshot);
        });
    }

    fn mcp_settings(&mut self, ui: &mut Ui) {
        visual::card(ui, |ui| {
            visual::section(ui, "Local MCP");
            let mut enabled = mcp::enabled(&self.data_directory);
            if ui.checkbox(&mut enabled, "Enable local MCP").changed() {
                self.mcp_copied_until = None;
                match mcp::set_enabled(&self.data_directory, enabled) {
                    Ok(()) => self.error = None,
                    Err(error) => {
                        enabled = mcp::enabled(&self.data_directory);
                        self.error = Some(error.to_string());
                    }
                }
            }
            visual::hint(
                ui,
                "Give your MCP client read-only access to saved iPhone and direct-ring measurements on this computer.",
            );
            if enabled {
                ui.horizontal_wrapped(|ui| {
                    let now = Instant::now();
                    if ui.button("Copy MCP client configuration").clicked() {
                        match mcp::client_config(&self.data_directory) {
                            Ok(config) => {
                                ui.ctx().copy_text(config);
                                self.mcp_copied_until = Some(now + Duration::from_secs(3));
                                self.error = None;
                            }
                            Err(error) => self.error = Some(error.to_string()),
                        }
                    }
                    if self.mcp_copied_until.is_some_and(|until| now < until) {
                        visual::hint(ui, "Configuration copied");
                    }
                });
            }
        });
    }

    fn bluetooth_settings(&mut self, ui: &mut Ui, snapshot: &Snapshot) {
        let connected = snapshot.phase == Phase::Connected;
        visual::card(ui, |ui| {
            visual::section(ui, "Ring connection");
            ui.horizontal_wrapped(|ui| {
                if ui
                    .add_enabled(
                        snapshot.phase != Phase::Scanning,
                        egui::Button::new("Find rings"),
                    )
                    .clicked()
                {
                    self.command(Command::Scan);
                }
                if matches!(
                    snapshot.phase,
                    Phase::Connected | Phase::Connecting | Phase::Reconnecting
                ) && ui.button("Disconnect").clicked()
                {
                    self.command(Command::Disconnect);
                }
                if ui
                    .add_enabled(
                        connected && snapshot.paired && !snapshot.syncing,
                        egui::Button::new("Sync now"),
                    )
                    .clicked()
                {
                    self.command(Command::Sync);
                }
                if ui
                    .add_enabled(connected, egui::Button::new("Find my ring"))
                    .clicked()
                {
                    self.command(Command::Locate);
                }
            });
            if snapshot.devices.is_empty() {
                visual::hint(ui, "Scan with your ring nearby.");
            }
            for device in &snapshot.devices {
                ui.horizontal(|ui| {
                    ui.label(&device.name);
                    visual::hint(ui, format!("{} dBm", device.rssi));
                    if snapshot.selected_id.as_deref() == Some(device.id.as_str()) && connected {
                        ui.label(RichText::new("Connected").color(ACTIVITY));
                    } else if ui.button("Connect").clicked() {
                        self.command(Command::Connect(device.id.clone()));
                    }
                });
            }
        });
        self.ring_status(ui, snapshot);
        visual::card(ui, |ui| {
            visual::section(ui, "Ring key");
            if snapshot.paired {
                visual::hint(ui, "A ring key is stored for this desktop.");
            }
            ui.add(
                egui::TextEdit::singleline(&mut self.key)
                    .password(true)
                    .hint_text("Existing 32-character ring key")
                    .desired_width(264.0),
            );
            ui.horizontal_wrapped(|ui| {
                let key = self
                    .key
                    .chars()
                    .filter(|character| !character.is_whitespace() && *character != '-')
                    .collect::<String>();
                if ui
                    .add_enabled(
                        connected
                            && key.len() == 32
                            && key.bytes().all(|byte| byte.is_ascii_hexdigit()),
                        egui::Button::new("Use key"),
                    )
                    .clicked()
                {
                    self.key.clear();
                    self.command(Command::Pair(Some(key)));
                }
                if ui
                    .add_enabled(connected, egui::Button::new("Pair a reset ring"))
                    .clicked()
                {
                    self.confirmation = Some(Confirmation::Pair);
                }
                if ui
                    .add_enabled(snapshot.paired, egui::Button::new("Forget ring"))
                    .clicked()
                {
                    self.confirmation = Some(Confirmation::Forget);
                }
                if ui
                    .add_enabled(
                        connected && snapshot.paired && snapshot.serial.is_some(),
                        egui::Button::new("Factory reset ring"),
                    )
                    .clicked()
                {
                    self.confirm_serial.clear();
                    self.confirmation = Some(Confirmation::FactoryReset);
                }
            });
        });
        if let Some(action) = &self.confirmation {
            let (title, body) = match action {
                Confirmation::Pair => (
                    "Pair a reset ring",
                    "Create a new ring key for a factory-reset ring. Only do this after resetting the ring.",
                ),
                Confirmation::Forget => (
                    "Forget this ring",
                    "Remove the saved key and disconnect. Measurements already stored on this desktop stay available.",
                ),
                Confirmation::FactoryReset => (
                    "Factory reset ring",
                    "Erase the paired ring and its onboard measurements. This cannot be undone.",
                ),
            };
            let mut decision = None;
            egui::Window::new(title)
                .collapsible(false)
                .resizable(false)
                .show(ui.ctx(), |ui| {
                    ui.set_max_width(330.0);
                    ui.label(body);
                    let can_confirm = if matches!(action, Confirmation::FactoryReset) {
                        if let Some(serial) = &snapshot.serial {
                            visual::hint(
                                ui,
                                format!("Enter the ring serial {serial} to continue."),
                            );
                        }
                        ui.text_edit_singleline(&mut self.confirm_serial);
                        snapshot.serial.as_deref() == Some(self.confirm_serial.trim())
                    } else {
                        true
                    };
                    ui.horizontal(|ui| {
                        if ui.button("Cancel").clicked() {
                            decision = Some(false);
                        }
                        if ui
                            .add_enabled(can_confirm, egui::Button::new(title))
                            .clicked()
                        {
                            decision = Some(true);
                        }
                    });
                });
            if let Some(confirm) = decision {
                let action = self.confirmation.take();
                if confirm {
                    match action {
                        Some(Confirmation::Pair) => self.command(Command::Pair(None)),
                        Some(Confirmation::Forget) => self.command(Command::Forget),
                        Some(Confirmation::FactoryReset) => {
                            if let Some(serial) = &snapshot.serial {
                                self.command(Command::FactoryReset(serial.clone()));
                            }
                        }
                        None => {}
                    }
                }
            }
        }
    }
    fn ring_status(&self, ui: &mut Ui, snapshot: &Snapshot) {
        if snapshot.rssi.is_none()
            && snapshot.serial.is_none()
            && snapshot.last_sync_unix_ms.is_none()
        {
            return;
        }
        visual::card(ui, |ui| {
            visual::section(ui, "Ring details");
            ui.horizontal_wrapped(|ui| {
                if let Some(rssi) = snapshot.rssi {
                    labeled_value(ui, "Signal", &format!("{rssi} dBm"));
                }
                if let Some(serial) = &snapshot.serial {
                    labeled_value(ui, "Serial", serial);
                }
                if let Some(sync) = snapshot.last_sync_unix_ms.and_then(health::clock) {
                    labeled_value(ui, "Last sync", &sync);
                }
            });
        });
    }

    fn battery_status(&self, ui: &mut Ui, snapshot: &Snapshot) {
        let now = unix_ms() as f64 / 1000.0;
        let readings = health::battery_history(&snapshot.summary, now);
        let percent = snapshot
            .battery_percent
            .map(f64::from)
            .or_else(|| readings.last().map(|reading| reading.percent));
        let status = health::battery_status(&readings, now, snapshot.battery_percent);
        let chart = health::battery_week(&readings, now);
        visual::card(ui, |ui| {
            visual::section(ui, "Ring battery");
            ui.horizontal_wrapped(|ui| {
                metric(
                    ui,
                    "Battery level",
                    percent,
                    "%",
                    ACTIVITY,
                    self.settings.reduce_motion,
                );
                match status {
                    BatteryStatus::ToFull(seconds) => {
                        labeled_value(ui, "Estimated to full", &health::battery_duration(seconds));
                    }
                    BatteryStatus::ToEmpty(seconds) => {
                        labeled_value(ui, "Estimated to empty", &health::battery_duration(seconds));
                    }
                    BatteryStatus::Full => visual::hint(ui, "Fully charged"),
                    BatteryStatus::Collecting => {
                        visual::hint(ui, "Collecting readings for an estimate")
                    }
                    BatteryStatus::Stale => {
                        visual::hint(ui, "Waiting for a recent battery reading")
                    }
                }
            });
            if chart.is_empty() {
                visual::hint(ui, "No battery readings in the last seven days.");
            } else {
                visual::battery_plot(ui, chart, now);
                ui.horizontal_wrapped(|ui| {
                    ui.label(RichText::new("━").color(SLEEP));
                    visual::hint(ui, "Battery level");
                    ui.label(RichText::new("━").color(ACTIVITY));
                    visual::hint(ui, "Level rising");
                });
            }
        });
    }

    fn local_data(&mut self, ui: &mut Ui) {
        visual::card(ui, |ui| {
            visual::section(ui, "Local data");
            ui.horizontal_wrapped(|ui| {
                ui.add(
                    egui::TextEdit::singleline(&mut self.backup)
                        .desired_width(235.0)
                        .hint_text("Backup path"),
                );
                if ui
                    .add_enabled(
                        !self.backup.trim().is_empty(),
                        egui::Button::new("Save backup"),
                    )
                    .clicked()
                {
                    self.command(Command::Backup(PathBuf::from(self.backup.trim())));
                }
            });
            ui.horizontal_wrapped(|ui| {
                ui.add(
                    egui::TextEdit::singleline(&mut self.export)
                        .desired_width(235.0)
                        .hint_text("Export path"),
                );
                if ui
                    .add_enabled(
                        !self.export.trim().is_empty(),
                        egui::Button::new("Export data"),
                    )
                    .clicked()
                {
                    self.command(Command::Export(PathBuf::from(self.export.trim())));
                }
            });
            if ui.button("Check database integrity").clicked() {
                self.command(Command::CheckIntegrity);
            }
        });
    }
}

impl eframe::App for Nora {
    fn ui(&mut self, ui: &mut Ui, _frame: &mut eframe::Frame) {
        self.poll(ui);
        let snapshot = Arc::clone(&self.snapshot);
        egui::CentralPanel::default()
            .frame(egui::Frame::new().fill(visual::CANVAS).inner_margin(18))
            .show(ui, |ui| self.render(ui, &snapshot));
    }
}

fn status(ui: &mut Ui, snapshot: &Snapshot) {
    let text = if snapshot.relay_url.is_some() {
        match snapshot.phase {
            Phase::Idle => "Relay disconnected",
            Phase::Scanning | Phase::Connecting => "Connecting to relay",
            Phase::Connected => "Relay connected",
            Phase::Reconnecting => "Reconnecting to relay",
        }
    } else {
        match snapshot.phase {
            Phase::Idle => "Ring not connected",
            Phase::Scanning => "Finding rings",
            Phase::Connecting => "Connecting",
            Phase::Connected => "Ring connected",
            Phase::Reconnecting => "Reconnecting",
        }
    };
    ui.label(
        RichText::new(text)
            .size(13.0)
            .color(if snapshot.phase == Phase::Connected {
                ACTIVITY
            } else {
                SECONDARY
            }),
    );
}

fn live_label(snapshot: &Snapshot, fresh: bool) -> &str {
    if fresh {
        "Receiving live readings"
    } else if !snapshot.live_enabled {
        "Live readings paused"
    } else if snapshot.phase != Phase::Connected {
        if snapshot.relay_url.is_some() {
            "Waiting for the relay"
        } else {
            "Waiting for the ring"
        }
    } else if matches!(snapshot.live_status.as_str(), "" | "Live" | "Paused") {
        "Waiting for a reading"
    } else {
        &snapshot.live_status
    }
}

fn metric(
    ui: &mut Ui,
    name: &str,
    value: Option<f64>,
    unit: &str,
    color: Color32,
    reduce_motion: bool,
) {
    metric_text(
        ui,
        name,
        &health::rounded(value),
        unit,
        color,
        reduce_motion,
    );
}

fn metric_text(
    ui: &mut Ui,
    name: &str,
    value: &str,
    unit: &str,
    color: Color32,
    reduce_motion: bool,
) {
    ui.push_id(name, |ui| {
        ui.vertical(|ui| {
            visual::hint(ui, name);
            ui.horizontal(|ui| {
                visual::sliding_value(ui, "metric", value, 24.0, color, reduce_motion);
                if !unit.is_empty() {
                    visual::hint(ui, unit);
                }
            });
        });
    });
}

fn labeled_value(ui: &mut Ui, name: &str, value: &str) {
    ui.vertical(|ui| {
        visual::hint(ui, name);
        ui.label(RichText::new(value).strong());
    });
}

fn contributor_list(ui: &mut Ui, score: &Score, color: Color32) {
    for item in &score.contributors {
        ui.horizontal(|ui| {
            ui.label(&item.label);
            let width = ui.available_width() * 0.55;
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                visual::hint(ui, &item.value);
                ui.add(
                    egui::ProgressBar::new(item.quality as f32)
                        .desired_width(width * 0.72)
                        .fill(color),
                );
            });
        });
    }
}

fn vital_rows(ui: &mut Ui, night: &Value, reduce_motion: bool) {
    ui.horizontal_wrapped(|ui| {
        for (label, unit, value, color) in [
            ("Resting HR", "bpm", health::number(&night["rhr"]), HEART),
            ("HRV", "ms", health::number(&night["hrv_ms"]), READINESS),
            (
                "SpO₂",
                "%",
                health::number(&night["spo2_mean"])
                    .or_else(|| health::number(&night["spo2_pct"]))
                    .or_else(|| health::number(&night["spo2"])),
                SLEEP,
            ),
            (
                "Breathing",
                "/ min",
                health::number(&night["breath_rate"]),
                SLEEP,
            ),
        ] {
            metric(ui, label, value, unit, color, reduce_motion);
        }
        if let Some(change) = health::temperature_change(night) {
            labeled_value(ui, "Temperature change", &format!("{change:+.1} °C"));
        }
        if let Some(temperature) = health::number(&night["skin_temp"]) {
            labeled_value(ui, "Skin temperature", &format!("{temperature:.1} °C"));
        }
    });
}

fn empty(ui: &mut Ui, title: &str, message: &str) {
    visual::card(ui, |ui| {
        visual::section(ui, title);
        visual::hint(ui, message);
    });
}

fn prior_activity<'a>(summary: &'a Value, days: &[String], current: &str) -> Option<&'a Value> {
    days.iter()
        .rev()
        .filter(|date| date.as_str() < current)
        .find_map(|date| summary["activity_daily"].get(date))
}

fn unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}

fn display_settings_path() -> PathBuf {
    std::env::var_os("XDG_CONFIG_HOME")
        .filter(|value| Path::new(value).is_absolute())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .unwrap_or_else(|| PathBuf::from("."))
        .join("nora")
        .join("display.json")
}

fn save_settings(
    path: &Path,
    settings: &DisplaySettings,
) -> Result<(), Box<dyn std::error::Error>> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let temporary = path.with_extension("new");
    fs::write(&temporary, serde_json::to_vec(settings)?)?;
    fs::rename(temporary, path)?;
    Ok(())
}

fn home_file(name: &str) -> String {
    std::env::var_os("HOME")
        .map_or_else(
            || PathBuf::from(name),
            |home| PathBuf::from(home).join(name),
        )
        .to_string_lossy()
        .into_owned()
}
