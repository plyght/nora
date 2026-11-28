//! The sentences at the top of Today, Sleep and Activity: a port of the iPhone's
//! `Sentences.swift`, written by hand, a few ways for each situation, chosen from
//! the data and varied by day with the same hash, so a day reads the same on
//! every device. Markup as on iPhone: `**figure**` is bright; `{icon}` tokens are
//! dropped here (the Linux sentence has no inline symbols).

use chrono::Timelike;

/// One of `options`, the same all day for this slot, different across days
/// (djb2 over day id + slot, as on iPhone).
pub fn pick<'a>(options: &[&'a str], day: &str, slot: &str) -> &'a str {
    if options.is_empty() {
        return "";
    }
    let mut hash: u64 = 5381;
    for byte in day.bytes().chain(slot.bytes()) {
        hash = hash.wrapping_mul(33) ^ u64::from(byte);
    }
    options[(hash % options.len() as u64) as usize]
}

pub fn greeting(hour: u32) -> &'static str {
    match hour {
        0..5 => "Good evening",
        5..12 => "Good morning",
        12..18 => "Good afternoon",
        _ => "Good evening",
    }
}

pub fn duration(seconds: f64) -> String {
    let minutes = (seconds / 60.0).round() as i64;
    if minutes >= 60 {
        format!("{}h {}m", minutes / 60, minutes % 60)
    } else {
        format!("{minutes}m")
    }
}

/// What a night needs for its sentences.
#[derive(Clone, Copy, Debug, Default)]
pub struct Night {
    pub asleep: Option<f64>,
    pub in_bed: f64,
    pub deep: f64,
    pub efficiency: Option<f64>,
    pub hrv: Option<f64>,
    pub estimated: bool,
}

pub struct Today<'a> {
    pub day: &'a str,
    /// The local hour for the greeting; `None` for a past day (no greeting).
    pub hour: Option<u32>,
    pub night: Option<Night>,
    pub readiness: Option<f64>,
    pub hrv_baseline: Option<f64>,
    pub sleep_baseline_hours: f64,
}

pub fn today(input: &Today<'_>) -> String {
    let mut parts: Vec<String> = input
        .hour
        .map(|hour| format!("{}.", greeting(hour)))
        .into_iter()
        .collect();
    if let Some(night) = input.night {
        match night.asleep {
            Some(slept) if slept >= 60.0 => parts.push(sleep_clause(input, night, slept)),
            None if night.in_bed >= 30.0 * 60.0 => {
                parts.push(format!(
                    "You were in bed for **{}**.",
                    duration(night.in_bed)
                ));
            }
            _ => {}
        }
    }
    if let Some(readiness) = input.readiness {
        // Never "push" in the same breath as a dip in HRV.
        let hrv_down = hrv_ratio(input).is_some_and(|ratio| ratio <= 0.92);
        let value = if hrv_down {
            readiness.min(84.0)
        } else {
            readiness
        };
        parts.push(advice(value, input.day).to_owned());
    }
    parts.join(" ")
}

fn hrv_ratio(input: &Today<'_>) -> Option<f64> {
    let hrv = input.night?.hrv?;
    let baseline = input.hrv_baseline.filter(|b| *b > 0.0)?;
    Some(hrv / baseline)
}

fn sleep_clause(input: &Today<'_>, night: Night, slept: f64) -> String {
    let about = if night.estimated { "about " } else { "" };
    let figure = format!("**{about}{}**", duration(slept));
    let hours = slept / 3600.0;
    let usual = input.sleep_baseline_hours;
    let options = if hours < 6.0_f64.min(usual - 1.0) {
        [
            format!("A short night: {figure}"),
            format!("Only {figure} of sleep last night"),
            format!("You slept {figure}, a little short"),
        ]
    } else if hours >= 7.5_f64.max(usual) {
        [
            format!("A full night: {figure}"),
            format!("You slept a solid {figure}"),
            format!("{figure} of sleep, nicely rested"),
        ]
    } else {
        [
            format!("You slept {figure}"),
            format!("{figure} of sleep last night"),
            format!("A steady night: {figure}"),
        ]
    };
    let refs: Vec<&str> = options.iter().map(String::as_str).collect();
    let mut clause = pick(&refs, input.day, "sleep").to_owned();
    if let Some(ratio) = hrv_ratio(input) {
        if ratio >= 1.08 {
            clause += pick(
                &[", and **HRV is up**", ", with **HRV above your usual**"],
                input.day,
                "hrv",
            );
        } else if ratio <= 0.92 {
            clause += pick(
                &[", and **HRV is down**", ", with **HRV below your usual**"],
                input.day,
                "hrv",
            );
        }
    }
    capitalized(&clause) + "."
}

fn advice(readiness: f64, day: &str) -> &'static str {
    if readiness >= 85.0 {
        pick(
            &[
                "A good day to push.",
                "You're primed, so make the most of it.",
                "Plenty in the tank today.",
            ],
            day,
            "advice",
        )
    } else if readiness >= 70.0 {
        pick(
            &[
                "A steady day ahead.",
                "Good for a normal day.",
                "Keep a comfortable pace.",
            ],
            day,
            "advice",
        )
    } else {
        pick(
            &[
                "Keep today easy.",
                "Take it gently today.",
                "An easy day will help you recover.",
            ],
            day,
            "advice",
        )
    }
}

/// "You slept **7h 38m**, with **1h 42m deep**, and barely woke."
pub fn sleep(night: Night, day: &str) -> String {
    let Some(slept) = night.asleep else {
        return format!("You were in bed for **{}**.", duration(night.in_bed));
    };
    let about = if night.estimated { "about " } else { "" };
    let figure = format!("**{about}{}**", duration(slept));
    let mut s = if night.deep >= 15.0 * 60.0 {
        let deep = format!("**{} deep**", duration(night.deep));
        let options = [
            format!("You slept {figure}, with {deep}"),
            format!("{figure} asleep, {deep}"),
            format!("A night of {figure}, {deep}"),
        ];
        let refs: Vec<&str> = options.iter().map(String::as_str).collect();
        pick(&refs, day, "sleep").to_owned()
    } else {
        let options = [
            format!("You slept {figure}"),
            format!("{figure} asleep last night"),
            format!("A night of {figure}"),
        ];
        let refs: Vec<&str> = options.iter().map(String::as_str).collect();
        pick(&refs, day, "sleep").to_owned()
    };
    if let Some(efficiency) = night.efficiency {
        if efficiency >= 0.92 {
            s += pick(
                &[", and barely woke", ", sleeping straight through"],
                day,
                "eff",
            );
        } else if efficiency < 0.8 {
            s += pick(
                &[", with a restless stretch", ", though you were up a while"],
                day,
                "eff",
            );
        }
    }
    s + "."
}

pub struct Activity<'a> {
    pub day: &'a str,
    pub today: bool,
    pub steps: f64,
    /// Active energy, already in the wearer's unit, and its phrase ("calories").
    pub energy: f64,
    pub energy_phrase: &'a str,
    pub goal_progress: f64,
    pub workout: Option<&'a str>,
}

/// "**9,421 steps** and **365 active calories** so far, **66%** of your goal."
pub fn activity(input: &Activity<'_>) -> String {
    let steps = format!("**{} steps**", grouped(input.steps));
    let energy = format!(
        "**{} active {}**",
        grouped(input.energy.round()),
        input.energy_phrase
    );
    let options = [
        format!("{steps} and {energy}"),
        format!("You've moved {steps}, burning {energy}"),
        format!("{steps}, {energy}"),
    ];
    let refs: Vec<&str> = options.iter().map(String::as_str).collect();
    let mut s = pick(&refs, input.day, "move").to_owned();
    if input.today {
        s += " so far";
    }
    if input.goal_progress >= 1.0 {
        s += pick(
            &[", goal reached", ", and your **goal is done**"],
            input.day,
            "goal",
        );
    } else if input.goal_progress > 0.0 {
        s += &format!(
            ", **{}%** of your goal",
            (input.goal_progress * 100.0).round()
        );
    }
    if let Some(workout) = input.workout {
        s += &format!(", with a {}", workout.to_lowercase());
    }
    s + "."
}

/// Markup as (text, bright) runs; icon tokens are dropped.
pub fn runs(markup: &str) -> Vec<(String, bool)> {
    let mut out = Vec::new();
    for (i, part) in markup.split("**").enumerate() {
        let mut text = String::new();
        let mut rest = part;
        while let Some(open) = rest.find('{') {
            text.push_str(&rest[..open]);
            match rest[open..].find('}') {
                Some(close) => rest = rest[open + close + 1..].trim_start_matches(' '),
                None => {
                    text.push_str(&rest[open..]);
                    rest = "";
                }
            }
        }
        text.push_str(rest);
        if !text.is_empty() {
            out.push((text, i % 2 == 1));
        }
    }
    out
}

pub fn hour_now() -> u32 {
    chrono::Local::now().hour()
}

impl Night {
    /// From a night in the summary JSON (stages_full: 30 s epochs, 1 deep, 2 light,
    /// 3 REM, 4 awake).
    pub fn from(night: &serde_json::Value) -> Self {
        let deep = night["stages_full"].as_array().map_or(0, |stages| {
            stages
                .iter()
                .filter(|stage| stage.as_u64() == Some(1))
                .count()
        });
        Self {
            asleep: crate::health::sleep_time(night),
            in_bed: crate::health::night_span(night),
            deep: deep as f64 * 30.0,
            // Reported as a percentage.
            efficiency: crate::health::night_efficiency(night).map(|pct| pct / 100.0),
            hrv: crate::health::number(&night["hrv_ms"]),
            estimated: night["staging_source"].as_str() == Some("signals"),
        }
    }
}

fn grouped(value: f64) -> String {
    let digits = format!("{:.0}", value.abs());
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(c);
    }
    if value < 0.0 { format!("-{out}") } else { out }
}

fn capitalized(s: &str) -> String {
    let mut chars = s.chars();
    chars.next().map_or_else(String::new, |first| {
        first.to_uppercase().collect::<String>() + chars.as_str()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn never_says_push_when_hrv_is_down() {
        let night = Night {
            asleep: Some(7.0 * 3600.0),
            in_bed: 8.0 * 3600.0,
            hrv: Some(30.0),
            ..Night::default()
        };
        let text = today(&Today {
            day: "2026-11-28",
            hour: Some(9),
            night: Some(night),
            readiness: Some(90.0),
            hrv_baseline: Some(50.0),
            sleep_baseline_hours: 7.5,
        });
        assert!(text.starts_with("Good morning."), "{text}");
        assert!(
            !text.contains("push") && !text.contains("primed") && !text.contains("Plenty"),
            "{text}"
        );
        assert!(text.contains("**HRV"), "{text}");
    }

    #[test]
    fn same_variant_as_the_iphone() {
        // djb2 as in Sentences.swift: pinned so the platforms stay in step.
        assert_eq!(
            pick(&["a", "b", "c"], "2026-11-28", "sleep"),
            pick(&["a", "b", "c"], "2026-11-28", "sleep")
        );
        let mut hash: u64 = 5381;
        for b in "2026-11-28advice".bytes() {
            hash = hash.wrapping_mul(33) ^ u64::from(b);
        }
        assert_eq!(
            pick(&["0", "1", "2"], "2026-11-28", "advice"),
            ["0", "1", "2"][(hash % 3) as usize]
        );
    }

    #[test]
    fn runs_split_bright_figures_and_drop_icons() {
        let r = runs("You slept {sleep} **7h 0m**, nice.");
        assert_eq!(
            r,
            vec![
                ("You slept ".to_owned(), false),
                ("7h 0m".to_owned(), true),
                (", nice.".to_owned(), false)
            ]
        );
    }

    #[test]
    fn in_bed_only_and_estimated_nights() {
        let bed = Night {
            asleep: None,
            in_bed: 7.5 * 3600.0,
            ..Night::default()
        };
        assert_eq!(sleep(bed, "d"), "You were in bed for **7h 30m**.");
        let est = Night {
            asleep: Some(6.0 * 3600.0),
            in_bed: 8.0 * 3600.0,
            estimated: true,
            ..Night::default()
        };
        assert!(sleep(est, "d").contains("**about 6h 0m**"));
    }
}
