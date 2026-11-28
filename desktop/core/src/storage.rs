use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};

use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    relay::{RelayClient, RelaySetup},
    DesktopError, Reading,
};

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default)]
pub(crate) struct Preferences {
    pub ring_id: Option<String>,
    pub serial: Option<String>,
    pub autoconnect: bool,
    pub last_sync: Option<u64>,
    pub live_enabled: Option<bool>,
    pub relay_url: Option<String>,
    pub relay_ipv4: Option<Ipv4Addr>,
}

pub(crate) struct Storage {
    root: PathBuf,
}

impl Storage {
    pub fn read_only(root: PathBuf) -> Self {
        Self { root }
    }

    pub fn new(root: PathBuf) -> Result<Self, DesktopError> {
        let mut dir = fs::DirBuilder::new();
        dir.recursive(true);
        #[cfg(unix)]
        dir.mode(0o700);
        dir.create(&root)?;
        // `DirBuilder::mode` only applies to a directory it creates; tighten a
        // pre-existing one too (it holds ring keys and relay tokens). A symlink is
        // left alone rather than chmod-ing its target.
        #[cfg(unix)]
        if fs::symlink_metadata(&root)?.is_dir() {
            fs::set_permissions(&root, fs::Permissions::from_mode(0o700))?;
        }
        Ok(Self { root })
    }

    pub fn preferences(&self) -> Result<Preferences, DesktopError> {
        match fs::read(self.root.join("preferences.json")) {
            Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Preferences::default()),
            Err(error) => Err(error.into()),
        }
    }

    pub fn save_preferences(&self, prefs: &Preferences) -> Result<(), DesktopError> {
        self.write_private("preferences.json", &serde_json::to_vec(prefs)?)?;
        Ok(())
    }

    pub fn configure_relay(
        &self,
        preferences: &mut Preferences,
        client: &RelayClient,
        token: &str,
    ) -> Result<(), DesktopError> {
        self.save_relay_token(&client.url, token.trim())?;
        let mut updated = preferences.clone();
        let previous = updated.relay_url.replace(client.url.clone());
        updated.relay_ipv4 = client.ipv4;
        self.save_preferences(&updated)?;
        *preferences = updated;
        if let Some(previous) = previous.filter(|old| old != &client.url) {
            let _ = self.clear_relay_token(&previous);
        }
        Ok(())
    }

    pub fn import_relay_setup(&self, preferences: &mut Preferences) -> Result<(), DesktopError> {
        let path = self.root.join("relay-setup.json");
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        options.custom_flags(
            (rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32,
        );
        let file = match options.open(&path) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error.into()),
        };
        let metadata = file.metadata()?;
        if !metadata.is_file() {
            return Err(DesktopError::State(
                "The relay setup must be a regular file".into(),
            ));
        }
        #[cfg(unix)]
        if metadata.uid() != rustix::process::geteuid().as_raw() || metadata.mode() & 0o777 != 0o600
        {
            return Err(DesktopError::State(
                "The relay setup file must be owned by you and use mode 0600".into(),
            ));
        }
        let mut bytes = Vec::new();
        file.take(8193).read_to_end(&mut bytes)?;
        if bytes.len() > 8192 {
            return Err(DesktopError::State(
                "The relay setup file is too large".into(),
            ));
        }
        let setup: RelaySetup = serde_json::from_slice(&bytes)
            .map_err(|_| DesktopError::State("The relay setup file is invalid".into()))?;
        let client = RelayClient::new(&setup.url, &setup.read_token, None)?;
        self.configure_relay(preferences, &client, &setup.read_token)?;
        #[cfg(unix)]
        {
            let current = fs::symlink_metadata(&path)?;
            if current.dev() != metadata.dev() || current.ino() != metadata.ino() {
                return Ok(());
            }
        }
        fs::remove_file(path)?;
        Ok(())
    }

    pub fn database(&self, id: &str) -> PathBuf {
        self.root.join(format!("ring-{}.sqlite", hex::encode(id)))
    }

    pub fn key(&self, id: &str) -> Result<Option<String>, DesktopError> {
        let name = format!("ring-{}.key", hex::encode(id));
        self.read_private(&name)?
            .map(|text| {
                let value = text.trim();
                if value.len() == 32 && value.bytes().all(|value| value.is_ascii_hexdigit()) {
                    Ok(value.to_owned())
                } else {
                    Err(DesktopError::State("Stored ring key is invalid".into()))
                }
            })
            .transpose()
    }

    pub fn save_key(&self, id: &str, key: &str) -> Result<(), DesktopError> {
        self.write_private(&format!("ring-{}.key", hex::encode(id)), key.as_bytes())?;
        Ok(())
    }

    pub fn clear_key(&self, id: &str) -> Result<(), DesktopError> {
        match fs::remove_file(self.root.join(format!("ring-{}.key", hex::encode(id)))) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => Ok(result?),
        }
    }

    pub fn relay_history(&self, url: &str) -> Result<Value, DesktopError> {
        relay_history_at(&self.relay_database(url))
    }

    pub fn save_relay_history(&self, url: &str, value: &Value) -> Result<(), DesktopError> {
        let db = open_writable(&self.relay_database(url))?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS desktop_relay_history (
                id INTEGER PRIMARY KEY CHECK (id=1), payload TEXT NOT NULL
            );",
        )?;
        db.execute(
            "INSERT OR REPLACE INTO desktop_relay_history VALUES (1,?1)",
            [serde_json::to_string(value)?],
        )?;
        Ok(())
    }

    pub fn relay_database(&self, url: &str) -> PathBuf {
        self.root.join(format!("relay-{}.sqlite", relay_id(url)))
    }

    pub fn relay_token(&self, url: &str) -> Result<Option<String>, DesktopError> {
        self.read_private(&format!("relay-{}.key", relay_id(url)))
    }

    pub fn save_relay_token(&self, url: &str, token: &str) -> Result<(), DesktopError> {
        self.write_private(&format!("relay-{}.key", relay_id(url)), token.as_bytes())?;
        Ok(())
    }

    /// Forget a relay the user disconnected from or replaced: its read token *and*
    /// its cached history / live readings (`relay-<id>.sqlite` with WAL/SHM), so
    /// nothing from a removed relay lingers or is served over local MCP.
    pub fn clear_relay_token(&self, url: &str) -> Result<(), DesktopError> {
        let id = relay_id(url);
        let mut result = Ok(());
        for name in [
            format!("relay-{id}.key"),
            format!("relay-{id}.sqlite"),
            format!("relay-{id}.sqlite-wal"),
            format!("relay-{id}.sqlite-shm"),
        ] {
            match fs::remove_file(self.root.join(name)) {
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) if result.is_ok() => result = Err(error.into()),
                _ => {}
            }
        }
        result
    }

    fn read_private(&self, name: &str) -> Result<Option<String>, DesktopError> {
        let path = self.root.join(name);
        match fs::symlink_metadata(&path) {
            Ok(metadata) => {
                if !metadata.is_file() {
                    return Err(DesktopError::State(
                        "Credential is not a regular file".into(),
                    ));
                }
                #[cfg(unix)]
                {
                    if metadata.permissions().mode() & 0o077 != 0 {
                        return Err(DesktopError::State(
                            "Credential file must be private".into(),
                        ));
                    }
                }
                Ok(Some(fs::read_to_string(path)?))
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn write_private(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        let mut staged = tempfile::NamedTempFile::new_in(&self.root)?;
        staged.write_all(bytes)?;
        staged.as_file().sync_all()?;
        staged.persist(self.root.join(name))?;
        Ok(())
    }
}

pub(crate) fn relay_history_at(path: &Path) -> Result<Value, DesktopError> {
    if !path.is_file() {
        return Ok(Value::Null);
    }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    if !has_table(&db, "desktop_relay_history")? {
        return Ok(Value::Null);
    }
    let payload: String = db.query_row(
        "SELECT payload FROM desktop_relay_history WHERE id=1",
        [],
        |row| row.get(0),
    )?;
    Ok(serde_json::from_str(&payload)?)
}

fn relay_id(url: &str) -> String {
    hex::encode(ring::digest::digest(&ring::digest::SHA256, url.as_bytes()).as_ref())
}

pub(crate) fn copy_database(
    source: String,
    destination: &Path,
    backup: bool,
) -> Result<(), DesktopError> {
    let parent = destination
        .parent()
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let mut builder = tempfile::Builder::new();
    #[cfg(unix)]
    builder.permissions(fs::Permissions::from_mode(0o700));
    let staging = builder.tempdir_in(parent)?;
    let staged = staging.path().join("nora.sqlite");
    let staged_path = staged.to_string_lossy().into_owned();
    if backup {
        nora_core::backup_database(source, staged_path).map(|_| ())
    } else {
        nora_core::export_database(source, staged_path)
    }
    .map_err(|error| DesktopError::State(error.to_string()))?;
    #[cfg(unix)]
    {
        fs::set_permissions(&staged, fs::Permissions::from_mode(0o600))?;
    }
    fs::File::open(&staged)?.sync_all()?;
    fs::hard_link(&staged, destination)?;
    Ok(())
}

pub(crate) fn history(path: &Path) -> Result<Vec<Reading>, DesktopError> {
    read_history(path, i64::MIN, i64::MAX, 900)
}

pub(crate) fn read_history(
    path: &Path,
    start_ms: i64,
    end_ms: i64,
    limit: u32,
) -> Result<Vec<Reading>, DesktopError> {
    if !path.is_file() {
        return Ok(Vec::new());
    }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    if !has_table(&db, "desktop_live_beats")? {
        return Ok(Vec::new());
    }
    let mut query = db.prepare(
        "SELECT unix_ms,bpm,hrv,stress FROM desktop_live_beats
         WHERE unix_ms >= ?1 AND unix_ms <= ?2 ORDER BY unix_ms DESC LIMIT ?3",
    )?;
    let mut values = query
        .query_map(params![start_ms, end_ms, limit], |row| {
            Ok(Reading {
                unix_ms: row.get(0)?,
                bpm: row.get(1)?,
                hrv: row.get(2)?,
                stress: row.get(3)?,
            })
        })?
        .collect::<Result<Vec<_>, _>>()?;
    values.reverse();
    Ok(values)
}

pub(crate) fn record(path: &Path, record: &Reading) -> Result<(), DesktopError> {
    let db = open_writable(path)?;
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS desktop_live_beats (
            unix_ms INTEGER PRIMARY KEY, bpm REAL NOT NULL, hrv REAL, stress REAL
        );",
    )?;
    db.execute(
        "INSERT OR IGNORE INTO desktop_live_beats VALUES (?1,?2,?3,?4)",
        params![record.unix_ms, record.bpm, record.hrv, record.stress],
    )?;
    Ok(())
}

pub(crate) fn has_table(db: &Connection, name: &str) -> Result<bool, DesktopError> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        [name],
        |row| row.get(0),
    )?)
}

fn open_writable(path: &Path) -> Result<Connection, DesktopError> {
    if !path.is_file() {
        let mut options = OpenOptions::new();
        options.create(true).write(true);
        #[cfg(unix)]
        options.mode(0o600);
        options.open(path)?;
    }
    let db = Connection::open(path)?;
    db.busy_timeout(std::time::Duration::from_secs(1))?;
    db.execute_batch("PRAGMA journal_mode=WAL;")?;
    Ok(db)
}

pub(crate) fn summaries(path: &Path) -> (Value, Value) {
    if !path.is_file() {
        return (Value::Null, Value::Null);
    }
    let tz_offset = local_utc_offset_minutes();
    let file = path.to_string_lossy().into_owned();
    let summary = serde_json::from_str(&nora_core::summary_json_minutes(file.clone(), tz_offset))
        .unwrap_or(Value::Null);
    let hourly = serde_json::from_str(&nora_core::hourly_hr_json_minutes(file, tz_offset, 30))
        .unwrap_or(Value::Null);
    (summary, hourly)
}

/// The machine's current UTC offset in minutes (exact for half-hour zones). The
/// summary applies one offset to every night, so nights recorded under a
/// different DST offset are labelled with today's offset — a core limitation.
pub(crate) fn local_utc_offset_minutes() -> i32 {
    utc_offset_minutes(chrono::Local::now().offset().local_minus_utc())
}

fn utc_offset_minutes(seconds: i32) -> i32 {
    (f64::from(seconds) / 60.0).round() as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn tightens_a_preexisting_data_directory() {
        let root = tempfile::tempdir().unwrap();
        let data = root.path().join("nora");
        fs::create_dir(&data).unwrap();
        fs::set_permissions(&data, fs::Permissions::from_mode(0o755)).unwrap();
        Storage::new(data.clone()).unwrap();
        assert_eq!(
            fs::metadata(&data).unwrap().permissions().mode() & 0o777,
            0o700
        );
    }

    #[test]
    fn clearing_a_relay_removes_its_token_and_cache() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().to_path_buf()).unwrap();
        let relay = "http://example.invalid";
        store.save_relay_token(relay, "token").unwrap();
        store
            .save_relay_history(relay, &serde_json::json!({"summary": {}}))
            .unwrap();
        assert!(store.relay_database(relay).exists());
        store.clear_relay_token(relay).unwrap();
        assert!(store.relay_token(relay).unwrap().is_none());
        assert!(!store.relay_database(relay).exists());
        assert!(!store
            .relay_database(relay)
            .with_extension("sqlite-wal")
            .exists());
        store.clear_relay_token(relay).unwrap();
    }

    #[test]
    fn utc_offsets_are_minutes_not_truncated_hours() {
        assert_eq!(utc_offset_minutes(5 * 3600 + 1800), 330);
        assert_eq!(utc_offset_minutes(-(3 * 3600 + 1800)), -210);
        assert_eq!(utc_offset_minutes(3600), 60);
    }

    #[test]
    fn saved_relay_pinning_survives_reload_and_clears_on_replacement() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().to_path_buf()).unwrap();
        let mut preferences = store.preferences().unwrap();
        let ip: Ipv4Addr = "100.75.4.3".parse().unwrap();
        let client =
            RelayClient::new("https://nora.tailnet.ts.net:8443", "sample-token", Some(ip)).unwrap();
        store
            .configure_relay(&mut preferences, &client, "sample-token")
            .unwrap();
        let persisted = store.preferences().unwrap();
        let url = persisted.relay_url.unwrap();
        let token = store.relay_token(&url).unwrap().unwrap();
        let resumed = RelayClient::new(&url, &token, persisted.relay_ipv4).unwrap();
        assert_eq!(resumed.ipv4, Some(ip));
        let replacement =
            RelayClient::new("https://elsewhere.example.org", "replacement", None).unwrap();
        store
            .configure_relay(&mut preferences, &replacement, "replacement")
            .unwrap();
        assert_eq!(store.preferences().unwrap().relay_ipv4, None);
    }

    #[test]
    fn imports_a_private_setup_file_once() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().to_path_buf()).unwrap();
        let mut preferences = Preferences::default();
        let json = br#"{"url":"https://relay.example/","readToken":"safe-token"}"#;
        fs::write(root.path().join("relay-setup.json"), json).unwrap();
        #[cfg(unix)]
        {
            fs::set_permissions(
                root.path().join("relay-setup.json"),
                fs::Permissions::from_mode(0o644),
            )
            .unwrap();
            assert!(store.import_relay_setup(&mut preferences).is_err());
            assert!(preferences.relay_url.is_none());
            assert!(root.path().join("relay-setup.json").is_file());
        }
        store.write_private("relay-setup.json", json).unwrap();
        store.import_relay_setup(&mut preferences).unwrap();
        assert_eq!(
            preferences.relay_url.as_deref(),
            Some("https://relay.example")
        );
        assert_eq!(
            store.preferences().unwrap().relay_url,
            preferences.relay_url
        );
        assert_eq!(
            store
                .relay_token("https://relay.example")
                .unwrap()
                .as_deref(),
            Some("safe-token")
        );
        assert!(!root.path().join("relay-setup.json").exists());
    }

    #[test]
    fn copies_relay_history_and_live_readings_without_overwriting_a_file() {
        let root = tempfile::tempdir().unwrap();
        let store = Storage::new(root.path().to_path_buf()).unwrap();
        let url = "https://relay.example";
        let database = store.relay_database(url);
        let payload = serde_json::json!({
            "summary": {"sleep": {"score": 85}},
            "hourlyHR": {},
            "updatedAtMs": 100
        });
        assert!(store.relay_history(url).unwrap().is_null());
        record(
            &database,
            &Reading {
                unix_ms: 100,
                bpm: 68.0,
                hrv: Some(41.0),
                stress: None,
            },
        )
        .unwrap();
        store.save_relay_history(url, &payload).unwrap();
        assert_eq!(store.relay_history(url).unwrap(), payload);
        for (filename, backup) in [("export.sqlite", false), ("backup.sqlite", true)] {
            let copy = root.path().join(filename);
            let source = database.to_string_lossy().into_owned();
            copy_database(source.clone(), &copy, backup).unwrap();
            assert_eq!(history(&copy).unwrap().len(), 1);
            let db = Connection::open(&copy).unwrap();
            assert!(has_table(&db, "desktop_relay_history").unwrap());
            assert!(copy_database(source, &copy, backup).is_err());
            assert_eq!(history(&copy).unwrap().len(), 1);
        }
    }

    #[test]
    fn persists_readings_without_writing_keys_to_the_database() {
        let root = std::env::temp_dir().join(format!("nora-desktop-test-{}", std::process::id()));
        let store = Storage::new(root.clone()).unwrap();
        let ring = "hci0/device";
        let database = store.database(ring);
        let key = "00112233445566778899aabbccddeeff";
        store.save_key(ring, key).unwrap();
        let reading = Reading {
            unix_ms: 100,
            bpm: 68.0,
            hrv: None,
            stress: None,
        };
        record(&database, &reading).unwrap();
        record(&database, &reading).unwrap();
        assert_eq!(history(&database).unwrap().len(), 1);
        assert_eq!(store.key(ring).unwrap().as_deref(), Some(key));
        assert!(!fs::read(&database)
            .unwrap()
            .windows(key.len())
            .any(|value| value == key.as_bytes()));
        store.clear_key(ring).unwrap();
        assert_eq!(store.key(ring).unwrap(), None);
        assert_eq!(history(&database).unwrap().len(), 1);
        fs::remove_dir_all(root).unwrap();
    }
}
