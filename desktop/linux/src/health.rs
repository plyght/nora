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

pub const BATTERY_HISTORY_SECS: f64 = 7.0 * 86_400.0;

pub struct BatteryReading {
    pub unix_seconds: f64,
    pub percent: f64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum BatteryStatus {
    Collecting,
    Stale,
    Full,
    ToFull(u64),
    ToEmpty(u64),
}

pub fn battery_history(summary: &Value, now: f64) -> Vec<BatteryReading> {
    let Some(rows) = summary
        .pointer("/device/battery_history")
        .and_then(Value::as_array)
    else {
        return Vec::new();
    };
    let mut readings = rows
        .iter()
        .filter_map(|row| {
            let unix_seconds = number(&row[0])?;
            let percent = number(&row[1])?;
            (unix_seconds > 0.0 && unix_seconds <= now && (0.0..=100.0).contains(&percent))
                .then_some(BatteryReading {
                    unix_seconds,
                    percent,
                })
        })
        .collect::<Vec<_>>();
    readings.sort_by(|a, b| a.unix_seconds.total_cmp(&b.unix_seconds));
    readings.reverse();
    readings.dedup_by(|a, b| a.unix_seconds == b.unix_seconds);
    readings.reverse();
    readings
}

pub fn battery_week(readings: &[BatteryReading], now: f64) -> &[BatteryReading] {
    &readings
        [readings.partition_point(|reading| reading.unix_seconds < now - BATTERY_HISTORY_SECS)..]
}

pub fn battery_status(readings: &[BatteryReading], now: f64, current: Option<u8>) -> BatteryStatus {
    let Some(latest) = readings.last() else {
        return BatteryStatus::Collecting;
    };
    let age = now - latest.unix_seconds;
    if age > 6.0 * 3600.0 {
        return BatteryStatus::Stale;
    }
    if current.is_some_and(|current| f64::from(current) != latest.percent.round()) {
        return BatteryStatus::Collecting;
    }
    if latest.percent == 100.0 {
        return BatteryStatus::Full;
    }
    let Some((previous, changed)) = readings
        .windows(2)
        .rev()
        .find_map(|pair| (pair[0].percent != pair[1].percent).then(|| (&pair[0], &pair[1])))
    else {
        return BatteryStatus::Collecting;
    };
    let rising = changed.percent > previous.percent;
    let (recent, minimum_span, window) = if rising {
        (45.0 * 60.0, 10.0 * 60.0, 2.0 * 3600.0)
    } else {
        (6.0 * 3600.0, 2.0 * 3600.0, 48.0 * 3600.0)
    };
    if now - changed.unix_seconds > recent {
        return BatteryStatus::Collecting;
    }

    let mut estimate = None;
    let mut changes = 0;
    for pair in readings.windows(2).rev() {
        let step = pair[1].percent - pair[0].percent;
        let span = latest.unix_seconds - pair[0].unix_seconds;
        if span > window || (rising && step < 0.0) || (!rising && step > 0.0) {
            break;
        }
        changes += usize::from(step != 0.0);
        let points = (latest.percent - pair[0].percent).abs();
        if changes >= 2 && span >= minimum_span && points >= 5.0 {
            let remaining = if rising {
                100.0 - latest.percent
            } else {
                latest.percent
            };
            estimate = Some(remaining * span / points - age);
        }
    }

    let Some(seconds) = estimate.filter(|value| *value > 0.0 && *value <= 14.0 * 86_400.0) else {
        return BatteryStatus::Collecting;
    };
    if rising {
        BatteryStatus::ToFull(seconds.round() as u64)
    } else {
        BatteryStatus::ToEmpty(seconds.round() as u64)
    }
}

pub fn battery_duration(seconds: u64) -> String {
    let minutes = seconds.div_ceil(60).max(1);
    match minutes {
        1..60 => format!("{minutes} min"),
        60..1440 => format!("{}h {:02}m", minutes / 60, minutes % 60),
        _ => format!("{}d {}h", minutes / 1440, minutes / 60 % 24),
    }
}

pub fn battery_timestamp(unix_seconds: f64) -> String {
    Local
        .timestamp_opt(unix_seconds as i64, 0)
        .single()
        .map(|time| time.format("%b %d, %H:%M").to_string())
        .unwrap_or_default()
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
    fn battery_estimates_require_a_recent_consistent_trend() {
        let now = BATTERY_HISTORY_SECS + 20_000.0;
        let readings =
            |readings| battery_history(&json!({"device": {"battery_history": readings}}), now);
        let rising = readings(json!([[now - 1200.0, 20], [now - 600.0, 25], [now, 30]]));
        let falling = readings(json!([[now - 14_400.0, 90], [now - 7200.0, 86], [now, 82]]));
        let reversed = readings(json!([[now - 1200.0, 20], [now - 600.0, 35], [now, 30]]));
        let short = readings(json!([[now - 500.0, 20], [now - 250.0, 25], [now, 30]]));
        let single_change = readings(json!([[now - 1200.0, 20], [now - 600.0, 20], [now, 30]]));
        let too_slow = readings(json!([
            [now - 120_000.0, 99],
            [now - 60_000.0, 97],
            [now, 94]
        ]));
        assert_eq!(
            battery_status(&rising, now, None),
            BatteryStatus::ToFull(8400)
        );
        assert_eq!(
            battery_status(&falling, now, None),
            BatteryStatus::ToEmpty(147_600)
        );
        assert_eq!(
            battery_status(&rising, now + 24001.0, None),
            BatteryStatus::Stale
        );
        assert_eq!(
            battery_status(&rising, now, Some(28)),
            BatteryStatus::Collecting
        );
        assert_eq!(
            battery_status(&reversed, now, None),
            BatteryStatus::Collecting
        );
        assert_eq!(battery_status(&short, now, None), BatteryStatus::Collecting);
        assert_eq!(
            battery_status(&single_change, now, None),
            BatteryStatus::Collecting
        );
        assert_eq!(
            battery_status(&too_slow, now, None),
            BatteryStatus::Collecting
        );
    }

    #[test]
    fn battery_history_keeps_latest_week_and_recognizes_full_charge() {
        let now = BATTERY_HISTORY_SECS + 100.0;
        let data = json!({"device": {"battery_history": [
            [now, 99], [now - 30.0, 50], [now - BATTERY_HISTORY_SECS - 1.0, 70],
            [now + 1.0, 25], [now - 1.0, 103], [now, 100]
        ]}});
        let readings = battery_history(&data, now);
        assert_eq!(
            battery_week(&readings, now)
                .iter()
                .map(|reading| reading.percent)
                .collect::<Vec<_>>(),
            [50.0, 100.0]
        );
        assert_eq!(battery_status(&readings, now, None), BatteryStatus::Full);
        assert_eq!(
            battery_status(&readings, now, Some(99)),
            BatteryStatus::Collecting
        );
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
