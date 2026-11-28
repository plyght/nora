use chrono::{Local, TimeZone, Timelike};
use serde_json::Value;
use std::collections::BTreeSet;

#[derive(Clone, Copy)]
pub struct Day<'a> {
    pub date: &'a str,
    pub activity: Option<&'a Value>,
    pub night: Option<&'a Value>,
    pub profile: &'a Value,
}

pub struct Contributor {
    pub label: &'static str,
    pub quality: f64,
    weight: f64,
}

#[derive(Default)]
pub struct Score {
    pub value: Option<f64>,
    pub contributors: Vec<Contributor>,
}

impl Score {
    fn add(&mut self, label: &'static str, quality: f64, weight: f64) {
        self.contributors.push(Contributor {
            label,
            quality,
            weight,
        });
    }

    fn finish(mut self, official: Option<f64>) -> Self {
        let weight = self
            .contributors
            .iter()
            .map(|item| item.weight)
            .sum::<f64>();
        let total = self
            .contributors
            .iter()
            .map(|item| item.quality * item.weight)
            .sum::<f64>();
        self.value =
            official.or_else(|| (weight > 0.0).then_some((40.0 + 58.0 * total / weight).round()));
        self
    }
}

pub fn days(summary: &Value, hourly: &Value) -> Vec<String> {
    let mut result = BTreeSet::new();
    if let Some(map) = summary["activity_daily"].as_object() {
        result.extend(map.keys().filter(|key| !key.is_empty()).cloned());
    }
    if let Some(nights) = summary["nights"].as_array() {
        result.extend(
            nights
                .iter()
                .filter_map(|night| night["wake_ymd"].as_str())
                .map(str::to_owned),
        );
    }
    result.extend(
        hourly_rows(hourly)
            .iter()
            .filter_map(|row| row["ymd"].as_str())
            .map(str::to_owned),
    );
    result.into_iter().collect()
}

pub fn date<'a>(summary: &'a Value, date: &'a str) -> Day<'a> {
    let night = summary["nights"].as_array().and_then(|nights| {
        nights
            .iter()
            .filter(|night| night["wake_ymd"].as_str() == Some(date))
            .max_by(|a, b| night_span(a).total_cmp(&night_span(b)))
    });
    Day {
        date,
        activity: summary["activity_daily"].get(date),
        profile: &summary["activity_profile"][date],
        night,
    }
}

pub fn number(value: &Value) -> Option<f64> {
    value.as_f64().filter(|value| value.is_finite())
}

pub fn rounded(value: Option<f64>) -> String {
    value.map_or_else(|| "—".into(), |value| format!("{value:.0}"))
}

pub fn duration(seconds: Option<f64>) -> String {
    seconds.map_or_else(
        || "—".into(),
        |seconds| {
            let mins = (seconds / 60.0).round().max(0.0) as u64;
            format!("{}h {:02}m", mins / 60, mins % 60)
        },
    )
}

pub fn night_span(night: &Value) -> f64 {
    match (number(&night["start_unix"]), number(&night["end_unix"])) {
        (Some(start), Some(end)) => (end - start).max(0.0),
        _ => 0.0,
    }
}

pub fn sleep_time(night: &Value) -> Option<f64> {
    let stages = night["stages_full"].as_array()?;
    let asleep = stages
        .iter()
        .filter(|stage| matches!(stage.as_u64(), Some(1..=3)))
        .count();
    (asleep > 0).then_some(asleep as f64 * 30.0)
}

pub fn timed_values(data: &Value) -> Vec<Option<(f64, f64)>> {
    data.as_array()
        .map(|array| {
            array
                .iter()
                .map(|pair| Some((number(&pair[0])?, number(&pair[1])?)))
                .collect()
        })
        .unwrap_or_default()
}

pub fn hourly_values(data: &Value, day: &str) -> Vec<Option<(f64, f64)>> {
    hourly_rows(data)
        .iter()
        .filter(|row| row["ymd"].as_str() == Some(day))
        .map(|row| {
            Some((
                number(&row["unix"])?,
                number(&row["median"]).or_else(|| number(&row["mean"]))?,
            ))
        })
        .collect()
}

fn hourly_rows(data: &Value) -> &[Value] {
    data["bins"]
        .as_array()
        .or_else(|| data["hours"].as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[])
}

pub fn sleep_score(night: Option<&Value>) -> Score {
    let Some(night) = night else {
        return Score::default();
    };
    let supplied = number(&night["sleep_score"]["score"]);
    let asleep = sleep_time(night);
    if supplied.is_none() && asleep.is_none_or(|seconds| seconds <= 3600.0) {
        return Score::default();
    }
    let mut score = Score::default();
    if let Some(value) = asleep {
        score.add("Total sleep", ramp(value / 3600.0, 5.0, 8.2), 0.35);
    }
    for (label, key, min, target, weight) in [
        ("Efficiency", "efficiency", 75.0, 96.0, 0.15),
        ("Deep sleep", "deep_pct", 8.0, 21.0, 0.15),
        ("REM sleep", "rem_pct", 12.0, 25.0, 0.15),
    ] {
        if let Some(value) = number(&night[key]) {
            score.add(label, ramp(value, min, target), weight);
        }
    }
    if let Some(latency) = number(&night["metrics"]["sol_min"]) {
        score.add(
            "Latency",
            if latency < 5.0 {
                0.75
            } else {
                1.0 - ramp(latency, 20.0, 60.0)
            },
            0.10,
        );
    }
    if let Some(start) = night["start_unix"]
        .as_i64()
        .and_then(|value| Local.timestamp_opt(value, 0).single())
    {
        let hour = f64::from(start.hour()) + f64::from(start.minute()) / 60.0;
        let hour = if hour < 12.0 { hour + 24.0 } else { hour };
        let distance = (21.5 - hour).max(hour - 24.5).max(0.0);
        score.add("Timing", 1.0 - ramp(distance, 0.0, 2.0), 0.10);
    }
    score.finish(supplied)
}

pub fn activity_score(activity: Option<&Value>, previous: Option<&Value>) -> Score {
    let Some(activity) = activity else {
        return Score::default();
    };
    let mut score = Score::default();
    if let Some(kcal) = number(&activity["active_kcal"]) {
        score.add("Daily goal", ramp(kcal / 500.0, 0.2, 1.0), 0.4);
    }
    if let Some(steps) = number(&activity["steps"]) {
        score.add("Steps", ramp(steps, 2_000.0, 9_000.0), 0.3);
    }
    if let Some(workouts) = activity["workouts"].as_array() {
        score.add(
            "Training",
            if workouts.is_empty() { 0.6 } else { 1.0 },
            0.15,
        );
    }
    if let Some(kcal) = previous.and_then(|value| number(&value["active_kcal"])) {
        score.add("Recovery time", if kcal > 650.0 { 0.55 } else { 1.0 }, 0.15);
    }
    score.finish(None)
}

pub fn readiness(summary: &Value, day: Day<'_>, history: &[String], sleep: &Score) -> Score {
    let Some(night) = day.night else {
        return Score::default();
    };
    let mut score = Score::default();
    if let (Some(current), Some(baseline)) = (
        number(&night["rhr"]),
        number(&summary["vitals"]["rhr"]["baseline"]),
    ) {
        score.add(
            "Resting heart rate",
            1.0 - ramp(current - baseline, 0.0, 8.0),
            0.25,
        );
    }
    if let (Some(current), Some(baseline)) = (
        number(&night["hrv_ms"]),
        number(&summary["vitals"]["hrv"]["baseline"]).filter(|value| *value > 0.0),
    ) {
        score.add("HRV balance", ramp(current / baseline, 0.7, 1.15), 0.25);
    }
    if let Some(temperature) = number(&night["temp_delta"]) {
        score.add(
            "Body temperature",
            1.0 - ramp(temperature.abs(), 0.2, 1.0),
            0.15,
        );
    }
    if let Some(sleep_score) = sleep.value {
        score.add("Last night's sleep", sleep_score / 100.0, 0.2);
    }
    let history: Vec<f64> = history
        .iter()
        .rev()
        .filter(|entry| entry.as_str() < day.date)
        .take(7)
        .filter_map(|entry| date(summary, entry).night.and_then(sleep_time))
        .collect();
    if !history.is_empty() {
        let mean = history.iter().sum::<f64>() / history.len() as f64;
        score.add("Sleep balance", ramp(mean / 3600.0, 5.5, 7.5), 0.15);
    }
    score.finish(None)
}

pub fn clock(ms: u64) -> Option<String> {
    let date = Local
        .timestamp_millis_opt(i64::try_from(ms).ok()?)
        .single()?;
    Some(date.format("%H:%M").to_string())
}

fn ramp(value: f64, start: f64, end: f64) -> f64 {
    ((value - start) / (end - start)).clamp(0.0, 1.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn history_keeps_chart_gaps_and_exposes_dates_without_sleep() {
        let rows = json!([
            {"ymd": "2026-11-27", "unix": 1000, "median": 62},
            {"ymd": "2026-11-27", "unix": 4600},
            {"ymd": "2026-11-28", "unix": 8200, "mean": 66}
        ]);
        for key in ["bins", "hours"] {
            let mut hourly = json!({});
            hourly[key] = rows.clone();
            assert_eq!(days(&Value::Null, &hourly), ["2026-11-27", "2026-11-28"]);
            assert_eq!(
                hourly_values(&hourly, "2026-11-27"),
                [Some((1000.0, 62.0)), None]
            );
        }
    }

    #[test]
    fn sleep_accepts_reported_score_without_inventing_missing_sleep() {
        assert_eq!(
            sleep_score(Some(&json!({"wake_ymd": "2026-11-27"}))).value,
            None
        );
        let night = json!({"sleep_score": {"score": 78}});
        assert_eq!(sleep_score(Some(&night)).value, Some(78.0));
    }
}
