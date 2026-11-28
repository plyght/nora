use nora_core::local_mcp::{serve, Query, Source};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const SNAPSHOT_LIMIT: u64 = 32 * 1024 * 1024;
const APPLE_EPOCH: f64 = 978_307_200.0;
const READING_LIMIT: usize = 1_000;

fn main() -> std::io::Result<()> {
    let directory = data_directory()?;
    serve(|| enabled(&directory), |query| respond(&directory, query))
}

fn data_directory() -> std::io::Result<PathBuf> {
    let mut arguments = std::env::args_os().skip(1);
    match (arguments.next(), arguments.next(), arguments.next()) {
        (Some(flag), Some(directory), None) if flag == OsStr::new("--data-dir") => {
            let directory = PathBuf::from(directory);
            if directory.is_absolute() {
                return Ok(directory);
            }
        }
        _ => {}
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::InvalidInput,
        "usage: nora-mcp --data-dir /absolute/path",
    ))
}

fn enabled(directory: &Path) -> bool {
    fs::symlink_metadata(directory.join("local-mcp.enabled"))
        .is_ok_and(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o077 == 0)
}

fn respond(directory: &Path, query: Query) -> Result<Value, String> {
    match query {
        Query::Sources => Ok(json!({
            "sources": [source_status(directory, Source::Iphone), source_status(directory, Source::Direct)]
        })),
        Query::History { source, days } => read_history(directory, source, days),
        Query::RecentHeartRate { source, minutes } => read_heart_rate(directory, source, minutes),
    }
}

fn files(source: &Source) -> (&'static str, &'static str) {
    match source {
        Source::Iphone => ("relay-snapshot.json", "relay-live.sqlite"),
        Source::Direct => ("snapshot.json", "live-heart-rate.sqlite"),
    }
}

fn source_status(directory: &Path, source: Source) -> Value {
    let (snapshot, live) = files(&source);
    json!({
        "source": source.as_str(),
        "history_available": directory.join(snapshot).is_file(),
        "live_available": directory.join(live).is_file()
    })
}

fn empty_history(source: &Source) -> Value {
    json!({
        "source": source.as_str(),
        "history_updated_at_ms": null,
        "nights": [],
        "activity_daily": {},
        "hourly_heart_rate": []
    })
}

fn read_history(directory: &Path, source: Source, days: u32) -> Result<Value, String> {
    let (snapshot, _) = files(&source);
    let file = match File::open(directory.join(snapshot)) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(empty_history(&source));
        }
        Err(_) => return Err("Could not open Nora's cached history.".into()),
    };
    let metadata = file
        .metadata()
        .map_err(|_| "Could not inspect cached history.")?;
    if !metadata.is_file() || metadata.len() > SNAPSHOT_LIMIT {
        return Err("Nora's cached history is invalid or too large.".into());
    }
    let root: Value = serde_json::from_reader(file.take(SNAPSHOT_LIMIT + 1))
        .map_err(|_| "Could not read Nora's cached history.")?;
    let records = root["days"]
        .as_array()
        .ok_or("Nora's cached history is invalid.")?;
    let now = current_unix_ms()?;
    let cutoff = now - i64::from(days) * 86_400_000;
    let mut nights = Vec::new();
    let mut activity = Map::new();
    let mut scores = Map::new();
    let mut hourly = BTreeMap::<i64, (f64, u32)>::new();
    for record in records {
        let Some(day) = record["id"].as_str().filter(|day| is_day(day)) else {
            continue;
        };
        let Some(date) = swift_date(&record["date"]) else {
            continue;
        };
        if date < cutoff || date > now {
            continue;
        }
        if let Some(night) = record["night"].as_object() {
            nights.push(project_night(day, night));
        }
        if let Some(summary) = record["activity"].as_object() {
            activity.insert(day.into(), project_activity(summary));
        }
        scores.insert(
            day.into(),
            json!({
                "readiness": record["readiness"]["value"].as_u64(),
                "sleep": record["sleepScore"]["value"].as_u64(),
                "activity": record["activityScore"]["value"].as_u64()
            }),
        );
        for point in record["heartRate"].as_array().into_iter().flatten() {
            let (Some(timestamp), Some(bpm)) =
                (swift_date(&point["date"]), point["value"].as_f64())
            else {
                continue;
            };
            if timestamp < cutoff || timestamp > now || !(25.0..=250.0).contains(&bpm) {
                continue;
            }
            let hour = timestamp.div_euclid(3_600_000) * 3_600_000;
            let values = hourly.entry(hour).or_default();
            values.0 += bpm;
            values.1 += 1;
        }
    }
    let heart_rate: Vec<_> = hourly.into_iter().map(|(timestamp, (total, count))| {
        json!({"timestamp_ms": timestamp, "mean": total / f64::from(count), "count": count})
    }).collect();
    let updated = swift_date(&root["device"]["lastSync"])
        .or_else(|| metadata.modified().ok().and_then(unix_ms));
    let mut output = json!({
        "source": source.as_str(),
        "history_updated_at_ms": updated,
        "nights": nights,
        "activity_daily": activity,
        "hourly_heart_rate": heart_rate,
        "scores": scores
    });
    let device = &root["device"];
    if let Some(level) = device["battery"].as_u64().filter(|level| *level <= 100) {
        let history: Vec<_> = device["batteryHistory"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|row| {
                let timestamp = swift_date(&row["date"])?;
                let percent = row["value"].as_f64()?;
                (timestamp >= cutoff && timestamp <= now && (0.0..=100.0).contains(&percent))
                    .then(|| json!({"timestamp_ms": timestamp, "percent": percent}))
            })
            .collect();
        output["battery"] = json!({"percent": level, "history": history});
    }
    Ok(output)
}

fn project_night(day: &str, night: &Map<String, Value>) -> Value {
    let segments: Vec<_> = night
        .get("segments")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|segment| {
            json!({
                "stage": swift_stage_name(&segment["stage"]),
                "start_ms": swift_date(&segment["start"]),
                "end_ms": swift_date(&segment["end"])
            })
        })
        .collect();
    json!({
        "wake_ymd": day,
        "start_ms": night.get("start").and_then(swift_date),
        "end_ms": night.get("end").and_then(swift_date),
        "stages": segments,
        "rhr": night.get("restingHR").and_then(Value::as_f64),
        "hrv_ms": night.get("averageHRV").and_then(Value::as_f64),
        "temperature_delta_c": night.get("temperatureDelta").and_then(Value::as_f64),
        "respiratory_rate": night.get("respiratoryRate").and_then(Value::as_f64),
        "spo2_mean": night.get("spo2").and_then(Value::as_f64)
    })
}

/// The iOS app stores `SleepStage` by its Swift raw value (`awake = 0, rem, light,
/// deep`), which is *not* the core's stage numbering. Export names so MCP clients
/// never have to know either; unknown values export as null.
fn swift_stage_name(value: &Value) -> Option<&'static str> {
    match value.as_u64()? {
        0 => Some("awake"),
        1 => Some("rem"),
        2 => Some("light"),
        3 => Some("deep"),
        _ => None,
    }
}

fn project_activity(activity: &Map<String, Value>) -> Value {
    let workouts: Vec<_> = activity
        .get("workouts")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|workout| {
            json!({
                "kind": workout["kind"].as_str(),
                "start_ms": swift_date(&workout["start"]),
                "end_ms": swift_date(&workout["end"]),
                "avg_hr": workout["averageHR"].as_f64(),
                "active_kcal": workout["kcal"].as_f64()
            })
        })
        .collect();
    json!({
        "steps": activity.get("steps").and_then(Value::as_u64),
        "active_kcal": activity.get("activeKcal").and_then(Value::as_f64),
        "total_kcal": activity.get("totalKcal").and_then(Value::as_f64),
        "distance_m": activity.get("distanceMeters").and_then(Value::as_f64),
        "goal_kcal": activity.get("goalKcal").and_then(Value::as_f64),
        "workouts": workouts
    })
}

fn swift_date(value: &Value) -> Option<i64> {
    value
        .as_f64()
        .map(|seconds| ((seconds + APPLE_EPOCH) * 1000.0).round() as i64)
}

fn is_day(day: &str) -> bool {
    let bytes = day.as_bytes();
    bytes.len() == 10
        && bytes.iter().enumerate().all(|(index, byte)| {
            if index == 4 || index == 7 {
                *byte == b'-'
            } else {
                byte.is_ascii_digit()
            }
        })
}

fn read_heart_rate(directory: &Path, source: Source, minutes: u32) -> Result<Value, String> {
    let (_, live) = files(&source);
    let name = source.as_str();
    let path = directory.join(live);
    match fs::metadata(&path) {
        Ok(metadata) if metadata.is_file() => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({"source": name, "readings": [], "truncated": false}));
        }
        _ => return Err("Could not open Nora's recent heart rate.".into()),
    }
    let database = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .map_err(|_| "Could not open Nora's recent heart rate.")?;
    database
        .busy_timeout(Duration::from_secs(2))
        .map_err(|_| "Could not prepare Nora's recent heart rate.")?;
    let now = current_unix_ms()?;
    let cutoff = now - i64::from(minutes) * 60_000;
    let mut statement = database
        .prepare(
            "SELECT captured_ms, bpm, hrv, stress FROM live_beats
                  WHERE captured_ms BETWEEN ?1 AND ?2 AND bpm BETWEEN 25 AND 250
                  ORDER BY captured_ms DESC LIMIT ?3",
        )
        .map_err(|_| "Could not query Nora's recent heart rate.")?;
    let mut readings = statement
        .query_map((cutoff, now, READING_LIMIT + 1), |row| {
            let hrv = row
                .get::<_, Option<f64>>(2)?
                .filter(|value| value.is_finite() && *value >= 0.0);
            let stress = row
                .get::<_, Option<f64>>(3)?
                .filter(|value| (0.0..=100.0).contains(value));
            Ok(json!({
                "timestamp_ms": row.get::<_, i64>(0)?,
                "bpm": row.get::<_, f64>(1)?,
                "hrv_ms": hrv,
                "stress": stress
            }))
        })
        .map_err(|_| "Could not query Nora's recent heart rate.")?
        .collect::<rusqlite::Result<Vec<_>>>()
        .map_err(|_| "Could not read Nora's recent heart rate.")?;
    let truncated = readings.len() > READING_LIMIT;
    readings.truncate(READING_LIMIT);
    readings.reverse();
    Ok(json!({"source": name, "readings": readings, "truncated": truncated}))
}

fn current_unix_ms() -> Result<i64, String> {
    unix_ms(SystemTime::now()).ok_or_else(|| "Could not read the current time.".into())
}

fn unix_ms(time: SystemTime) -> Option<i64> {
    let since_epoch = time.duration_since(UNIX_EPOCH).ok()?;
    i64::try_from(since_epoch.as_millis()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exports_swift_sleep_stages_by_name() {
        let night = json!({"segments": [
            {"stage": 0}, {"stage": 1}, {"stage": 2}, {"stage": 3}, {"stage": 9}
        ]});
        let projected = project_night("2026-11-27", night.as_object().unwrap());
        let names: Vec<_> = projected["stages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|segment| segment["stage"].clone())
            .collect();
        assert_eq!(names, [json!("awake"), json!("rem"), json!("light"), json!("deep"), Value::Null]);
    }
}
