//! One module per page. Each renders from the shared [`Frame`](crate::app::Frame).

pub mod activity;
pub mod ask;
pub mod live;
pub mod settings;
pub mod sleep;
pub mod today;
pub mod trends;

use chrono::{Local, TimeZone};
use serde_json::Value;

/// The latest activity day before `current`, for recovery-time scoring.
pub fn prior_activity<'a>(summary: &'a Value, days: &[String], current: &str) -> Option<&'a Value> {
    days.iter()
        .rev()
        .filter(|date| date.as_str() < current)
        .find_map(|date| summary["activity_daily"].get(date))
}

/// Local clock time for a unix timestamp in seconds.
pub fn clock(unix: f64) -> String {
    Local
        .timestamp_opt(unix as i64, 0)
        .single()
        .map(|time| time.format("%H:%M").to_string())
        .unwrap_or_default()
}

/// Labels at every `step_hours` whole hour inside `[start, end]`, skipping ones that
/// would crowd the edges, plus the edges themselves when `edges` is set.
pub fn hour_labels(start: f64, end: f64, step_hours: i64, edges: bool) -> Vec<(f64, String)> {
    let mut labels = Vec::new();
    if edges {
        labels.push((start, clock(start)));
    }
    let span = end - start;
    let margin = span * 0.08;
    let first = Local
        .timestamp_opt(start as i64, 0)
        .single()
        .map(|time| {
            use chrono::Timelike;
            let hour = time.hour() as i64;
            let next = (hour / step_hours + 1) * step_hours;
            start - f64::from(time.minute() * 60 + time.second()) + ((next - hour) * 3600) as f64
        })
        .unwrap_or(start);
    let mut tick = first;
    while tick < end {
        if !edges || (tick - start > margin && end - tick > margin) {
            labels.push((tick, clock(tick)));
        }
        tick += (step_hours * 3600) as f64;
    }
    if edges {
        labels.push((end, clock(end)));
    }
    labels
}
