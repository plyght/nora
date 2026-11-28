use chrono::{Local, NaiveDate, TimeZone, Timelike};
use nora_desktop::Reading;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Copy)]
pub struct Day<'a> {
    pub date: &'a str,
    pub activity: Option<&'a Value>,
    pub night: Option<&'a Value>,
    pub profile: &'a Value,
}

pub struct Contributor {
    pub label: String,
    pub value: String,
    pub quality: f64,
    weight: f64,
}

#[derive(Default)]
pub struct Score {
    pub value: Option<f64>,
    pub contributors: Vec<Contributor>,
}

impl Score {
    fn add(&mut self, label: &'static str, value: impl Into<String>, quality: f64, weight: f64) {
        self.contributors.push(Contributor {
            label: label.into(),
            value: value.into(),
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

pub type LiveDays<'a> = BTreeMap<String, Vec<&'a Reading>>;

pub fn live_days(readings: &[Reading]) -> LiveDays<'_> {
    let mut days = LiveDays::new();
    for reading in readings {
        if let Some(time) = Local.timestamp_millis_opt(reading.unix_ms).single() {
            days.entry(time.format("%Y-%m-%d").to_string())
                .or_default()
                .push(reading);
        }
    }
    days
}

pub fn days(summary: &Value, hourly: &Value, live: &LiveDays<'_>) -> Vec<String> {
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
    result.extend(live.keys().cloned());
    if let Some(scores) = summary["nora_scores"].as_object() {
        result.extend(scores.keys().cloned());
    }
    if let Some(sessions) = summary["activity"].as_array() {
        result.extend(sessions.iter().filter_map(workout_date).map(str::to_owned));
    }
    result.into_iter().collect()
}

fn workout_date(workout: &Value) -> Option<&str> {
    let timestamp = workout["start"].as_str()?;
    let (date, _) = timestamp.split_once([' ', 'T'])?;
    Some(date)
}

pub fn workouts<'a>(summary: &'a Value, date: &str) -> Vec<&'a Value> {
    if let Some(items) = summary["activity_daily"][date]["workouts"].as_array() {
        return items.iter().collect();
    }
    summary["activity"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|workout| workout_date(workout) == Some(date))
        .collect()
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

/// One decimal with an explicit sign, without a misleading "-0.0".
pub fn signed(value: f64) -> String {
    let rounded = (value * 10.0).round() / 10.0;
    if rounded == 0.0 {
        "0.0".into()
    } else {
        format!("{rounded:+.1}")
    }
}

/// Whole number with thousands separators: 12,480.
pub fn grouped(value: f64) -> String {
    let digits = format!("{:.0}", value.abs());
    let mut out = String::new();
    if value.round() < 0.0 {
        out.push('-');
    }
    for (index, character) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index) % 3 == 0 {
            out.push(',');
        }
        out.push(character);
    }
    out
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

pub fn day_plot_bounds(day: &str) -> Option<(f64, f64)> {
    let date = NaiveDate::parse_from_str(day, "%Y-%m-%d").ok()?;
    let start_of_day = |date: NaiveDate| {
        (0..1_440).find_map(|minute| {
            let time = date.and_hms_opt(minute / 60, minute % 60, 0)?;
            Local.from_local_datetime(&time).earliest()
        })
    };
    let start = start_of_day(date)?;
    let end = start_of_day(date.succ_opt()?)?;
    Some((start.timestamp() as f64, end.timestamp() as f64))
}

pub fn recent_trace(
    readings: &[&Reading],
    (start, end): (f64, f64),
    bucket_seconds: u64,
    value: impl Fn(&Reading) -> Option<f64>,
) -> Vec<Option<(f64, f64)>> {
    let Some(bucket_ms) = i64::try_from(bucket_seconds)
        .ok()
        .and_then(|seconds| seconds.checked_mul(1_000))
        .filter(|millis| *millis > 0)
    else {
        return Vec::new();
    };
    let mut buckets = BTreeMap::<i64, (f64, f64, u32)>::new();
    for reading in readings {
        let seconds = reading.unix_ms as f64 / 1_000.0;
        if !(start..=end).contains(&seconds) {
            continue;
        }
        let Some(sample) = value(reading).filter(|sample| sample.is_finite()) else {
            continue;
        };
        let (time_sum, value_sum, count) = buckets
            .entry(reading.unix_ms.div_euclid(bucket_ms))
            .or_default();
        *time_sum += seconds;
        *value_sum += sample;
        *count += 1;
    }
    buckets
        .into_values()
        .map(|(time, value, count)| {
            let count = f64::from(count);
            Some((time / count, value / count))
        })
        .collect()
}

pub fn heart_values(hourly: &Value, day: &str, readings: &[&Reading]) -> Vec<Option<(f64, f64)>> {
    if readings.is_empty() {
        return hourly_values(hourly, day);
    }
    let mut samples: Vec<_> = hourly_values(hourly, day).into_iter().flatten().collect();
    samples.extend(readings.iter().filter_map(|reading| {
        reading
            .bpm
            .is_finite()
            .then_some((reading.unix_ms as f64 / 1000.0, reading.bpm))
    }));
    samples.sort_by(|left, right| left.0.total_cmp(&right.0));
    samples.dedup_by(|left, right| left.0 == right.0);
    samples.into_iter().map(Some).collect()
}

pub fn stress_values(readings: &[&Reading]) -> Vec<Option<(f64, f64)>> {
    readings
        .iter()
        .filter_map(|reading| {
            let stress = reading
                .stress
                .filter(|value| (0.0..=100.0).contains(value))?;
            Some(Some((reading.unix_ms as f64 / 1000.0, stress)))
        })
        .collect()
}

pub fn night_efficiency(night: &Value) -> Option<f64> {
    number(&night["efficiency"]).or_else(|| {
        let span = night_span(night);
        if span <= 0.0 || night["staging_complete"].as_bool() == Some(false) {
            return None;
        }
        Some((100.0 * sleep_time(night)? / span).min(100.0))
    })
}

pub fn temperature_change(night: &Value) -> Option<f64> {
    number(&night["temp_delta"]).or_else(|| {
        let skin = number(&night["skin_temp"])?;
        let samples = timed_values(&night["series_t"]["temp"]);
        let (sum, count) = samples
            .into_iter()
            .flatten()
            .fold((0.0, 0), |(sum, count), (_, value)| {
                (sum + value, count + 1)
            });
        (count > 0).then(|| skin - sum / f64::from(count))
    })
}

fn hourly_rows(data: &Value) -> &[Value] {
    data["bins"]
        .as_array()
        .or_else(|| data["hours"].as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[])
}

fn reported_score(summary: &Value, date: &str, metric: &str) -> Option<Score> {
    let reported = summary["nora_scores"][date][metric].as_object()?;
    let contributors = reported
        .get("contributors")?
        .as_array()?
        .iter()
        .filter_map(|row| {
            let quality = number(&row["fraction"])?;
            Some(Contributor {
                label: row["title"].as_str()?.to_owned(),
                value: row["value"].as_str()?.to_owned(),
                quality: quality.clamp(0.0, 1.0),
                weight: 0.0,
            })
        })
        .collect();
    let value = reported.get("value").and_then(number);
    Some(Score {
        value,
        contributors,
    })
}

pub fn sleep_score(summary: &Value, day: Day<'_>) -> Score {
    reported_score(summary, day.date, "sleep").unwrap_or_else(|| sleep_from_night(day.night))
}

fn sleep_from_night(night: Option<&Value>) -> Score {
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
        score.add(
            "Total sleep",
            duration(Some(value)),
            ramp(value / 3600.0, 5.0, 8.2),
            0.35,
        );
    }
    if let Some(value) = night_efficiency(night) {
        score.add(
            "Efficiency",
            format!("{value:.0}%"),
            ramp(value, 75.0, 96.0),
            0.15,
        );
    }
    // As on iPhone: the time in each stage, scored by its share of the night.
    let stage_time = |code: u64| {
        night["stages_full"].as_array().map(|stages| {
            stages
                .iter()
                .filter(|stage| stage.as_u64() == Some(code))
                .count() as f64
                * 30.0
        })
    };
    for (label, code, pct, min, target) in [
        ("Deep sleep", 1, number(&night["deep_pct"]), 8.0, 21.0),
        ("REM sleep", 3, number(&night["rem_pct"]), 12.0, 25.0),
    ] {
        if let Some(pct) = pct {
            let shown = stage_time(code)
                .filter(|seconds| *seconds > 0.0)
                .map_or_else(|| format!("{pct:.0}%"), |seconds| duration(Some(seconds)));
            score.add(label, shown, ramp(pct, min, target), 0.15);
        }
    }
    if let Some(latency) = number(&night["metrics"]["sol_min"]) {
        score.add(
            "Latency",
            format!("{latency:.0} min"),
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
        score.add(
            "Timing",
            start.format("%H:%M").to_string(),
            1.0 - ramp(distance, 0.0, 2.0),
            0.10,
        );
    }
    score.finish(supplied)
}

/// The wearer's goals and units, as the iPhone shares them with its history
/// (`summary.nora_preferences`); metric and the iPhone's defaults otherwise.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Units {
    pub energy: Energy,
    pub fahrenheit: bool,
    pub miles: bool,
    pub calorie_goal: f64,
    pub step_goal: f64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Energy {
    Calories,
    Kilocalories,
    Kilojoules,
}

impl Units {
    pub fn from(summary: &Value) -> Self {
        let shared = &summary["nora_preferences"];
        let energy = match shared["energy"].as_str() {
            Some("calories") => Energy::Calories,
            Some("kilojoules") => Energy::Kilojoules,
            _ => Energy::Kilocalories,
        };
        Self {
            energy,
            fahrenheit: shared["temperature"].as_str() == Some("fahrenheit"),
            miles: shared["distance"].as_str() == Some("miles"),
            calorie_goal: number(&shared["activeCalorieGoal"])
                .filter(|goal| *goal > 0.0)
                .unwrap_or(500.0),
            step_goal: number(&shared["stepGoal"])
                .filter(|goal| *goal > 0.0)
                .unwrap_or(8_000.0),
        }
    }

    pub fn energy_symbol(&self) -> &'static str {
        match self.energy {
            Energy::Calories => "Cal",
            Energy::Kilocalories => "kcal",
            Energy::Kilojoules => "kJ",
        }
    }

    /// Energy in the chosen unit (kcal in, kJ out when asked).
    pub fn energy(&self, kcal: f64) -> f64 {
        if self.energy == Energy::Kilojoules {
            kcal * 4.184
        } else {
            kcal
        }
    }

    pub fn temperature_symbol(&self) -> &'static str {
        if self.fahrenheit { "°F" } else { "°C" }
    }

    /// A temperature *difference* (never absolute: no +32).
    pub fn temperature_delta(&self, celsius: f64) -> f64 {
        if self.fahrenheit {
            celsius * 1.8
        } else {
            celsius
        }
    }

    /// An absolute temperature (skin temperature through the night).
    pub fn temperature_absolute(&self, celsius: f64) -> f64 {
        if self.fahrenheit {
            celsius * 1.8 + 32.0
        } else {
            celsius
        }
    }

    pub fn distance_symbol(&self) -> &'static str {
        if self.miles { "mi" } else { "km" }
    }

    pub fn distance(&self, meters: f64) -> f64 {
        meters / if self.miles { 1_609.344 } else { 1_000.0 }
    }
}

pub fn activity_score(
    summary: &Value,
    day: Day<'_>,
    previous: Option<&Value>,
    workouts: usize,
) -> Score {
    if let Some(score) = reported_score(summary, day.date, "activity") {
        return score;
    }
    let Some(activity) = day.activity else {
        return Score::default();
    };
    let mut score = Score::default();
    let units = Units::from(summary);
    if let Some(kcal) = number(&activity["active_kcal"]) {
        score.add(
            "Daily goal",
            format!(
                "{:.0} / {:.0} {}",
                units.energy(kcal),
                units.energy(units.calorie_goal),
                units.energy_symbol()
            ),
            ramp(kcal / units.calorie_goal, 0.2, 1.0),
            0.4,
        );
    }
    if let Some(steps) = number(&activity["steps"]) {
        score.add("Steps", grouped(steps), ramp(steps, 2_000.0, 9_000.0), 0.3);
    }
    if workouts > 0 || activity["workouts"].is_array() {
        let training = match workouts {
            0 => "Rest".to_owned(),
            1 => "1 session".to_owned(),
            count => format!("{count} sessions"),
        };
        score.add(
            "Training",
            training,
            if workouts == 0 { 0.6 } else { 1.0 },
            0.15,
        );
    }
    if let Some(kcal) = previous.and_then(|value| number(&value["active_kcal"])) {
        // As on iPhone: yesterday at 130% of the goal or more needs recovery.
        let recovering = kcal > units.calorie_goal * 1.3;
        score.add(
            "Recovery time",
            if recovering { "Needed" } else { "Balanced" },
            if recovering { 0.55 } else { 1.0 },
            0.15,
        );
    }
    score.finish(None)
}

pub fn readiness(summary: &Value, day: Day<'_>, history: &[String], sleep: &Score) -> Score {
    if let Some(score) = reported_score(summary, day.date, "readiness") {
        return score;
    }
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
            format!("{current:.0} bpm"),
            1.0 - ramp(current - baseline, 0.0, 8.0),
            0.25,
        );
    }
    if let (Some(current), Some(baseline)) = (
        number(&night["hrv_ms"]),
        number(&summary["vitals"]["hrv"]["baseline"]).filter(|value| *value > 0.0),
    ) {
        score.add(
            "HRV balance",
            format!("{current:.0} ms"),
            ramp(current / baseline, 0.7, 1.15),
            0.25,
        );
    }
    if let Some(temperature) = temperature_change(night) {
        score.add(
            "Body temperature",
            {
                let units = Units::from(summary);
                format!(
                    "{} {}",
                    signed(units.temperature_delta(temperature)),
                    units.temperature_symbol()
                )
            },
            1.0 - ramp(temperature.abs(), 0.2, 1.0),
            0.15,
        );
    }
    if let Some(sleep_score) = sleep.value {
        score.add(
            "Last night's sleep",
            format!("{sleep_score:.0}"),
            sleep_score / 100.0,
            0.2,
        );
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
        score.add(
            "Sleep balance",
            format!("{} avg", duration(Some(mean))),
            ramp(mean / 3600.0, 5.5, 7.5),
            0.15,
        );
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
            assert_eq!(
                days(&Value::Null, &hourly, &LiveDays::new()),
                ["2026-11-27", "2026-11-28"]
            );
            assert_eq!(
                hourly_values(&hourly, "2026-11-27"),
                [Some((1000.0, 62.0)), None]
            );
        }
    }

    #[test]
    fn signed_and_grouped_values_read_naturally() {
        assert_eq!(signed(-0.04), "0.0");
        assert_eq!(signed(0.26), "+0.3");
        assert_eq!(signed(-1.0), "-1.0");
        assert_eq!(grouped(6201.0), "6,201");
        assert_eq!(grouped(1_234_567.4), "1,234,567");
        assert_eq!(grouped(980.0), "980");
    }

    #[test]
    fn day_plot_bounds_use_local_calendar_dates() {
        let (start, end) = day_plot_bounds("2026-03-08").unwrap();
        let local_date = |seconds: f64| {
            Local
                .timestamp_opt(seconds as i64, 0)
                .single()
                .unwrap()
                .date_naive()
        };
        assert_eq!(
            local_date(start),
            NaiveDate::from_ymd_opt(2026, 3, 8).unwrap()
        );
        assert_eq!(
            local_date(end),
            NaiveDate::from_ymd_opt(2026, 3, 9).unwrap()
        );
        assert!(day_plot_bounds("2026-02-30").is_none());
    }

    #[test]
    fn recent_trace_filters_the_fixed_window_and_averages_each_bucket() {
        let reading = |unix_ms, bpm| Reading {
            unix_ms,
            bpm,
            hrv: None,
            stress: None,
        };
        let history = [
            reading(136_000, 83.0),
            reading(100_000, 70.0),
            reading(105_000, f64::NAN),
            reading(102_000, 74.0),
            reading(99_999, 200.0),
            reading(140_001, 200.0),
            reading(140_000, 80.0),
        ];
        let readings: Vec<_> = history.iter().collect();
        assert_eq!(
            recent_trace(&readings, (100.0, 140.0), 5, |reading| Some(reading.bpm)),
            [
                Some((101.0, 72.0)),
                Some((136.0, 83.0)),
                Some((140.0, 80.0))
            ]
        );
        assert!(recent_trace(&readings, (100.0, 140.0), 5, |reading| reading.stress).is_empty());
        let longer_bucket =
            recent_trace(&readings, (100.0, 140.0), 300, |reading| Some(reading.bpm));
        assert_eq!(longer_bucket, [Some((119.5, 76.75))]);
    }

    #[test]
    fn live_and_synced_heart_values_merge_without_counting_equal_times_twice() {
        let history = [
            Reading {
                unix_ms: 1_720_000_000_000,
                bpm: 66.0,
                hrv: None,
                stress: None,
            },
            Reading {
                unix_ms: 1_720_000_000_500,
                bpm: 68.0,
                hrv: None,
                stress: Some(22.0),
            },
        ];
        let grouped = live_days(&history);
        let (day, readings) = grouped.first_key_value().unwrap();
        let hourly = json!({"hours": [{ "ymd": day, "unix": 1_720_000_000, "median": 64 }]});
        assert_eq!(days(&Value::Null, &hourly, &grouped), [day.as_str()]);
        assert_eq!(
            heart_values(&hourly, day, readings),
            [Some((1_720_000_000.0, 64.0)), Some((1_720_000_000.5, 68.0)),]
        );
        assert_eq!(stress_values(readings), [Some((1_720_000_000.5, 22.0))]);
    }

    #[test]
    fn session_history_is_available_when_daily_totals_are_missing() {
        let summary = json!({"activity": [
            {"start": "2026-11-27 07:12", "duration_min": 25, "label": "Walk"},
            {"start": "2026-11-28 16:00", "duration_min": 40, "label": "Run"}
        ]});
        assert_eq!(
            days(&summary, &Value::Null, &LiveDays::new()),
            ["2026-11-27", "2026-11-28"]
        );
        let workouts = workouts(&summary, "2026-11-27");
        assert_eq!(workouts.len(), 1);
        assert_eq!(workouts[0]["label"].as_str(), Some("Walk"));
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
    fn reported_scores_keep_phone_values_and_contributors_together() {
        let summary = json!({
            "nights": [{"wake_ymd":"2026-11-27","sleep_score":{"score":69}}],
            "nora_scores": {"2026-11-27": {
                "sleep": {"value":82,"contributors":[{"title":"Timing","value":"10:30 PM","fraction":0.9}]},
                "readiness": {"value":75,"contributors":[]},
                "activity": {"contributors":[]}
            }}
        });
        let day = date(&summary, "2026-11-27");
        let sleep = sleep_score(&summary, day);
        assert_eq!(sleep.value, Some(82.0));
        assert_eq!(sleep.contributors[0].label, "Timing");
        assert_eq!(sleep.contributors[0].value, "10:30 PM");
        assert_eq!(sleep.contributors[0].quality, 0.9);
        assert_eq!(readiness(&summary, day, &[], &sleep).value, Some(75.0));
        assert_eq!(activity_score(&summary, day, None, 1).value, None);
        assert_eq!(
            sleep_score(&summary, date(&summary, "2026-11-28")).value,
            None
        );
    }

    #[test]
    fn sleep_accepts_reported_score_without_inventing_missing_sleep() {
        assert_eq!(
            sleep_from_night(Some(&json!({"wake_ymd": "2026-11-27"}))).value,
            None
        );
        let night = json!({"sleep_score": {"score": 78}});
        assert_eq!(sleep_from_night(Some(&night)).value, Some(78.0));
    }
}

#[cfg(test)]
mod units_tests {
    use super::{Energy, Units};
    use serde_json::json;

    #[test]
    fn follows_the_iphones_goals_and_units() {
        let summary = json!({"nora_preferences": {
            "energy": "kilojoules", "temperature": "fahrenheit", "distance": "miles",
            "activeCalorieGoal": 650, "stepGoal": 9000
        }});
        let units = Units::from(&summary);
        assert_eq!(units.energy, Energy::Kilojoules);
        assert_eq!(units.temperature_symbol(), "°F");
        assert!((units.temperature_delta(0.5) - 0.9).abs() < 1e-9);
        assert_eq!(units.distance_symbol(), "mi");
        assert_eq!(units.calorie_goal, 650.0);
        assert_eq!(units.step_goal, 9000.0);
    }

    #[test]
    fn metric_and_default_goals_without_shared_preferences() {
        let units = Units::from(&json!({}));
        assert_eq!(units.energy_symbol(), "kcal");
        assert_eq!(units.temperature_symbol(), "°C");
        assert_eq!(units.distance(1_500.0), 1.5);
        assert_eq!(units.calorie_goal, 500.0);
    }
}
