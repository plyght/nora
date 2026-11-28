//! The relay's current pairing code, for desktop UIs on the machine that runs the
//! relay: "Pair your iPhone: code ABCD-EFGH" plus a QR code of `qr_payload`.
//!
//! `desktop/relay/nora_relay.py` writes `pairing.json` (mode 0600) in its data
//! folder while pairing is open. The folder is `$NORA_RELAY_DATA` or, by default,
//! `~/.nora-relay` (see the README).

use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

use serde::Deserialize;

use crate::DesktopError;

const PAIR_FILE: &str = "pairing.json";
const CODE_ALPHABET: &str = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
const CODE_LENGTH: usize = 8;
const QR_PREFIX: &str = "nora-relay://pair?";
const FILE_LIMIT: u64 = 4096;

/// An open pairing window on the local relay.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RelayPairing {
    /// "ABCD-EFGH" while waiting for the iPhone; None once it has paired.
    pub code: Option<String>,
    /// `nora-relay://pair?endpoint=…&ipv4=…&code=…`, to render as a QR code. None
    /// once paired, or when the relay doesn't know its endpoint.
    pub qr_payload: Option<String>,
    /// The relay's fingerprint, "1A2B-3C4D"; the iPhone shows the same after pairing.
    pub fingerprint: String,
    pub endpoint: Option<String>,
    /// When the window closes (Unix milliseconds).
    pub expires_at_ms: u64,
    /// The iPhone has used the code. The window stays open for desktop setup.
    pub paired: bool,
}

#[derive(Deserialize)]
struct PairingFile {
    code: Option<String>,
    uri: Option<String>,
    fingerprint: String,
    endpoint: Option<String>,
    until: f64,
    #[serde(default)]
    paired: bool,
}

/// The relay's data folder: `$NORA_RELAY_DATA`, else `~/.nora-relay`.
pub fn default_relay_data_directory() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("NORA_RELAY_DATA").filter(|value| !value.is_empty()) {
        return Some(PathBuf::from(path));
    }
    std::env::var_os("HOME")
        .filter(|value| !value.is_empty())
        .map(|home| PathBuf::from(home).join(".nora-relay"))
}

/// The local relay's open pairing window, read from the default data folder.
/// `Ok(None)` when no relay runs here or pairing isn't open.
pub fn local_relay_pairing() -> Result<Option<RelayPairing>, DesktopError> {
    match default_relay_data_directory() {
        Some(directory) => relay_pairing(&directory),
        None => Ok(None),
    }
}

/// The open pairing window of the relay whose data folder is `directory`.
/// `Ok(None)` when there is none (no file, or the window has ended). The file
/// must be a regular file owned by this user with mode 0600.
pub fn relay_pairing(directory: &Path) -> Result<Option<RelayPairing>, DesktopError> {
    let Some(file) = open_private(&directory.join(PAIR_FILE))? else {
        return Ok(None);
    };
    let mut bytes = Vec::new();
    file.take(FILE_LIMIT + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > FILE_LIMIT {
        return Err(state("The relay's pairing file is too large"));
    }
    parse(&bytes, now_ms())
}

fn parse(bytes: &[u8], now_ms: u64) -> Result<Option<RelayPairing>, DesktopError> {
    let file: PairingFile =
        serde_json::from_slice(bytes).map_err(|_| state("The relay's pairing file is invalid"))?;
    if !file.until.is_finite() || file.until <= 0.0 {
        return Err(state("The relay's pairing file is invalid"));
    }
    let expires_at_ms = (file.until * 1000.0) as u64;
    if expires_at_ms <= now_ms {
        return Ok(None);
    }
    if file.fingerprint.len() != 8 || !file.fingerprint.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(state("The relay's pairing file is invalid"));
    }
    let code = match (file.paired, file.code) {
        (false, Some(code)) if valid_code(&code) => Some(code),
        (true, None) => None,
        _ => return Err(state("The relay's pairing file is invalid")),
    };
    let qr_payload = file.uri.filter(|uri| {
        code.is_some() && uri.starts_with(QR_PREFIX) && uri.is_ascii() && uri.len() <= 512
    });
    let fingerprint = file.fingerprint.to_ascii_uppercase();
    Ok(Some(RelayPairing {
        code: code.map(|code| format!("{}-{}", &code[..4], &code[4..])),
        qr_payload,
        fingerprint: format!("{}-{}", &fingerprint[..4], &fingerprint[4..]),
        endpoint: file.endpoint,
        expires_at_ms,
        paired: file.paired,
    }))
}

fn valid_code(code: &str) -> bool {
    code.len() == CODE_LENGTH && code.chars().all(|c| CODE_ALPHABET.contains(c))
}

fn open_private(path: &Path) -> Result<Option<File>, DesktopError> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    options
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32);
    let file = match options.open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    let metadata = file.metadata()?;
    if !metadata.is_file() {
        return Err(state("The relay's pairing file must be a regular file"));
    }
    #[cfg(unix)]
    if metadata.uid() != rustix::process::geteuid().as_raw() || metadata.mode() & 0o077 != 0 {
        return Err(state(
            "The relay's pairing file must be owned by you and private (mode 0600)",
        ));
    }
    Ok(Some(file))
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_millis() as u64)
}

fn state(message: &str) -> DesktopError {
    DesktopError::State(message.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    const OPEN: &str = r#"{"code":"ABCD2345","displayCode":"ABCD-2345","until":2000000000.5,
        "endpoint":"https://nora.tailnet.ts.net:8443","ipv4":"100.90.1.2","fingerprint":"b453deef",
        "uri":"nora-relay://pair?endpoint=https%3A%2F%2Fnora.tailnet.ts.net%3A8443&ipv4=100.90.1.2&code=ABCD2345",
        "paired":false}"#;

    #[test]
    fn open_pairing_shows_code_qr_and_fingerprint() {
        let pairing = parse(OPEN.as_bytes(), 1_000).unwrap().unwrap();
        assert_eq!(pairing.code.as_deref(), Some("ABCD-2345"));
        assert!(pairing.qr_payload.unwrap().ends_with("&code=ABCD2345"));
        assert_eq!(pairing.fingerprint, "B453-DEEF");
        assert_eq!(pairing.expires_at_ms, 2_000_000_000_500);
        assert!(!pairing.paired);
    }

    #[test]
    fn expired_window_is_none() {
        assert_eq!(parse(OPEN.as_bytes(), 2_000_000_000_500).unwrap(), None);
    }

    #[test]
    fn paired_window_has_no_code() {
        let paired = r#"{"until":2000000000,"fingerprint":"b453deef","paired":true}"#;
        let pairing = parse(paired.as_bytes(), 1_000).unwrap().unwrap();
        assert!(pairing.paired);
        assert_eq!((pairing.code, pairing.qr_payload), (None, None));
    }

    #[test]
    fn malformed_files_are_rejected() {
        for bad in [
            OPEN.replace("ABCD2345\",\"display", "ABCD234O\",\"display"),
            OPEN.replace("b453deef", "b453"),
            OPEN.replace("\"paired\":false", "\"paired\":true"),
            r#"{"until":"soon","fingerprint":"b453deef"}"#.to_owned(),
        ] {
            assert!(parse(bad.as_bytes(), 1_000).is_err(), "{bad}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn reads_only_private_files() {
        use std::os::unix::fs::PermissionsExt;
        let directory = tempfile::tempdir().unwrap();
        assert_eq!(relay_pairing(directory.path()).unwrap(), None);
        let path = directory.path().join(PAIR_FILE);
        std::fs::write(&path, OPEN).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert!(relay_pairing(directory.path()).is_err());
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let pairing = relay_pairing(directory.path()).unwrap();
        // The fixture's window ends in 2033.
        assert_eq!(pairing.unwrap().code.as_deref(), Some("ABCD-2345"));
    }
}
