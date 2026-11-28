use std::{
    path::PathBuf,
    time::{Duration, Instant},
};

use gpui::{
    AnyElement, ClipboardItem, Context, Div, FontWeight, IntoElement, ParentElement, Styled, div,
    prelude::*, px,
};
use nora_desktop::{Command, Phase, RelayPairing, mcp};

use crate::{
    app::{Confirmation, Frame, Nora, problem_line, unix_ms},
    components::{
        ButtonKind, body, button, caption, card,
        charts::{LineSpec, Scrub, line_chart},
        disclosure, divider,
        qr::qr_code,
        row, segmented, switch, value_text,
    },
    health::{self, BatteryStatus},
    theme::{Appearance, MONO_FONT, Theme, space, text},
};

fn section(t: &Theme, title: &str, description: Option<&str>) -> Div {
    card(t).gap(px(4.0)).child(
        div()
            .flex()
            .flex_col()
            .gap(px(4.0))
            .pb(px(8.0))
            .child(
                div()
                    .text_size(text::TITLE)
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(title.to_owned()),
            )
            .when_some(description, |this, description| {
                this.child(
                    div()
                        .max_w(px(620.0))
                        .text_size(text::LABEL)
                        .line_height(px(19.0))
                        .text_color(t.text_secondary)
                        .child(description.to_owned()),
                )
            }),
    )
}

fn status_value(t: &Theme, text_value: String, healthy: bool) -> Div {
    div()
        .flex()
        .flex_none()
        .items_center()
        .gap(px(8.0))
        .child(div().size(px(7.0)).rounded_full().bg(if healthy {
            t.readiness
        } else {
            t.text_tertiary
        }))
        .child(value_text(t, text_value))
}

fn actions(children: Vec<AnyElement>) -> Div {
    div()
        .flex()
        .flex_wrap()
        .gap(px(8.0))
        .py(px(8.0))
        .children(children)
}

impl Nora {
    pub fn settings_page(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let header = div()
            .flex()
            .flex_col()
            .gap(space(2.0))
            .child(
                div()
                    .text_size(px(24.0))
                    .line_height(px(30.0))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child("Settings"),
            )
            .children(problem_line(self, frame));
        div()
            .flex()
            .flex_col()
            .gap(space(3.0))
            .w_full()
            .max_w(px(760.0))
            .mx_auto()
            .child(header)
            .child(self.ring_section(frame, cx))
            .child(self.sharing_section(frame, cx))
            .child(self.mcp_section(&t, cx))
            .child(self.display_section(&t, cx))
            .child(self.about_section(frame, cx))
            .into_any_element()
    }

    fn ring_section(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> Div {
        let t = frame.t;
        let snapshot = frame.snapshot;
        let relay = snapshot.relay_url.is_some();
        let connected = snapshot.phase == Phase::Connected;
        let (_, detail, healthy) = Nora::connection(snapshot);
        let mut section = section(&t, "Ring", None).child(
            row(
                &t,
                "Connection",
                Some(if relay {
                    "Readings come from Nora on your iPhone.".into()
                } else if snapshot.paired {
                    "Directly over Bluetooth while your ring is nearby.".into()
                } else {
                    "Pair your ring over Bluetooth. Keep it close while you set it up.".into()
                }),
            )
            .child(status_value(&t, detail, healthy)),
        );

        // Battery
        let now = frame.now;
        let readings = health::battery_history(&snapshot.summary, now);
        let percent = snapshot
            .battery_percent
            .map(f64::from)
            .or_else(|| readings.last().map(|reading| reading.percent));
        let estimate = match health::battery_status(&readings, now, snapshot.battery_percent) {
            BatteryStatus::ToFull(seconds) => {
                format!(
                    "Charging · full in about {}",
                    health::battery_duration(seconds)
                )
            }
            BatteryStatus::ToEmpty(seconds) => {
                format!("About {} left", health::battery_duration(seconds))
            }
            BatteryStatus::Full => "Fully charged".into(),
            BatteryStatus::Collecting => "Estimating time remaining".into(),
            BatteryStatus::Stale => "Waiting for a recent reading".into(),
        };
        if let Some(percent) = percent {
            section = section.child(divider(&t)).child(
                row(&t, "Battery", Some(estimate)).child(value_text(&t, format!("{percent:.0}%"))),
            );
        }
        let week = health::battery_week(&readings, now);
        if week.len() > 1 {
            let series = week
                .iter()
                .map(|reading| Some((reading.unix_seconds, reading.percent)))
                .collect();
            let start = now - health::BATTERY_HISTORY_SECS;
            let mut spec = LineSpec::new(series, (start, now), t.readiness);
            spec.height = 72.0;
            spec.gap = 6.0 * 3600.0;
            spec.minimum_span = 40.0;
            spec.x_labels = vec![(start, "7 days ago".into()), (now, "Now".into())];
            section = section.child(
                div()
                    .pb(px(8.0))
                    .child(line_chart(&t, spec.scrub(Scrub::new("battery", "%", true)))),
            );
        }
        if let Some(sync) = snapshot.last_sync_unix_ms.and_then(health::clock) {
            section = section
                .child(divider(&t))
                .child(row(&t, "Last updated", None).child(value_text(&t, sync)));
        }

        if !relay {
            let mut buttons: Vec<AnyElement> = vec![
                button(
                    &t,
                    "ring-scan",
                    if snapshot.phase == Phase::Scanning {
                        "Looking…"
                    } else {
                        "Find rings"
                    },
                    ButtonKind::Primary,
                    snapshot.phase != Phase::Scanning,
                    self.click(cx, |this, _, cx| this.command(Command::Scan, cx)),
                )
                .into_any_element(),
            ];
            if connected {
                buttons.push(
                    button(
                        &t,
                        "ring-sync",
                        "Sync now",
                        ButtonKind::Secondary,
                        connected && snapshot.paired && !snapshot.syncing,
                        self.click(cx, |this, _, cx| this.command(Command::Sync, cx)),
                    )
                    .into_any_element(),
                );
                buttons.push(
                    button(
                        &t,
                        "ring-locate",
                        "Find my ring",
                        ButtonKind::Secondary,
                        true,
                        self.click(cx, |this, _, cx| this.command(Command::Locate, cx)),
                    )
                    .into_any_element(),
                );
            }
            if matches!(
                snapshot.phase,
                Phase::Connected | Phase::Connecting | Phase::Reconnecting
            ) {
                buttons.push(
                    button(
                        &t,
                        "ring-disconnect",
                        "Disconnect",
                        ButtonKind::Quiet,
                        true,
                        self.click(cx, |this, _, cx| this.command(Command::Disconnect, cx)),
                    )
                    .into_any_element(),
                );
            }
            section = section.child(divider(&t)).child(actions(buttons));
            for device in &snapshot.devices {
                let id = device.id.clone();
                let selected = snapshot.selected_id.as_deref() == Some(device.id.as_str());
                let device_row = row(&t, device.name.clone(), None);
                section = section.child(divider(&t)).child(if selected && connected {
                    device_row.child(status_value(&t, "Connected".into(), true))
                } else {
                    device_row.child(button(
                        &t,
                        gpui::ElementId::Name(format!("connect-{}", device.id).into()),
                        "Connect",
                        ButtonKind::Secondary,
                        true,
                        self.click(cx, move |this, _, cx| {
                            this.command(Command::Connect(id.clone()), cx)
                        }),
                    ))
                });
            }
            let open = self.open.contains("ring-advanced");
            section = section.child(disclosure(
                &t,
                "ring-advanced",
                "Advanced",
                open,
                frame.reduce_motion,
                self.click(cx, |this, _, cx| this.toggle_open("ring-advanced", cx)),
            ));
            if open {
                section = section.child(self.ring_advanced(frame, cx));
            }
        }
        section
    }

    fn ring_advanced(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> Div {
        let t = frame.t;
        let snapshot = frame.snapshot;
        let connected = snapshot.phase == Phase::Connected;
        let key: String = self
            .inputs
            .ring_key
            .read(cx)
            .text()
            .chars()
            .filter(|character| !character.is_whitespace() && *character != '-')
            .collect();
        let key_valid = key.len() == 32 && key.bytes().all(|byte| byte.is_ascii_hexdigit());
        let mut details = div().flex().flex_col();
        if let Some(serial) = &snapshot.serial {
            details =
                details.child(row(&t, "Serial number", None).child(value_text(&t, serial.clone())));
        }
        if let Some(rssi) = snapshot.rssi {
            details =
                details.child(row(&t, "Signal", None).child(value_text(&t, format!("{rssi} dBm"))));
        }
        for device in &snapshot.devices {
            details = details.child(
                row(&t, device.name.clone(), Some("Nearby".into()))
                    .child(value_text(&t, format!("{} dBm", device.rssi))),
            );
        }
        div()
            .flex()
            .flex_col()
            .gap(px(8.0))
            .pl(px(20.0))
            .pb(px(8.0))
            .child(details)
            .child(row(
                &t,
                "Ring key",
                Some(if snapshot.paired {
                    "A key for this ring is stored on this computer.".into()
                } else {
                    "Enter the key from another Nora app to read this ring.".into()
                }),
            ))
            .child(
                div()
                    .flex()
                    .gap(px(8.0))
                    .items_center()
                    .child(div().flex_1().child(self.inputs.ring_key.clone()))
                    .child(button(
                        &t,
                        "ring-use-key",
                        "Use key",
                        ButtonKind::Secondary,
                        connected && key_valid,
                        self.click(cx, move |this, _, cx| {
                            this.inputs
                                .ring_key
                                .update(cx, |input, cx| input.set_text("", cx));
                            this.command(Command::Pair(Some(key.clone())), cx);
                        }),
                    )),
            )
            .child(actions(vec![
                button(
                    &t,
                    "ring-pair",
                    "Pair a reset ring…",
                    ButtonKind::Secondary,
                    connected,
                    self.click(cx, |this, _, cx| {
                        this.confirmation = Some(Confirmation::Pair);
                        cx.notify();
                    }),
                )
                .into_any_element(),
                button(
                    &t,
                    "ring-forget",
                    "Forget ring…",
                    ButtonKind::Secondary,
                    snapshot.paired,
                    self.click(cx, |this, _, cx| {
                        this.confirmation = Some(Confirmation::Forget);
                        cx.notify();
                    }),
                )
                .into_any_element(),
                button(
                    &t,
                    "ring-reset",
                    "Factory reset…",
                    ButtonKind::Quiet,
                    connected && snapshot.paired && snapshot.serial.is_some(),
                    self.click(cx, |this, _, cx| {
                        this.inputs
                            .confirm_serial
                            .update(cx, |input, cx| input.set_text("", cx));
                        this.confirmation = Some(Confirmation::FactoryReset);
                        cx.notify();
                    }),
                )
                .into_any_element(),
            ]))
    }

    fn sharing_section(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> Div {
        let t = frame.t;
        let snapshot = frame.snapshot;
        let relay = snapshot.relay_url.is_some();
        let status = if !relay {
            ("Not set up".to_owned(), false)
        } else {
            match snapshot.phase {
                Phase::Connected => ("Connected".to_owned(), true),
                Phase::Connecting | Phase::Scanning => ("Connecting".to_owned(), false),
                _ if snapshot.error.is_some() => ("Not reachable".to_owned(), false),
                Phase::Reconnecting => ("Reconnecting".to_owned(), false),
                Phase::Idle => ("Paused".to_owned(), false),
            }
        };
        let mut section = section(
            &t,
            "Desktop sharing",
            Some("Read your measurements from Nora on your iPhone over your private Tailscale network. Nothing leaves your devices."),
        )
        .child(
            row(
                &t,
                "iPhone",
                Some(if relay && !status.1 && snapshot.error.is_some() {
                    "Showing saved readings until your iPhone is reachable.".into()
                } else if relay {
                    "Readings refresh automatically.".into()
                } else {
                    "In Nora on your iPhone, turn on Desktop sharing and copy its pairing link.".into()
                }),
            )
            .child(status_value(&t, status.0, status.1)),
        );
        if let Some(pairing) = &self.pairing {
            section = section.child(pairing_panel(&t, pairing, frame.columns > 1));
        }
        let mut buttons: Vec<AnyElement> = Vec::new();
        if relay {
            buttons.push(
                button(
                    &t,
                    "relay-refresh",
                    "Refresh now",
                    ButtonKind::Secondary,
                    !snapshot.syncing,
                    self.click(cx, |this, _, cx| this.command(Command::Sync, cx)),
                )
                .into_any_element(),
            );
            buttons.push(
                button(
                    &t,
                    "relay-stop",
                    "Disconnect",
                    ButtonKind::Quiet,
                    true,
                    self.click(cx, |this, _, cx| {
                        this.open.remove("relay-manual");
                        this.command(Command::UseDirectBluetooth, cx)
                    }),
                )
                .into_any_element(),
            );
        } else {
            buttons.push(
                button(
                    &t,
                    "relay-paste",
                    "Paste iPhone pairing link",
                    ButtonKind::Primary,
                    true,
                    self.click(cx, |this, _, cx| {
                        match cx.read_from_clipboard().and_then(|item| item.text()) {
                            Some(link) if !link.trim().is_empty() => {
                                this.command(Command::PairPhone(link), cx)
                            }
                            _ => {
                                this.message =
                                    Some("Copy the pairing link from Nora on your iPhone.".into());
                                cx.notify();
                            }
                        }
                    }),
                )
                .into_any_element(),
            );
        }
        section = section.child(divider(&t)).child(actions(buttons));
        if !relay && !snapshot.relay_discovery_status.is_empty() {
            section =
                section.child(caption(&t, snapshot.relay_discovery_status.clone()).pb(px(8.0)));
        }
        for candidate in &snapshot.relay_candidates {
            let target = candidate.clone();
            let name = candidate
                .trim_start_matches("https://")
                .split(['.', ':'])
                .next()
                .unwrap_or(candidate)
                .to_owned();
            section = section.child(divider(&t)).child(
                row(&t, name, Some("Found on your network".into())).child(button(
                    &t,
                    gpui::ElementId::Name(format!("relay-{candidate}").into()),
                    "Use",
                    ButtonKind::Secondary,
                    true,
                    self.click(cx, move |this, _, cx| {
                        this.command(Command::SelectRelay(target.clone()), cx)
                    }),
                )),
            );
        }
        let open = self.open.contains("relay-manual");
        section = section.child(disclosure(
            &t,
            "relay-manual",
            "Use an external relay",
            open,
            frame.reduce_motion,
            self.click(cx, |this, _, cx| {
                if let Some(url) = this.snapshot.relay_url.clone() {
                    this.inputs
                        .relay_url
                        .update(cx, |input, cx| input.set_text(&url, cx));
                }
                this.toggle_open("relay-manual", cx)
            }),
        ));
        if open {
            let url = self.inputs.relay_url.read(cx).text().trim().to_owned();
            let token = self.inputs.relay_token.read(cx).text().trim().to_owned();
            let ready = url.starts_with("https://") && !token.is_empty();
            section = section.child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(8.0))
                    .pl(px(20.0))
                    .pb(px(8.0))
                    .child(caption(
                        &t,
                        "Connect to a separate HTTPS relay using its address and read token.",
                    ))
                    .child(div().flex().child(button(
                        &t,
                        "relay-find",
                        if snapshot.relay_discovering {
                            "Looking…"
                        } else {
                            "Find external relay"
                        },
                        ButtonKind::Secondary,
                        !snapshot.relay_discovering,
                        self.click(cx, |this, _, cx| this.command(Command::FindRelay, cx)),
                    )))
                    .child(self.inputs.relay_url.clone())
                    .child(self.inputs.relay_token.clone())
                    .child(div().flex().child(button(
                        &t,
                        "relay-connect",
                        "Connect",
                        ButtonKind::Primary,
                        ready,
                        self.click(cx, move |this, _, cx| {
                            this.inputs
                                .relay_token
                                .update(cx, |input, cx| input.set_text("", cx));
                            this.open.remove("relay-manual");
                            this.command(
                                Command::ConfigureRelay {
                                    url: url.clone(),
                                    token: token.clone(),
                                },
                                cx,
                            );
                        }),
                    ))),
            );
        }
        section
    }

    fn mcp_section(&mut self, t: &Theme, cx: &mut Context<Self>) -> Div {
        let enabled = mcp::enabled(&self.data_directory);
        let mut section = section(t, "Local MCP", None).child(
            row(
                t,
                "Share with AI assistants",
                Some("Lets MCP clients on this computer read your saved measurements. Read-only, never leaves this computer.".into()),
            )
            .child(switch(
                t,
                "mcp-switch",
                enabled,
                self.click(cx, move |this, _, cx| {
                    this.copied_until = None;
                    this.message = mcp::set_enabled(&this.data_directory, !enabled)
                        .err()
                        .map(|error| format!("Couldn't change Local MCP: {error}"));
                    cx.notify();
                }),
            )),
        );
        if enabled {
            let copied = self
                .copied_until
                .is_some_and(|until| Instant::now() < until);
            section = section.child(divider(t)).child(
                row(
                    t,
                    "Client configuration",
                    Some("Paste this into your MCP client's settings.".into()),
                )
                .child(button(
                    t,
                    "mcp-copy",
                    if copied { "Copied" } else { "Copy" },
                    ButtonKind::Secondary,
                    true,
                    self.click(cx, |this, _, cx| {
                        match mcp::client_config(&this.data_directory) {
                            Ok(config) => {
                                cx.write_to_clipboard(ClipboardItem::new_string(config));
                                this.copied_until = Some(Instant::now() + Duration::from_secs(3));
                                this.message = None;
                            }
                            Err(error) => {
                                this.message =
                                    Some(format!("Couldn't create the configuration: {error}"))
                            }
                        }
                        cx.notify();
                    }),
                )),
            );
        }
        section
    }

    fn display_section(&mut self, t: &Theme, cx: &mut Context<Self>) -> Div {
        let entity = cx.entity().downgrade();
        let reduce = self.settings.reduce_motion;
        section(t, "Display", None)
            .child(row(t, "Appearance", None).child(segmented(
                t,
                "appearance",
                &[(Appearance::Dark, "Dark"), (Appearance::Light, "Light")],
                self.settings.appearance,
                move |value, _, cx| {
                    let _ = entity.update(cx, |this, cx| {
                        this.settings.appearance = value;
                        this.save_settings(cx);
                    });
                },
            )))
            .child(divider(t))
            .child(
                row(
                    t,
                    "Reduce motion",
                    Some("Show changes instantly, without animation.".into()),
                )
                .child(switch(
                    t,
                    "reduce-motion",
                    reduce,
                    self.click(cx, move |this, _, cx| {
                        this.settings.reduce_motion = !reduce;
                        this.save_settings(cx);
                    }),
                )),
            )
    }

    fn about_section(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> Div {
        let t = frame.t;
        let snapshot = frame.snapshot;
        let open = self.open.contains("about-advanced");
        let mut section = section(&t, "About", None)
            .child(
                row(
                    &t,
                    "Nora for Linux",
                    Some("Your data stays on your devices.".into()),
                )
                .child(value_text(
                    &t,
                    concat!("Version ", env!("CARGO_PKG_VERSION")),
                )),
            )
            .child(divider(&t))
            .child(disclosure(
                &t,
                "about-advanced",
                "Advanced",
                open,
                frame.reduce_motion,
                self.click(cx, |this, _, cx| this.toggle_open("about-advanced", cx)),
            ));
        if !open {
            return section;
        }
        let backup = self.inputs.backup.read(cx).text().trim().to_owned();
        let export = self.inputs.export.read(cx).text().trim().to_owned();
        let mut details = div()
            .flex()
            .flex_col()
            .gap(px(8.0))
            .pl(px(20.0))
            .pb(px(8.0))
            .child(row(
                &t,
                "Data folder",
                Some(self.data_directory.display().to_string()),
            ));
        if let Some(url) = &snapshot.relay_url {
            details = details.child(row(&t, "iPhone address", Some(url.clone())));
            if !snapshot.relay_status.is_empty() {
                details = details.child(row(
                    &t,
                    "iPhone status",
                    Some(snapshot.relay_status.clone()),
                ));
            }
        }
        if let Some(error) = &snapshot.error {
            details = details.child(row(&t, "Last error", Some(error.clone())));
        }
        details = details
            .child(label_row(&t, "Back up database"))
            .child(
                div()
                    .flex()
                    .gap(px(8.0))
                    .items_center()
                    .child(div().flex_1().child(self.inputs.backup.clone()))
                    .child(button(
                        &t,
                        "backup",
                        "Save backup",
                        ButtonKind::Secondary,
                        !backup.is_empty(),
                        self.click(cx, move |this, _, cx| {
                            this.command(Command::Backup(PathBuf::from(&backup)), cx)
                        }),
                    )),
            )
            .child(label_row(&t, "Export as JSON"))
            .child(
                div()
                    .flex()
                    .gap(px(8.0))
                    .items_center()
                    .child(div().flex_1().child(self.inputs.export.clone()))
                    .child(button(
                        &t,
                        "export",
                        "Export",
                        ButtonKind::Secondary,
                        !export.is_empty(),
                        self.click(cx, move |this, _, cx| {
                            this.command(Command::Export(PathBuf::from(&export)), cx)
                        }),
                    )),
            )
            .child(actions(vec![
                button(
                    &t,
                    "integrity",
                    "Check database integrity",
                    ButtonKind::Secondary,
                    true,
                    self.click(cx, |this, _, cx| this.command(Command::CheckIntegrity, cx)),
                )
                .into_any_element(),
            ]));
        section = section.child(details);
        section
    }
}

/// The local relay's open pairing window: the code (large, monospaced), a QR of
/// the pairing link, when the window closes, and the fingerprint to compare.
fn pairing_panel(t: &Theme, pairing: &RelayPairing, wide: bool) -> Div {
    let now = unix_ms();
    let remaining = pairing.expires_at_ms.saturating_sub(now) / 1000;
    let closes = if remaining >= 60 {
        format!("Closes in {}:{:02}", remaining / 60, remaining % 60)
    } else {
        format!("Closes in {remaining} s")
    };
    let mut details = div().flex().flex_col().gap(px(10.0)).min_w_0().flex_1();
    match &pairing.code {
        Some(code) => {
            details = details
                .child(
                    div()
                        .text_size(text::TITLE)
                        .font_weight(FontWeight::SEMIBOLD)
                        .child("Pair your iPhone"),
                )
                .child(body(
                    t,
                    "In Nora on your iPhone, open Desktop sharing and scan this code, or type it in.",
                ))
                .child(
                    div()
                        .pt(px(4.0))
                        .font_family(MONO_FONT)
                        .text_size(px(34.0))
                        .line_height(px(40.0))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(t.text)
                        .child(code.clone()),
                )
                .child(
                    div()
                        .flex()
                        .flex_wrap()
                        .gap_x(px(16.0))
                        .gap_y(px(4.0))
                        .child(caption(t, closes))
                        .child(caption(t, format!("Fingerprint {}", pairing.fingerprint))),
                );
        }
        None => {
            details = details
                .child(
                    div()
                        .text_size(text::TITLE)
                        .font_weight(FontWeight::SEMIBOLD)
                        .child("iPhone paired"),
                )
                .child(body(
                    t,
                    "Check that your iPhone shows the same fingerprint, then connect below.",
                ))
                .child(
                    div()
                        .pt(px(4.0))
                        .font_family(MONO_FONT)
                        .text_size(px(28.0))
                        .line_height(px(34.0))
                        .text_color(t.text)
                        .child(pairing.fingerprint.clone()),
                )
                .child(caption(t, closes));
        }
    }
    let qr = pairing
        .qr_payload
        .as_deref()
        .and_then(|payload| qr_code(payload, 168.0));
    div()
        .flex()
        .when(!wide, |this| this.flex_col())
        .gap(space(3.0))
        .my(px(8.0))
        .p(space(2.5))
        .rounded(px(14.0))
        .bg(t.canvas)
        .border_1()
        .border_color(t.hairline)
        .children(qr)
        .child(details)
}

fn label_row(t: &Theme, title: &str) -> Div {
    div()
        .pt(px(8.0))
        .text_size(text::LABEL)
        .text_color(t.text_secondary)
        .child(title.to_owned())
}
