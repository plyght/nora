//! The application shell: state, polling the desktop worker, the sidebar and page frame.

use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use gpui::{
    AnyElement, App, AppContext as _, Bounds, ClickEvent, Context, Div, Entity, FocusHandle,
    FontWeight, IntoElement, KeyBinding, ParentElement, Render, SharedString, Styled,
    TitlebarOptions, Window, WindowBounds, WindowDecorations, WindowOptions, actions, div,
    prelude::*, px, size,
};
use nora_desktop::{Command, Desktop, Phase, RelayPairing, Snapshot};
use serde::{Deserialize, Serialize};

use crate::{
    components::{
        self, ButtonKind, Icon, button, icon, notice, reveal,
        text_input::{self, TextInput},
    },
    health::{self, LiveDays},
    theme::{self, Appearance, Metric, SERIF_FONT, Theme, UI_FONT, space, text},
};

actions!(
    nora,
    [
        ShowToday,
        ShowSleep,
        ShowActivity,
        ShowTrends,
        ShowLive,
        ShowSettings
    ]
);

fn bind_navigation(cx: &mut App) {
    cx.bind_keys([
        KeyBinding::new("ctrl-1", ShowToday, None),
        KeyBinding::new("ctrl-2", ShowSleep, None),
        KeyBinding::new("ctrl-3", ShowActivity, None),
        KeyBinding::new("ctrl-4", ShowTrends, None),
        KeyBinding::new("ctrl-5", ShowLive, None),
        KeyBinding::new("ctrl-,", ShowSettings, None),
    ]);
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Page {
    Today,
    Sleep,
    Activity,
    Trends,
    Live,
    Ask,
    Settings,
}

impl Page {
    pub const ALL: [Self; 7] = [
        Self::Today,
        Self::Sleep,
        Self::Activity,
        Self::Trends,
        Self::Live,
        Self::Ask,
        Self::Settings,
    ];

    pub fn title(self) -> &'static str {
        match self {
            Self::Today => "Today",
            Self::Sleep => "Sleep",
            Self::Activity => "Activity",
            Self::Trends => "Trends",
            Self::Live => "Live",
            Self::Ask => "Ask Nora",
            Self::Settings => "Settings",
        }
    }

    fn icon(self) -> Icon {
        match self {
            Self::Today => Icon::Today,
            Self::Sleep => Icon::Sleep,
            Self::Activity => Icon::Activity,
            Self::Trends => Icon::Trends,
            Self::Live => Icon::Live,
            Self::Ask => Icon::Sparkles,
            Self::Settings => Icon::Settings,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ChartRange {
    Day,
    TwoMinutes,
    TenMinutes,
}

impl ChartRange {
    pub fn minutes(self) -> u32 {
        match self {
            Self::Day => 24 * 60,
            Self::TwoMinutes => 2,
            Self::TenMinutes => 10,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Confirmation {
    Pair,
    Forget,
    FactoryReset,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
pub struct DisplaySettings {
    pub reduce_motion: bool,
    pub appearance: Appearance,
}

pub struct Inputs {
    pub relay_url: Entity<TextInput>,
    pub relay_token: Entity<TextInput>,
    pub ring_key: Entity<TextInput>,
    pub confirm_serial: Entity<TextInput>,
    pub backup: Entity<TextInput>,
    pub export: Entity<TextInput>,
}

pub struct Nora {
    pub desktop: Desktop,
    pub data_directory: PathBuf,
    pub snapshot: Arc<Snapshot>,
    pub page: Page,
    page_changes: usize,
    pub day: Option<String>,
    pub focus: Metric,
    pub day_range: ChartRange,
    pub live_range: ChartRange,
    pub trend: crate::pages::trends::Trend,
    pub trend_days: usize,
    pub settings: DisplaySettings,
    settings_path: PathBuf,
    /// A problem with the last thing the person asked for (shown calmly, then cleared).
    pub message: Option<String>,
    pub open: HashSet<&'static str>,
    pub confirmation: Option<Confirmation>,
    pub inputs: Inputs,
    pub copied_until: Option<Instant>,
    opened: Instant,
    focus_handle: FocusHandle,
    pub pairing: Option<RelayPairing>,
    pub ask: crate::pages::ask::AskState,
}

/// What every page needs for one frame.
pub struct Frame<'a> {
    pub t: Theme,
    pub snapshot: &'a Snapshot,
    pub days: Vec<String>,
    pub day: Option<String>,
    pub live: LiveDays<'a>,
    pub columns: usize,
    pub reduce_motion: bool,
    pub now: f64,
}

impl Frame<'_> {
    pub fn day(&self) -> Option<health::Day<'_>> {
        self.day
            .as_deref()
            .map(|date| health::date(&self.snapshot.summary, date))
    }
}

pub fn open(cx: &mut App, desktop: Desktop, data_directory: PathBuf) -> gpui::Result<()> {
    let settings_path = display_settings_path();
    let settings: DisplaySettings = fs::read(&settings_path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default();
    cx.set_global(Theme::new(settings.appearance));
    theme::load_fonts(cx);
    text_input::bind_keys(cx);
    bind_navigation(cx);

    let bounds = Bounds::centered(None, size(px(1180.0), px(800.0)), cx);
    let icon = image::load_from_memory(include_bytes!(
        "../../../ios/Nora/Assets.xcassets/AppIcon.appiconset/icon.png"
    ))
    .ok()
    .map(|image| {
        Arc::new(
            image
                .resize(256, 256, image::imageops::FilterType::Lanczos3)
                .into_rgba8(),
        )
    });
    let options = WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(bounds)),
        titlebar: Some(TitlebarOptions {
            title: Some("Nora".into()),
            ..Default::default()
        }),
        app_id: Some("com.plyght.nora".into()),
        window_min_size: Some(size(px(520.0), px(560.0))),
        window_decorations: Some(WindowDecorations::Server),
        icon,
        ..Default::default()
    };
    let window = cx.open_window(options, |window, cx| {
        cx.new(|cx| Nora::new(window, cx, desktop, data_directory, settings, settings_path))
    })?;
    // Focus the root so the navigation shortcuts work before anything is clicked.
    window.update(cx, |nora, window, cx| window.focus(&nora.focus_handle, cx))?;
    cx.on_window_closed(|cx, _| {
        if cx.windows().is_empty() {
            cx.quit();
        }
    })
    .detach();
    Ok(())
}

impl Nora {
    fn new(
        _window: &mut Window,
        cx: &mut Context<Self>,
        desktop: Desktop,
        data_directory: PathBuf,
        settings: DisplaySettings,
        settings_path: PathBuf,
    ) -> Self {
        let snapshot = Arc::new(desktop.snapshot());
        let data_directory_for_ask = data_directory.clone();
        let inputs = Inputs {
            relay_url: cx.new(|cx| {
                let mut input =
                    TextInput::new(cx, "https://your-relay.your-tailnet.ts.net:8443", false);
                if let Some(url) = &snapshot.relay_url {
                    input.set_text(url, cx);
                }
                input
            }),
            relay_token: cx.new(|cx| TextInput::new(cx, "Read token", true)),
            ring_key: cx.new(|cx| TextInput::new(cx, "32-character ring key", true)),
            confirm_serial: cx.new(|cx| TextInput::new(cx, "Ring serial", false)),
            backup: cx.new(|cx| {
                let mut input = TextInput::new(cx, "Backup file", false);
                input.set_text(&home_file("nora-backup.sqlite"), cx);
                input
            }),
            export: cx.new(|cx| {
                let mut input = TextInput::new(cx, "Export file", false);
                input.set_text(&home_file("nora-export.json"), cx);
                input
            }),
        };
        cx.spawn(async move |this, cx| {
            loop {
                let Ok(delay) = this.update(cx, |this, cx| this.poll(cx)) else {
                    break;
                };
                cx.background_executor().timer(delay).await;
            }
        })
        .detach();
        Self {
            desktop,
            data_directory,
            snapshot,
            page: Page::Today,
            page_changes: 0,
            day: None,
            focus: Metric::Readiness,
            day_range: ChartRange::Day,
            live_range: ChartRange::TwoMinutes,
            trend: crate::pages::trends::Trend::RestingHeart,
            trend_days: 14,
            settings,
            settings_path,
            message: None,
            open: HashSet::new(),
            confirmation: None,
            inputs,
            copied_until: None,
            opened: Instant::now(),
            focus_handle: cx.focus_handle(),
            pairing: nora_desktop::local_relay_pairing().ok().flatten(),
            ask: crate::pages::ask::AskState::new(
                cx.new(|cx| TextInput::new(cx, "Ask anything", false)),
                &data_directory_for_ask,
            ),
        }
    }

    fn poll(&mut self, cx: &mut Context<Self>) -> Duration {
        self.snapshot = Arc::new(self.desktop.snapshot());
        self.pairing = nora_desktop::local_relay_pairing().ok().flatten();
        cx.notify();
        let snapshot = &self.snapshot;
        if self.opened.elapsed() < Duration::from_secs(2) {
            Duration::from_millis(180)
        } else if self.page == Page::Live
            && snapshot.live_enabled
            && snapshot.phase == Phase::Connected
        {
            Duration::from_millis(350)
        } else if self.page == Page::Settings && self.pairing.is_some() {
            // The pairing countdown ticks every second.
            Duration::from_secs(1)
        } else if snapshot.relay_discovering
            || snapshot.syncing
            || matches!(snapshot.phase, Phase::Connecting | Phase::Scanning)
        {
            Duration::from_millis(650)
        } else {
            Duration::from_secs(2)
        }
    }

    pub fn command(&mut self, command: Command, cx: &mut Context<Self>) {
        self.message = self
            .desktop
            .command(command)
            .err()
            .map(|error| error.to_string());
        self.snapshot = Arc::new(self.desktop.snapshot());
        cx.notify();
    }

    pub fn navigate(&mut self, page: Page, cx: &mut Context<Self>) {
        if self.page != page {
            self.page = page;
            self.page_changes += 1;
            self.message = None;
            cx.notify();
        }
    }

    pub fn toggle_open(&mut self, key: &'static str, cx: &mut Context<Self>) {
        if !self.open.remove(key) {
            self.open.insert(key);
        }
        cx.notify();
    }

    pub fn save_settings(&mut self, cx: &mut Context<Self>) {
        cx.set_global(Theme::new(self.settings.appearance));
        if let Err(error) = save_settings(&self.settings_path, &self.settings) {
            self.message = Some(format!("Couldn't save display settings: {error}"));
        }
        cx.notify();
    }

    pub fn click(
        &self,
        cx: &mut Context<Self>,
        f: impl Fn(&mut Self, &mut Window, &mut Context<Self>) + 'static,
    ) -> impl Fn(&ClickEvent, &mut Window, &mut App) + 'static {
        cx.listener(move |this, _: &ClickEvent, window, cx| f(this, window, cx))
    }

    /// The person-facing state of the data connection: a short title and whether it's healthy.
    pub fn connection(snapshot: &Snapshot) -> (&'static str, String, bool) {
        let healthy = snapshot.phase == Phase::Connected;
        if snapshot.relay_url.is_some() {
            let detail = match snapshot.phase {
                Phase::Connected if snapshot.syncing => "Updating".to_owned(),
                Phase::Connected => "Connected".to_owned(),
                Phase::Scanning | Phase::Connecting => "Connecting".to_owned(),
                Phase::Reconnecting | Phase::Idle if snapshot.error.is_some() => {
                    "Offline".to_owned()
                }
                Phase::Reconnecting => "Reconnecting".to_owned(),
                Phase::Idle => "Paused".to_owned(),
            };
            ("iPhone", detail, healthy)
        } else {
            let detail = match snapshot.phase {
                Phase::Connected if snapshot.syncing => "Syncing".to_owned(),
                Phase::Connected => "Connected".to_owned(),
                Phase::Scanning => "Looking for rings".to_owned(),
                Phase::Connecting => "Connecting".to_owned(),
                Phase::Reconnecting => "Reconnecting".to_owned(),
                Phase::Idle if snapshot.paired => "Not connected".to_owned(),
                Phase::Idle => "Not set up".to_owned(),
            };
            ("Ring", detail, healthy)
        }
    }

    /// A calm sentence for problems, with known transport errors put in plain words.
    pub fn problem(&self) -> Option<String> {
        let raw = self.message.as_ref().or(self.snapshot.error.as_ref())?;
        let lower = raw.to_lowercase();
        if self.snapshot.relay_url.is_some()
            && (lower.contains("relay") || lower.contains("connect") || lower.contains("reach"))
        {
            return Some(if self.snapshot.summary.is_null() {
                "Your iPhone isn't reachable right now. Nora will keep trying.".to_owned()
            } else {
                "Your iPhone isn't reachable right now, so these are your saved readings."
                    .to_owned()
            });
        }
        Some(friendly(raw))
    }

    /// The top bar: wordmark, the page switcher as one segmented control, and the
    /// connection status beside the settings button.
    fn top_bar(&self, t: &Theme, width: f32, cx: &mut Context<Self>) -> Div {
        let snapshot = &self.snapshot;
        let (source, detail, healthy) = Self::connection(snapshot);
        let battery = snapshot.battery_percent.map(f64::from).or_else(|| {
            health::battery_history(&snapshot.summary, unix_seconds())
                .last()
                .map(|reading| reading.percent)
        });
        let labels = width >= 760.0;
        let roomy = width >= 1000.0;
        let mut switcher = div()
            .flex()
            .flex_none()
            .items_center()
            .gap(px(2.0))
            .p(px(3.0))
            .rounded(px(12.0))
            .bg(t.surface)
            .border_1()
            .border_color(t.hairline);
        for page in Page::ALL.into_iter().filter(|page| *page != Page::Settings) {
            let active = self.page == page;
            let hover = t.wash(0.05);
            switcher = switcher.child(
                div()
                    .id(("nav", page as usize))
                    .flex()
                    .items_center()
                    .justify_center()
                    .gap(px(8.0))
                    .h(px(32.0))
                    .px(px(if labels { 14.0 } else { 12.0 }))
                    .rounded(px(9.0))
                    .cursor_pointer()
                    .text_size(text::LABEL)
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(if active { t.text } else { t.text_secondary })
                    .when(active, |this| {
                        // A raised pill: the lighter tone in each appearance.
                        this.bg(if t.dark() { t.raised } else { t.canvas })
                            .shadow_sm()
                    })
                    .when(!active, |this| this.hover(move |style| style.bg(hover)))
                    .child(icon(
                        page.icon(),
                        16.0,
                        if active { t.text } else { t.text_secondary },
                    ))
                    .when(labels, |this| this.child(page.title()))
                    .on_click(self.click(cx, move |this, _, cx| this.navigate(page, cx))),
            );
        }
        let status = div()
            .id("status")
            .flex()
            .items_center()
            .gap(px(8.0))
            .h(px(32.0))
            .px(px(10.0))
            .rounded(px(9.0))
            .child(
                div()
                    .size(px(7.0))
                    .flex_none()
                    .rounded_full()
                    .bg(if healthy {
                        t.readiness
                    } else {
                        t.text_secondary
                    }),
            )
            .when(roomy, |this| {
                let mut text_value = format!("{source} · {detail}");
                if let Some(battery) = battery {
                    text_value.push_str(&format!("  ·  Ring {battery:.0}%"));
                }
                this.child(
                    div()
                        .text_size(text::LABEL)
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(t.text_secondary)
                        .whitespace_nowrap()
                        .child(text_value),
                )
            });
        let settings_active = self.page == Page::Settings;
        let hover = t.wash(0.06);
        let settings = div()
            .id("nav-settings")
            .size(px(36.0))
            .flex()
            .flex_none()
            .items_center()
            .justify_center()
            .rounded(px(10.0))
            .cursor_pointer()
            .border_1()
            .border_color(t.hairline)
            .bg(if settings_active {
                t.selected()
            } else {
                t.surface
            })
            .hover(move |style| style.bg(hover))
            .child(icon(
                Icon::Settings,
                17.0,
                if settings_active {
                    t.text
                } else {
                    t.text_secondary
                },
            ))
            .on_click(self.click(cx, |this, _, cx| this.navigate(Page::Settings, cx)));
        let side = || {
            div()
                .flex_1()
                .flex_basis(px(0.0))
                .min_w_0()
                .flex()
                .items_center()
        };
        let gutter = if width >= 900.0 { 40.0 } else { 20.0 };
        let bar = div()
            .w_full()
            .max_w(px(theme::CONTENT_MAX))
            .flex()
            .items_center()
            .gap(space(2.0))
            .child(
                side().child(
                    div()
                        .font_family(SERIF_FONT)
                        .text_size(px(24.0))
                        .text_color(t.text)
                        .child(if labels { "Nora" } else { "N" }),
                ),
            )
            .child(switcher)
            .child(
                side()
                    .justify_end()
                    .gap(px(4.0))
                    .child(status)
                    .child(settings),
            );
        // Aligned to the same column as the page content below it.
        div()
            .flex()
            .flex_none()
            .justify_center()
            .h(px(64.0))
            .px(px(gutter))
            .child(bar)
    }

    fn confirmation_overlay(&self, t: &Theme, cx: &mut Context<Self>) -> Option<AnyElement> {
        let action = self.confirmation?;
        let (title, body) = match action {
            Confirmation::Pair => (
                "Pair a reset ring",
                "Create a new ring key for a factory-reset ring. Only do this after resetting the ring.",
            ),
            Confirmation::Forget => (
                "Forget this ring",
                "Remove the saved key and disconnect. Measurements already stored on this computer stay available.",
            ),
            Confirmation::FactoryReset => (
                "Factory reset ring",
                "Erase the paired ring and its onboard measurements. This can't be undone.",
            ),
        };
        let serial = self.snapshot.serial.clone();
        let typed = self.inputs.confirm_serial.read(cx).text().trim().to_owned();
        let can_confirm = action != Confirmation::FactoryReset
            || serial.as_deref().is_some_and(|serial| serial == typed);
        let dialog = components::card(t)
            .w(px(400.0))
            .gap(space(2.0))
            .shadow_lg()
            .child(
                div()
                    .text_size(px(17.0))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title),
            )
            .child(components::body(t, body))
            .when(action == Confirmation::FactoryReset, |this| {
                this.when_some(serial.clone(), |this, serial| {
                    this.child(components::label(
                        t,
                        format!("Type the ring serial ({serial}) to continue."),
                    ))
                })
                .child(self.inputs.confirm_serial.clone())
            })
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap(px(8.0))
                    .pt(px(8.0))
                    .child(button(
                        t,
                        "confirm-cancel",
                        "Cancel",
                        ButtonKind::Secondary,
                        true,
                        self.click(cx, |this, _, cx| {
                            this.confirmation = None;
                            cx.notify();
                        }),
                    ))
                    .child(button(
                        t,
                        "confirm-ok",
                        title,
                        ButtonKind::Primary,
                        can_confirm,
                        self.click(cx, move |this, _, cx| {
                            let action = this.confirmation.take();
                            match action {
                                Some(Confirmation::Pair) => this.command(Command::Pair(None), cx),
                                Some(Confirmation::Forget) => this.command(Command::Forget, cx),
                                Some(Confirmation::FactoryReset) => {
                                    if let Some(serial) = this.snapshot.serial.clone() {
                                        this.command(Command::FactoryReset(serial), cx);
                                    }
                                }
                                None => {}
                            }
                            cx.notify();
                        }),
                    )),
            );
        Some(
            div()
                .absolute()
                .inset_0()
                .flex()
                .items_center()
                .justify_center()
                .bg(gpui::black().opacity(0.55))
                .child(dialog)
                .into_any_element(),
        )
    }
}

impl Render for Nora {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = theme::theme(cx);
        let viewport = window.viewport_size();
        let width = f32::from(viewport.width);
        let gutter = if width >= 900.0 { 40.0 } else { 20.0 };
        let content_width = (width - gutter * 2.0).min(theme::CONTENT_MAX);
        let columns = if content_width >= 760.0 { 2 } else { 1 };

        let snapshot = Arc::clone(&self.snapshot);
        let live = if matches!(self.page, Page::Live | Page::Settings) {
            LiveDays::new()
        } else {
            health::live_days(&snapshot.history)
        };
        let days = health::days(&snapshot.summary, &snapshot.hourly_hr, &live);
        let day = self
            .day
            .as_ref()
            .filter(|selected| days.contains(selected))
            .or_else(|| days.last())
            .cloned();
        let frame = Frame {
            t,
            snapshot: &snapshot,
            days,
            day,
            live,
            columns,
            reduce_motion: self.settings.reduce_motion,
            now: unix_seconds(),
        };
        let page = match self.page {
            Page::Today => self.today(&frame, cx),
            Page::Sleep => self.sleep(&frame, cx),
            Page::Activity => self.activity(&frame, cx),
            Page::Trends => self.trends(&frame, cx),
            Page::Live => self.live(&frame, cx),
            Page::Ask => self.ask_page(&frame, cx),
            Page::Settings => self.settings_page(&frame, cx),
        };
        let page = reveal(
            div().w_full().flex().flex_col().gap(space(3.0)).child(page),
            ("page", self.page_changes),
            220,
            self.settings.reduce_motion,
            |el, delta| el.opacity(delta).mt(px(6.0 * (1.0 - delta))),
        );
        let top_bar = self.top_bar(&t, width, cx);
        let overlay = self.confirmation_overlay(&t, cx);
        div()
            .size_full()
            .relative()
            .flex()
            .flex_col()
            .track_focus(&self.focus_handle)
            .on_action(cx.listener(|this, _: &ShowToday, _, cx| this.navigate(Page::Today, cx)))
            .on_action(cx.listener(|this, _: &ShowSleep, _, cx| this.navigate(Page::Sleep, cx)))
            .on_action(
                cx.listener(|this, _: &ShowActivity, _, cx| this.navigate(Page::Activity, cx)),
            )
            .on_action(cx.listener(|this, _: &ShowTrends, _, cx| this.navigate(Page::Trends, cx)))
            .on_action(cx.listener(|this, _: &ShowLive, _, cx| this.navigate(Page::Live, cx)))
            .on_action(
                cx.listener(|this, _: &ShowSettings, _, cx| this.navigate(Page::Settings, cx)),
            )
            .bg(t.canvas)
            .text_color(t.text)
            .font_family(UI_FONT)
            .text_size(text::BODY)
            .child(top_bar)
            .child(
                div()
                    .id(("content", self.page as usize))
                    .flex_1()
                    .min_h_0()
                    .w_full()
                    .overflow_y_scroll()
                    .child(
                        div()
                            .w_full()
                            .flex()
                            .justify_center()
                            .px(px(gutter))
                            .pt(space(2.0))
                            .pb(space(6.0))
                            .child(
                                div()
                                    .w_full()
                                    .min_w_0()
                                    .max_w(px(theme::CONTENT_MAX))
                                    .child(page),
                            ),
                    ),
            )
            .children(overlay)
    }
}

/// Lays children side by side when there's room, stacked otherwise.
pub fn columns(frame: &Frame<'_>, children: Vec<AnyElement>) -> Div {
    let wide = frame.columns > 1;
    div()
        .flex()
        .gap(space(3.0))
        .when(!wide, |this| this.flex_col())
        .children(children.into_iter().map(move |child| {
            div()
                .flex()
                .flex_col()
                .min_w_0()
                .when(wide, |this| this.flex_1().flex_basis(px(0.0)))
                .child(child)
        }))
}

/// Page header: an optional title, the date line, and the day stepper.
pub fn page_header(
    nora: &Nora,
    frame: &Frame<'_>,
    title: Option<&str>,
    cx: &mut Context<Nora>,
) -> Div {
    let t = &frame.t;
    let date_line = frame.day.as_deref().map(long_date).unwrap_or_default();
    let left = div()
        .flex()
        .flex_col()
        .gap(px(4.0))
        .when_some(title, |this, title| {
            this.child(
                div()
                    .text_size(px(24.0))
                    .line_height(px(30.0))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title.to_owned()),
            )
        })
        .child(
            div()
                .text_size(text::LABEL)
                .font_weight(FontWeight::MEDIUM)
                .text_color(t.text_secondary)
                .child(date_line),
        );
    div()
        .flex()
        .items_end()
        .justify_between()
        .gap(space(2.0))
        .child(left)
        .children(day_stepper(nora, frame, cx))
}

fn day_stepper(nora: &Nora, frame: &Frame<'_>, cx: &mut Context<Nora>) -> Option<Div> {
    let t = frame.t;
    let current = frame.day.clone()?;
    let index = frame.days.iter().position(|day| *day == current)?;
    let previous = index.checked_sub(1).map(|index| frame.days[index].clone());
    let next = frame.days.get(index + 1).cloned();
    let latest = frame.days.last().cloned();
    let is_latest = latest.as_deref() == Some(current.as_str());
    let back_to_latest = (!is_latest).then(|| {
        nora.click(cx, |this, _, cx| {
            this.day = None;
            cx.notify();
        })
    });
    let center_label: SharedString = if is_latest {
        "Today".into()
    } else {
        short_date(&current).into()
    };
    Some(
        div()
            .flex()
            .flex_none()
            .items_center()
            .gap(px(2.0))
            .p(px(2.0))
            .rounded(px(8.0))
            .bg(t.selected())
            .child(stepper_arrow(
                nora,
                &t,
                cx,
                "day-previous",
                Icon::ChevronLeft,
                previous,
            ))
            .child(
                div()
                    .id("day-latest")
                    .min_w(px(76.0))
                    .h(px(28.0))
                    .px(px(8.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded(px(6.0))
                    .text_size(text::LABEL)
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(t.text)
                    .child(center_label)
                    .when_some(back_to_latest, |this, on_click| {
                        let hover = t.wash(0.06);
                        this.cursor_pointer()
                            .hover(move |style| style.bg(hover))
                            .on_click(on_click)
                    }),
            )
            .child(stepper_arrow(
                nora,
                &t,
                cx,
                "day-next",
                Icon::ChevronRight,
                next,
            )),
    )
}

fn stepper_arrow(
    nora: &Nora,
    t: &Theme,
    cx: &mut Context<Nora>,
    id: &'static str,
    glyph: Icon,
    target: Option<String>,
) -> gpui::Stateful<Div> {
    let enabled = target.is_some();
    let hover = t.wash(0.06);
    div()
        .id(id)
        .size(px(28.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(6.0))
        .child(icon(
            glyph,
            16.0,
            if enabled {
                t.text_secondary
            } else {
                t.text_tertiary.opacity(0.5)
            },
        ))
        .when_some(target, |this, target| {
            this.cursor_pointer()
                .hover(move |style| style.bg(hover))
                .on_click(nora.click(cx, move |this, _, cx| {
                    this.day = Some(target.clone());
                    cx.notify();
                }))
        })
}

/// The calm problem line under a page header, if anything is wrong.
/// Nora's own messages are plain sentences and pass through. Anything that reads
/// like an internal error (database, OS or parser output) becomes a plain sentence,
/// so developer text never reaches the banner.
fn friendly(raw: &str) -> String {
    let lower = raw.to_lowercase();
    let technical = [
        "sqlite", "database", "os error", "error:", "errno", "::", "{", "panicked", "json",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
        || raw.len() > 160;
    if !technical {
        return raw.to_owned();
    }
    if lower.contains("sqlite") || lower.contains("database") || lower.contains("disk") {
        "Nora couldn't save your readings on this computer. Check that there's free disk space."
            .to_owned()
    } else {
        "Something went wrong. Nora will keep trying.".to_owned()
    }
}

pub fn problem_line(nora: &Nora, frame: &Frame<'_>) -> Option<AnyElement> {
    nora.problem()
        .map(|message| notice(&frame.t, message).into_any_element())
        .or_else(|| {
            frame
                .snapshot
                .notice
                .clone()
                .map(|message| notice(&frame.t, message).into_any_element())
        })
}

pub fn long_date(day: &str) -> String {
    chrono::NaiveDate::parse_from_str(day, "%Y-%m-%d")
        .map(|date| date.format("%A, %-d %B").to_string())
        .unwrap_or_else(|_| day.to_owned())
}

pub fn short_date(day: &str) -> String {
    chrono::NaiveDate::parse_from_str(day, "%Y-%m-%d")
        .map(|date| date.format("%a %-d %b").to_string())
        .unwrap_or_else(|_| day.to_owned())
}

pub fn unix_seconds() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

pub fn unix_ms() -> u64 {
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
