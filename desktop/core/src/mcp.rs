use std::env;
use std::fs::{self, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use chrono::{Days, FixedOffset, Local, NaiveDate, Utc};
use nora_core::local_mcp::{self, Query, Source};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Map, Value};

use crate::storage::{self, Storage};

const MARKER: &str = "local-mcp.enabled";
const MAX_RECENT_READINGS: usize = 1_000;

pub fn enabled(directory: &Path) -> bool {
    directory
        .join(MARKER)
        .symlink_metadata()
        .is_ok_and(|metadata| {
            if !metadata.is_file() {
                return false;
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                metadata.mode() & 0o077 == 0
            }
            #[cfg(not(unix))]
            {
                true
            }
        })
}

pub fn set_enabled(directory: &Path, enabled: bool) -> io::Result<()> {
    let path = directory.join(MARKER);
    if enabled {
        if self::enabled(directory) {
            return Ok(());
        }
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        options.open(path).map(|_| ())
    } else {
        match fs::remove_file(path) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        }
    }
}

pub fn client_config(directory: &Path) -> io::Result<String> {
    let executable = env::current_exe()?;
    let executable = executable
        .to_str()
        .ok_or_else(|| io::Error::other("Nora's executable path is not valid UTF-8"))?;
    let directory = directory
        .to_str()
        .ok_or_else(|| io::Error::other("Nora's data path is not valid UTF-8"))?;
    serde_json::to_string_pretty(&json!({
        "mcpServers": {
            "nora": {
                "command": executable,
                "args": ["--mcp", "--data-dir", directory],
            },
        },
    }))
    .map_err(io::Error::other)
}

pub fn serve(directory: &Path) -> io::Result<()> {
    local_mcp::serve(|| enabled(directory), |query| provide(directory, query))
}

fn provide(directory: &Path, query: Query) -> Result<Value, String> {
    match query {
        Query::Sources => {
            let mut sources = Vec::new();
            for source in [Source::Iphone, Source::Direct] {
                let (history_available, live_available) = cache_path(directory, &source)
                    .and_then(|path| availability(&path, &source).ok())
                    .unwrap_or_default();
                sources.push(json!({
                    "source": source.as_str(),
                    "history_available": history_available,
                    "live_available": live_available,
                }));
            }
            Ok(json!({ "sources": sources }))
        }
        Query::History { source, days } => {
            let Some(path) = cache_path(directory, &source) else {
                return Ok(empty_history(source));
            };
            let (history_available, _) = availability(&path, &source)
                .map_err(|_| "Nora couldn't read the saved history.".to_owned())?;
            if !history_available {
                return Ok(empty_history(source));
            }
            let (summary, hourly, updated) = match source {
                Source::Iphone => {
                    let cached = storage::relay_history_at(&path)
                        .map_err(|_| "Nora couldn't read the saved iPhone history.".to_owned())?;
                    (
                        cached["summary"].clone(),
                        cached["hourlyHR"].clone(),
                        cached["updatedAtMs"].as_u64(),
                    )
                }
                Source::Direct => {
                    let store = Storage::read_only(directory.to_path_buf());
                    let updated = store.preferences().ok().and_then(|preferences| {
                        let ring = preferences.ring_id?;
                        (store.database(&ring) == path)
                            .then_some(preferences.last_sync)
                            .flatten()
                    });
                    let (summary, hourly) = nora_core::health_history_read_only(
                        &path,
                        storage::local_utc_offset_minutes(),
                        days,
                    )
                    .map_err(|_| "Nora couldn't read the saved direct-ring history.".to_owned())?;
                    (summary, hourly, updated)
                }
            };
            Ok(public_history(
                source.as_str(),
                &summary,
                &hourly,
                days,
                updated,
                Utc::now(),
            ))
        }
        Query::RecentHeartRate { source, minutes } => {
            let Some(path) = cache_path(directory, &source) else {
                return Ok(
                    json!({ "source": source.as_str(), "readings": [], "truncated": false }),
                );
            };
            let now = Utc::now().timestamp_millis();
            let start = now.saturating_sub(i64::from(minutes) * 60_000);
            let saved = storage::read_history(&path, start, now, (MAX_RECENT_READINGS + 1) as u32)
                .map_err(|_| "Nora couldn't read the saved heart-rate data.".to_owned())?;
            let truncated = saved.len() > MAX_RECENT_READINGS;
            let readings: Vec<_> = saved
                .into_iter()
                .skip(usize::from(truncated))
                .filter(|reading| reading.bpm.is_finite() && reading.bpm > 0.0)
                .map(|reading| {
                    json!({
                        "timestamp_ms": reading.unix_ms,
                        "bpm": reading.bpm,
                        "hrv_ms": reading.hrv.filter(|value| value.is_finite()),
                        "stress": reading.stress.filter(|value| value.is_finite()),
                    })
                })
                .collect();
            Ok(json!({ "source": source.as_str(), "readings": readings, "truncated": truncated }))
        }
    }
}

fn empty_history(source: Source) -> Value {
    json!({
        "source": source.as_str(),
        "history_updated_at_ms": null,
        "nights": [],
        "activity_daily": {},
        "hourly_heart_rate": [],
    })
}

fn cache_path(directory: &Path, source: &Source) -> Option<PathBuf> {
    let store = Storage::read_only(directory.to_path_buf());
    let preferences = store.preferences().unwrap_or_default();
    let selected = match source {
        Source::Iphone => preferences.relay_url.map(|url| store.relay_database(&url)),
        Source::Direct => preferences.ring_id.map(|id| store.database(&id)),
    };
    if let Some(path) = selected {
        return regular_file(&path).then_some(path);
    }

    let prefix = match source {
        // No relay selected means the user disconnected (or never set one up): a
        // leftover relay-*.sqlite may belong to a relay they removed, so never
        // serve it.
        Source::Iphone => return None,
        Source::Direct => "ring-",
    };
    fs::read_dir(directory)
        .ok()?
        .filter_map(Result::ok)
        .filter_map(|entry| {
            let name = entry.file_name();
            let digest = name
                .to_str()?
                .strip_prefix(prefix)?
                .strip_suffix(".sqlite")?;
            if digest.is_empty()
                || !digest.bytes().all(|byte| byte.is_ascii_hexdigit())
                || !digest.len().is_multiple_of(2)
            {
                return None;
            }
            let path = entry.path();
            regular_file(&path).then(|| (last_write(&path), path))
        })
        .max()
        .map(|(_, path)| path)
}

fn regular_file(path: &Path) -> bool {
    path.symlink_metadata()
        .is_ok_and(|metadata| metadata.is_file())
}

fn last_write(path: &Path) -> SystemTime {
    [path.to_path_buf(), path.with_extension("sqlite-wal")]
        .iter()
        .filter_map(|path| path.symlink_metadata().ok()?.modified().ok())
        .max()
        .unwrap_or(SystemTime::UNIX_EPOCH)
}

fn availability(path: &Path, source: &Source) -> Result<(bool, bool), crate::DesktopError> {
    let database = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let (table, history_query) = match source {
        Source::Iphone => (
            "desktop_relay_history",
            "SELECT EXISTS(SELECT 1 FROM desktop_relay_history WHERE id=1)",
        ),
        Source::Direct => ("events", "SELECT EXISTS(SELECT 1 FROM events)"),
    };
    let history = storage::has_table(&database, table)?
        && database.query_row(history_query, [], |row| row.get(0))?;
    let live = storage::has_table(&database, "desktop_live_beats")?
        && database.query_row(
            "SELECT EXISTS(SELECT 1 FROM desktop_live_beats)",
            [],
            |row| row.get(0),
        )?;
    Ok((history, live))
}

fn public_history(
    source: &str,
    summary: &Value,
    hourly: &Value,
    days: u32,
    updated_at_ms: Option<u64>,
    now: chrono::DateTime<Utc>,
) -> Value {
    let today = summary["tz"]
        .as_f64()
        .and_then(|hours| FixedOffset::east_opt((hours * 3_600.0) as i32))
        .map(|zone| now.with_timezone(&zone).date_naive())
        .unwrap_or_else(|| now.with_timezone(&Local).date_naive());
    let start = today
        .checked_sub_days(Days::new(u64::from(days.saturating_sub(1))))
        .unwrap_or(NaiveDate::MIN);
    let date = |text: &str| {
        NaiveDate::parse_from_str(text, "%Y-%m-%d")
            .ok()
            .filter(|day| (start..=today).contains(day))
    };
    let nights: Vec<_> = summary["nights"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|night| {
            let day = date(
                night["wake_ymd"]
                    .as_str()
                    .or_else(|| night["ymd"].as_str())?,
            )?;
            let mut public = numeric_fields(
                night,
                &[
                    "in_bed_h",
                    "hrv_ms",
                    "rhr",
                    "skin_temp",
                    "spo2_mean",
                    "deep_pct",
                    "light_pct",
                    "rem_pct",
                    "wake_pct",
                    "efficiency",
                    "staging_coverage_pct",
                ],
            );
            public.insert("wake_ymd".into(), json!(day.to_string()));
            for (name, field) in [("start_ms", "start_unix"), ("end_ms", "end_unix")] {
                if let Some(timestamp) = milliseconds(&night[field]) {
                    public.insert(name.into(), json!(timestamp));
                }
            }
            for (name, field) in [
                ("temperature_delta_c", "temp_delta"),
                ("respiratory_rate", "breath_rate"),
            ] {
                if let Some(value) = night[field].as_number() {
                    public.insert(name.into(), Value::Number(value.clone()));
                }
            }
            if let Some(complete) = night["staging_complete"].as_bool() {
                public.insert("staging_complete".into(), json!(complete));
            }
            if let Some(score) = night["sleep_score"]["score"].as_f64() {
                public.insert("sleep_score".into(), json!(score));
            }
            Some(public)
        })
        .collect();
    let activity: Map<String, Value> = summary["activity_daily"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(key, row)| {
            let day = date(key)?;
            let public = numeric_fields(row, &["active_kcal", "total_kcal", "steps", "distance_m"]);
            Some((day.to_string(), Value::Object(public)))
        })
        .collect();
    let scores: Map<String, Value> = summary["nora_scores"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(key, row)| {
            let day = date(key)?;
            let public: Map<String, Value> = ["readiness", "sleep", "activity"]
                .into_iter()
                .filter_map(|name| Some((name.to_owned(), json!(row[name]["value"].as_f64()?))))
                .collect();
            Some((day.to_string(), Value::Object(public)))
        })
        .collect();
    let hourly_heart_rate: Vec<_> = hourly["hours"]
        .as_array()
        .or_else(|| hourly["bins"].as_array())
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let day = date(row["ymd"].as_str()?)?;
            let timestamp = milliseconds(&row["unix"])?;
            let mut public = numeric_fields(row, &["median", "mean", "low", "high", "count"]);
            public.insert("timestamp_ms".into(), json!(timestamp));
            public.insert("ymd".into(), json!(day.to_string()));
            Some(public)
        })
        .collect();
    json!({
        "source": source,
        "history_updated_at_ms": updated_at_ms,
        "nights": nights,
        "activity_daily": activity,
        "hourly_heart_rate": hourly_heart_rate,
        "scores": scores,
    })
}

fn milliseconds(value: &Value) -> Option<i64> {
    value.as_i64()?.checked_mul(1_000)
}

fn numeric_fields(row: &Value, keys: &[&str]) -> Map<String, Value> {
    keys.iter()
        .filter_map(|&key| {
            let value = row.get(key)?.as_number()?;
            Some((key.to_owned(), Value::Number(value.clone())))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Reading;

    #[test]
    fn local_access_defaults_off_and_can_be_revoked() {
        let root = tempfile::tempdir().unwrap();
        assert!(!enabled(root.path()));
        set_enabled(root.path(), true).unwrap();
        set_enabled(root.path(), true).unwrap();
        assert!(enabled(root.path()));
        set_enabled(root.path(), false).unwrap();
        set_enabled(root.path(), false).unwrap();
        assert!(!enabled(root.path()));
    }

    #[cfg(unix)]
    #[test]
    fn local_access_rejects_nonprivate_markers() {
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir().unwrap();
        set_enabled(root.path(), true).unwrap();
        fs::set_permissions(root.path().join(MARKER), fs::Permissions::from_mode(0o644)).unwrap();
        assert!(!enabled(root.path()));
    }

    #[test]
    fn missing_caches_return_empty_measurements() {
        let root = tempfile::tempdir().unwrap();
        let source = Source::Direct;
        let history = provide(root.path(), Query::History { source, days: 7 }).unwrap();
        assert_eq!(
            history,
            json!({
                "source": "direct", "history_updated_at_ms": null, "nights": [],
                "activity_daily": {}, "hourly_heart_rate": []
            })
        );
        let recent = provide(
            root.path(),
            Query::RecentHeartRate {
                source,
                minutes: 60,
            },
        )
        .unwrap();
        assert_eq!(
            recent,
            json!({"source": "direct", "readings": [], "truncated": false})
        );
    }

    #[test]
    fn history_keeps_only_requested_dates_and_public_metrics() {
        let now = "2026-11-28T01:00:00Z".parse().unwrap();
        let summary = json!({
            "tz": -5,
            "relay_url": "secret",
            "nights": [
                {"wake_ymd": "2026-11-26", "rhr": 65},
                {"wake_ymd": "2026-11-27", "rhr": 60, "hrv_ms": {"device": "secret"},
                 "start_unix": 1_795_754_400, "breath_rate": 14.1, "skin_temp": 31.0,
                 "ring_id": "secret", "sleep_score": {"score": 89, "debug": "secret"}},
                {"wake_ymd": "2026-11-28", "rhr": 70}
            ],
            "activity_daily": {"2026-11-27": {"steps": 3600, "token": "secret"}}
        });
        let hourly = json!({
            "hours": [
                {"ymd": "2026-11-27", "unix": 1_795_754_400, "median": 60, "device": "secret"},
                {"ymd": "2026-11-28", "median": 80}
            ]
        });
        let data = public_history("iphone", &summary, &hourly, 1, Some(42), now);
        assert_eq!(data["history_updated_at_ms"], 42);
        assert_eq!(
            data["nights"],
            json!([{"wake_ymd": "2026-11-27", "rhr": 60, "sleep_score": 89.0,
                    "start_ms": 1_795_754_400_000_i64, "respiratory_rate": 14.1, "skin_temp": 31.0}])
        );
        assert_eq!(
            data["activity_daily"],
            json!({ "2026-11-27": {"steps": 3600} })
        );
        assert_eq!(
            data["hourly_heart_rate"],
            json!([{"ymd": "2026-11-27", "timestamp_ms": 1_795_754_400_000_i64, "median": 60}])
        );
        assert!(!data.to_string().contains("secret"));
    }

    #[test]
    fn selects_saved_caches_without_mixing_source_readings() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().into()).unwrap();
        let relay = "http://example.invalid";
        store
            .save_relay_history(relay, &json!({ "summary": {} }))
            .unwrap();
        // Without a selected relay its cache is never served.
        let unselected = provide(root.path(), Query::Sources).unwrap();
        assert_eq!(unselected["sources"][0]["history_available"], false);
        let mut preferences = store.preferences().unwrap();
        preferences.relay_url = Some(relay.into());
        store.save_preferences(&preferences).unwrap();
        let now = Utc::now().timestamp_millis();
        for (path, unix_ms, bpm) in [
            (store.relay_database(relay), now - 5_000, 62.0),
            (store.database("test-ring"), now - 5_000, 73.0),
            (store.database("test-ring"), now - 120_000, 110.0),
        ] {
            storage::record(
                &path,
                &Reading {
                    unix_ms,
                    bpm,
                    hrv: Some(37.0),
                    stress: None,
                },
            )
            .unwrap();
        }
        let available = provide(root.path(), Query::Sources).unwrap();
        assert_eq!(
            available["sources"],
            json!([
                {"source": "iphone", "history_available": true, "live_available": true},
                {"source": "direct", "history_available": false, "live_available": true}
            ])
        );
        for (source, bpm) in [(Source::Iphone, 62.0), (Source::Direct, 73.0)] {
            let data = provide(root.path(), Query::RecentHeartRate { source, minutes: 1 }).unwrap();
            assert_eq!(data["source"], source.as_str());
            assert_eq!(data["readings"].as_array().unwrap().len(), 1);
            assert_eq!(data["readings"][0]["bpm"], bpm);
        }
    }

    #[test]
    fn direct_history_reads_a_legacy_store_without_upgrading_it() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().into()).unwrap();
        let path = store.database("test-ring");
        let now = Utc::now().timestamp();
        {
            let database = Connection::open(&path).unwrap();
            database
                .execute_batch(
                    "CREATE TABLE events (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        serial TEXT NOT NULL,
                        tag INTEGER NOT NULL,
                        name TEXT NOT NULL,
                        ring_timestamp INTEGER NOT NULL,
                        body BLOB NOT NULL,
                        decoded_json TEXT,
                        captured_unix INTEGER NOT NULL,
                        UNIQUE(serial, tag, ring_timestamp, body)
                    );",
                )
                .unwrap();
            for (tag, name, timestamp, decoded) in [
                (0x42, "time_sync", 0, json!({"unix_time": now - 1_800})),
                (
                    0x80,
                    "green_ibi_quality_event",
                    3_000,
                    json!({"hr_bpm": [72]}),
                ),
            ] {
                database
                    .execute(
                        "INSERT INTO events (serial, tag, name, ring_timestamp, body, decoded_json, captured_unix)
                         VALUES ('test-ring', ?1, ?2, ?3, X'00', ?4, ?5)",
                        (tag, name, timestamp, decoded.to_string(), now),
                    )
                    .unwrap();
            }
        }
        let before = fs::read(&path).unwrap();
        let data = provide(
            root.path(),
            Query::History {
                source: Source::Direct,
                days: 2,
            },
        )
        .unwrap();
        assert_eq!(data["hourly_heart_rate"][0]["median"], 72.0);
        assert_eq!(fs::read(&path).unwrap(), before);
        let (summary, _) = storage::summaries(&path);
        assert!(summary["error"].is_null());
        let database = Connection::open(&path).unwrap();
        assert!(storage::has_table(&database, "store_meta").unwrap());
    }

    #[test]
    fn capped_live_results_keep_the_newest_readings_in_time_order() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().into()).unwrap();
        let path = store.database("test-ring");
        let start = Utc::now().timestamp_millis() - 10_000;
        storage::record(
            &path,
            &Reading {
                unix_ms: start,
                bpm: 60.0,
                hrv: None,
                stress: None,
            },
        )
        .unwrap();
        Connection::open(&path)
            .unwrap()
            .execute(
                "WITH RECURSIVE offsets(i) AS (
                    SELECT 1 UNION ALL SELECT i + 1 FROM offsets WHERE i < ?2
                 )
                 INSERT INTO desktop_live_beats SELECT ?1 + i, 60, NULL, NULL FROM offsets",
                (start, MAX_RECENT_READINGS),
            )
            .unwrap();
        let data = provide(
            root.path(),
            Query::RecentHeartRate {
                source: Source::Direct,
                minutes: 1,
            },
        )
        .unwrap();
        let readings = data["readings"].as_array().unwrap();
        assert_eq!(data["truncated"], true);
        assert_eq!(readings.len(), MAX_RECENT_READINGS);
        assert_eq!(readings.first().unwrap()["timestamp_ms"], start + 1);
        assert_eq!(
            readings.last().unwrap()["timestamp_ms"],
            start + MAX_RECENT_READINGS as i64
        );
    }
}
