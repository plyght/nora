//! Ask Nora on Linux: the iPhone's "Sign in with ChatGPT" and chat (via the shared
//! desktop core), with Nora's voice and the day's figures sent with each question.

use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::Duration,
};

use gpui::{
    AnyElement, Context, Entity, InteractiveElement, IntoElement, KeyDownEvent, ParentElement,
    SharedString, StatefulInteractiveElement, Styled, div, px,
};
use nora_desktop::ask::{self, Role, Turn};

use crate::{
    app::{Frame, Nora, page_header},
    components::{ButtonKind, button, caption, text_input::TextInput},
    health,
    theme::{SERIF_FONT, space, text},
};

/// Ask Nora's state, owned by the app.
pub struct AskState {
    pub email: Option<String>,
    pub signed_in: bool,
    pub busy: bool,
    pub error: Option<String>,
    pub messages: Vec<(Role, String)>,
    pub input: Entity<TextInput>,
    cancel: Arc<AtomicBool>,
}

impl AskState {
    pub fn new(input: Entity<TextInput>, data: &std::path::Path) -> Self {
        let saved = ask::load(data);
        Self {
            signed_in: saved.as_ref().is_some_and(ask::Credentials::grants_plan),
            email: saved.and_then(|credentials| credentials.email),
            busy: false,
            error: None,
            messages: Vec::new(),
            input,
            cancel: Arc::new(AtomicBool::new(false)),
        }
    }
}

const SUGGESTIONS: [&str; 4] = [
    "How did I sleep last night?",
    "Why might my HRV be lower today?",
    "Am I recovered enough to train hard?",
    "How has my resting heart rate changed this week?",
];

const VOICE: &str = "You are Nora, the quiet intelligence inside a smart-ring health app. You speak like a calm, observant friend who happens to understand sleep and physiology.

Voice:
- Calm, specific, warm, short. Plain words, sentence case, no hype, no emoji, no exclamation marks.
- Reference the user's actual numbers (durations as \"6h 12m\", HRV in ms, heart rate in bpm) and compare them with their usual.
- Admit uncertainty honestly: when sleep was estimated from signals rather than staged by the ring, say \"about\"; when baselines are population defaults rather than personal, say comparisons are rough; when data is missing, say so instead of guessing.
- Never diagnose, never name medical conditions as likely, never give medication advice. If something looks persistently unusual, gently suggest checking in with a doctor.
- Give one practical, gentle suggestion when it helps. Don't lecture.
- Only use the data provided. Never invent readings, trends or dates.";

fn instructions(context: &str) -> String {
    format!(
        "{VOICE}\n\nTask: answer the user's questions about their own data in a chat.\n- Keep answers short: usually two to five sentences. Use a short list only when comparing several things. Light markdown (bold, lists) is fine; no headings, tables or code.\n- If a question is outside health and wellbeing, answer briefly and kindly.\n\nThe user's data, refreshed for every message:\n\n{context}"
    )
}

/// The figures Nora answers from: the last two weeks, one line a day, and what's
/// live now.
fn context(snapshot: &nora_desktop::Snapshot) -> String {
    let summary = &snapshot.summary;
    let days = health::days(summary, &snapshot.hourly_hr, &health::LiveDays::new());
    let units = health::Units::from(summary);
    let mut lines = vec![format!(
        "Today is {}.",
        chrono::Local::now().format("%A, %-d %B %Y, %H:%M")
    )];
    let vitals = &summary["vitals"];
    if let Some(rhr) = health::number(&vitals["rhr"]["baseline"]) {
        lines.push(format!("Usual resting heart rate: {rhr:.0} bpm."));
    }
    if let Some(hrv) = health::number(&vitals["hrv"]["baseline"]) {
        lines.push(format!("Usual HRV: {hrv:.0} ms."));
    }
    lines.push(format!(
        "date | sleep | resting HR | HRV | temperature ({}) | steps | active {}",
        units.temperature_symbol(),
        units.energy_symbol()
    ));
    for date in days.iter().rev().take(14).rev() {
        let day = health::date(summary, date);
        let night = day.night;
        let sleep = night
            .and_then(health::sleep_time)
            .map_or_else(|| "–".into(), |s| health::duration(Some(s)));
        let rhr = night
            .and_then(|n| health::number(&n["rhr"]))
            .map_or("–".into(), |v| format!("{v:.0}"));
        let hrv = night
            .and_then(|n| health::number(&n["hrv_ms"]))
            .map_or("–".into(), |v| format!("{v:.0}"));
        let temp = night
            .and_then(health::temperature_change)
            .map_or("–".into(), |c| health::signed(units.temperature_delta(c)));
        let steps = day
            .activity
            .and_then(|a| health::number(&a["steps"]))
            .map_or("–".into(), health::grouped);
        let energy = day
            .activity
            .and_then(|a| health::number(&a["active_kcal"]))
            .map_or("–".into(), |k| health::grouped(units.energy(k).round()));
        lines.push(format!(
            "{date} | {sleep} | {rhr} | {hrv} | {temp} | {steps} | {energy}"
        ));
    }
    if let Some(bpm) = snapshot.bpm {
        lines.push(format!("Heart rate now: {bpm:.0} bpm."));
    }
    lines.join("\n")
}

impl Nora {
    pub fn ask_page(&mut self, frame: &Frame<'_>, cx: &mut Context<Self>) -> AnyElement {
        let t = frame.t;
        let header = page_header(self, frame, Some("Ask Nora"), cx);
        let mut page = div()
            .flex()
            .flex_col()
            .gap(space(3.0))
            .max_w(px(760.0))
            .child(header);
        let serif = |value: &str| {
            div()
                .font_family(SERIF_FONT)
                .text_size(text::DISPLAY)
                .line_height(px(40.0))
                .text_color(t.text)
                .child(value.to_owned())
        };

        if !self.ask.signed_in {
            let busy = self.ask.busy;
            page = page
                .child(serif("Ask about your sleep, recovery and activity, in plain language."))
                .child(caption(
                    &t,
                    "Sign in with your ChatGPT account. Nora sends the day's figures with each question you ask, and nothing before you ask.",
                ))
                .child(
                    div().flex().child(button(
                        &t,
                        "ask-sign-in",
                        if busy { "Waiting for your browser…" } else { "Continue with ChatGPT" },
                        ButtonKind::Primary,
                        !busy,
                        cx.listener(|this, _, _, cx| this.ask_sign_in(cx)),
                    )),
                )
                .children(self.ask.error.clone().map(|error| caption(&t, error)));
            return page.into_any_element();
        }

        if self.ask.messages.is_empty() {
            page =
                page.child(serif("Ask about your day."))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .children(SUGGESTIONS.iter().enumerate().map(|(i, question)| {
                                let question = (*question).to_owned();
                                div()
                                    .id(SharedString::from(format!("ask-suggestion-{i}")))
                                    .py(px(10.0))
                                    .text_size(text::BODY)
                                    .text_color(t.text)
                                    .cursor_pointer()
                                    .hover(|style| style.opacity(0.75))
                                    .child(format!("{question}  ↗"))
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.ask_send(question.clone(), cx)
                                    }))
                            })),
                    );
        }
        for (role, message) in &self.ask.messages {
            let shown = message.replace("**", "");
            page = page.child(match role {
                Role::User => div().flex().justify_end().child(
                    div()
                        .max_w(px(520.0))
                        .px(px(14.0))
                        .py(px(9.0))
                        .rounded(px(16.0))
                        .bg(t.raised)
                        .text_size(text::BODY)
                        .text_color(t.text)
                        .child(shown),
                ),
                Role::Assistant => div()
                    .text_size(text::BODY)
                    .line_height(px(24.0))
                    .text_color(if shown.is_empty() {
                        t.text_secondary
                    } else {
                        t.text
                    })
                    .child(if shown.is_empty() {
                        "Thinking…".to_owned()
                    } else {
                        shown
                    }),
            });
        }
        page = page.children(self.ask.error.clone().map(|error| caption(&t, error)));

        let busy = self.ask.busy;
        let composer = div()
            .flex()
            .items_center()
            .gap(px(10.0))
            .on_key_down(cx.listener(|this, event: &KeyDownEvent, _, cx| {
                if event.keystroke.key == "enter" {
                    let question = this.ask.input.read(cx).text().to_owned();
                    this.ask_send(question, cx);
                }
            }))
            .child(div().flex_1().child(self.ask.input.clone()))
            .child(button(
                &t,
                "ask-send",
                if busy { "Stop" } else { "Ask" },
                ButtonKind::Primary,
                true,
                cx.listener(move |this, _, _, cx| {
                    if this.ask.busy {
                        this.ask.cancel.store(true, Ordering::Relaxed);
                    } else {
                        let question = this.ask.input.read(cx).text().to_owned();
                        this.ask_send(question, cx);
                    }
                }),
            ));
        page = page.child(composer).child(
            div()
                .flex()
                .items_center()
                .gap(px(8.0))
                .child(caption(
                    &t,
                    self.ask.email.as_ref().map_or_else(
                        || "Signed in with ChatGPT".to_owned(),
                        |email| format!("Signed in as {email}"),
                    ),
                ))
                .child(button(
                    &t,
                    "ask-sign-out",
                    "Sign out",
                    ButtonKind::Quiet,
                    !busy,
                    cx.listener(|this, _, _, cx| this.ask_sign_out(cx)),
                )),
        );
        page.into_any_element()
    }

    fn ask_sign_in(&mut self, cx: &mut Context<Self>) {
        if self.ask.busy {
            return;
        }
        self.ask.busy = true;
        self.ask.error = None;
        let dir = self.data_directory.clone();
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let _ = tx.send(ask::sign_in(&dir));
        });
        cx.spawn(async move |this, cx| {
            loop {
                cx.background_executor()
                    .timer(Duration::from_millis(200))
                    .await;
                let Ok(result) = rx.try_recv() else { continue };
                let _ = this.update(cx, |this, cx| {
                    this.ask.busy = false;
                    match result {
                        Ok(credentials) => {
                            this.ask.signed_in = credentials.grants_plan();
                            this.ask.email = credentials.email;
                        }
                        Err(error) => this.ask.error = Some(error),
                    }
                    cx.notify();
                });
                break;
            }
        })
        .detach();
        cx.notify();
    }

    fn ask_sign_out(&mut self, cx: &mut Context<Self>) {
        let dir = self.data_directory.clone();
        std::thread::spawn(move || ask::sign_out(&dir));
        self.ask.signed_in = false;
        self.ask.email = None;
        self.ask.messages.clear();
        cx.notify();
    }

    fn ask_send(&mut self, question: String, cx: &mut Context<Self>) {
        let question = question.trim().to_owned();
        if question.is_empty() || self.ask.busy {
            return;
        }
        self.ask
            .input
            .update(cx, |input, cx| input.set_text("", cx));
        self.ask.messages.push((Role::User, question));
        let turns: Vec<Turn> = self
            .ask
            .messages
            .iter()
            .map(|(role, text)| Turn {
                role: *role,
                text: text.clone(),
            })
            .collect();
        self.ask.messages.push((Role::Assistant, String::new()));
        self.ask.busy = true;
        self.ask.error = None;
        let cancel = Arc::new(AtomicBool::new(false));
        self.ask.cancel = cancel.clone();
        let instructions = instructions(&context(&self.snapshot));
        let dir = self.data_directory.clone();
        enum Update {
            Text(String),
            Done(Option<String>),
        }
        let (tx, rx) = mpsc::channel::<Update>();
        std::thread::spawn(move || {
            let result = (|| {
                let credentials = ask::fresh(&dir)?;
                let model = ask::models(&credentials)?
                    .into_iter()
                    .next()
                    .ok_or("ChatGPT didn't list any models for this account.")?;
                let sender = tx.clone();
                ask::stream(
                    &credentials,
                    &model,
                    &instructions,
                    &turns,
                    |piece| {
                        let _ = sender.send(Update::Text(piece.to_owned()));
                    },
                    || cancel.load(Ordering::Relaxed),
                )
            })();
            let _ = tx.send(Update::Done(result.err()));
        });
        cx.spawn(async move |this, cx| {
            loop {
                cx.background_executor()
                    .timer(Duration::from_millis(50))
                    .await;
                let mut done = None;
                let mut pieces = String::new();
                while let Ok(update) = rx.try_recv() {
                    match update {
                        Update::Text(piece) => pieces.push_str(&piece),
                        Update::Done(error) => done = Some(error),
                    }
                }
                let finished = done.is_some();
                if pieces.is_empty() && !finished {
                    continue;
                }
                let _ = this.update(cx, |this, cx| {
                    if let Some((_, last)) = this.ask.messages.last_mut() {
                        last.push_str(&pieces);
                    }
                    if let Some(error) = done {
                        this.ask.busy = false;
                        if let Some(error) = error {
                            if error.contains("Sign in") {
                                this.ask.signed_in = false;
                            }
                            this.ask.error = Some(error);
                            if this
                                .ask
                                .messages
                                .last()
                                .is_some_and(|(_, text)| text.is_empty())
                            {
                                this.ask.messages.pop();
                            }
                        }
                    }
                    cx.notify();
                });
                if finished {
                    break;
                }
            }
        })
        .detach();
        cx.notify();
    }
}
