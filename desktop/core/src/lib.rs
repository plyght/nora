pub mod ask;
mod discovery;
pub mod mcp;
mod pairing;
mod relay;
mod storage;

pub use pairing::{default_relay_data_directory, local_relay_pairing, relay_pairing, RelayPairing};

use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::sync::{Arc, RwLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use btleplug::api::{Central as _, Manager as _, Peripheral as _};
use btleplug::platform::Manager;
use nora_core::live::{LiveBaseline, LiveBeat, LiveListener, LiveMotion};
use nora_core::{BleWriter, PairReport, RingSession, SyncError, SyncProgressListener, SyncReport};
use oura_link::ble::{self, BleTransport};
use oura_link::transport::Transport;
use oura_link::OuraClient;
use serde_json::Value;
use tokio::sync::{broadcast, mpsc};
use tokio::task::JoinHandle;
use tokio::time::Instant;

use discovery::DiscoveredRelay;
use relay::{
    parse_phone_pairing, tailnet_origin, RelayClient, RelayHistory, RelayLive, RelayPoller,
};
use storage::{Preferences, Storage};

#[derive(Debug, thiserror::Error)]
pub enum DesktopError {
    #[error(transparent)]
    File(#[from] std::io::Error),
    #[error(transparent)]
    Serialization(#[from] serde_json::Error),
    #[error(transparent)]
    Database(#[from] rusqlite::Error),
    #[error("{0}")]
    State(String),
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum Phase {
    #[default]
    Idle,
    Scanning,
    Connecting,
    Connected,
    Reconnecting,
}

#[derive(Clone, Debug)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub rssi: i16,
}

#[derive(Clone, Copy, Debug)]
pub struct Reading {
    pub unix_ms: i64,
    pub bpm: f64,
    pub hrv: Option<f64>,
    pub stress: Option<f64>,
}

#[derive(Clone, Debug, Default)]
pub struct Snapshot {
    pub phase: Phase,
    pub relay_url: Option<String>,
    pub relay_status: String,
    pub relay_discovering: bool,
    pub relay_discovery_status: String,
    pub relay_candidates: Vec<String>,
    pub devices: Vec<Device>,
    pub selected_id: Option<String>,
    pub serial: Option<String>,
    pub paired: bool,
    pub live_enabled: bool,
    pub live_status: String,
    pub bpm: Option<f64>,
    pub hrv: Option<f64>,
    pub stress: Option<f64>,
    pub history: Vec<Reading>,
    pub battery_percent: Option<u8>,
    pub charging: Option<bool>,
    pub rssi: Option<i16>,
    pub syncing: bool,
    pub events_synced: u32,
    pub last_sync_unix_ms: Option<u64>,
    pub summary: Value,
    pub hourly_hr: Value,
    pub raw_events: Value,
    pub notice: Option<String>,
    pub error: Option<String>,
}

pub enum Command {
    Scan,
    Connect(String),
    Disconnect,
    Pair(Option<String>),
    Sync,
    SetLive(bool),
    Locate,
    Backup(PathBuf),
    Export(PathBuf),
    LoadEvents { filter: String, limit: u32 },
    CheckIntegrity,
    FactoryReset(String),
    Forget,
    ConfigureRelay { url: String, token: String },
    PairPhone(String),
    FindRelay,
    SelectRelay(String),
    UseDirectBluetooth,
}

#[derive(Clone)]
pub struct Desktop {
    tx: mpsc::UnboundedSender<Command>,
    published: Arc<RwLock<Snapshot>>,
}

impl Desktop {
    pub fn localhost() -> Result<Self, DesktopError> {
        Self::open(Self::data_directory()?)
    }

    pub fn data_directory() -> Result<PathBuf, DesktopError> {
        let root = std::env::var_os("XDG_DATA_HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .filter(|path| path.is_absolute())
            .or_else(|| {
                std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share"))
            })
            .ok_or_else(|| DesktopError::State("Nora needs a local data directory".into()))?;
        Ok(root.join("nora"))
    }

    pub fn open(root: impl Into<PathBuf>) -> Result<Self, DesktopError> {
        let store = Storage::new(root.into())?;
        let mut preferences = store.preferences()?;
        let setup_error = store
            .import_relay_setup(&mut preferences)
            .err()
            .map(|error| error.to_string());
        let state = Snapshot {
            error: setup_error,
            relay_url: preferences.relay_url.clone(),
            selected_id: preferences.ring_id.clone(),
            serial: preferences.serial.clone(),
            live_enabled: preferences.live_enabled.unwrap_or(true),
            last_sync_unix_ms: preferences.last_sync,
            live_status: "Paused".into(),
            ..Snapshot::default()
        };
        let (tx, commands) = mpsc::unbounded_channel();
        let (event_tx, events) = mpsc::unbounded_channel();
        let published = Arc::new(RwLock::new(state.clone()));
        let worker = Worker {
            store,
            preferences,
            state,
            published: published.clone(),
            event_tx,
            epoch: 0,
            link: None,
            relay: None,
            discovery_id: 0,
            discovered_relays: Vec::new(),
            scan_in_progress: false,
            connect_in_progress: false,
            pairing: false,
            resetting: false,
            live_active: false,
            live_ready: false,
            sync_pending: false,
            next_retry: None,
            retry_delay: Duration::from_secs(2),
            next_sync: None,
        };
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?;
        std::thread::Builder::new()
            .name("nora-desktop".into())
            .spawn(move || runtime.block_on(worker.run(commands, events)))?;
        Ok(Self { tx, published })
    }

    pub fn snapshot(&self) -> Snapshot {
        self.published
            .read()
            .unwrap_or_else(|error| error.into_inner())
            .clone()
    }

    pub fn command(&self, command: Command) -> Result<(), DesktopError> {
        self.tx
            .send(command)
            .map_err(|_| DesktopError::State("Nora’s data connection worker has stopped".into()))
    }
}

enum Event {
    Scanned(Result<Vec<Device>, String>),
    Opened(u64, Result<ConnectedRing, String>),
    Lost(u64, String),
    LiveState(u64, String),
    Beat(u64, Reading),
    LiveEnded(u64, Option<String>),
    Progress(u64, String, u32),
    Synced(u64, Result<SyncReport, String>),
    Paired(u64, Result<PairReport, String>),
    Reset(u64, Result<String, String>),
    Located(u64, Result<i16, String>),
    Summary(u64, Value, Value),
    Stored(Result<String, String>),
    Events(u64, Value),
    RelayLive(u64, Result<Option<RelayLive>, String>),
    RelayHistory(u64, Result<Option<RelayHistory>, String>),
    RelayDiscovered(u64, Result<Vec<DiscoveredRelay>, String>),
    RelayAddressFound(u64, Ipv4Addr),
}

struct ConnectedRing {
    transport: Arc<BleTransport>,
    battery: Option<u8>,
    serial: Option<String>,
}

#[derive(Clone)]
struct CharacteristicWriter(mpsc::UnboundedSender<Vec<u8>>);

impl BleWriter for CharacteristicWriter {
    fn write(&self, data: Vec<u8>) {
        let _ = self.0.send(data);
    }
}

struct Link {
    transport: Arc<BleTransport>,
    writer: CharacteristicWriter,
    session: Arc<RwLock<Arc<RingSession>>>,
    reader_task: JoinHandle<()>,
    writer_task: JoinHandle<()>,
}

impl Link {
    fn open(
        transport: Arc<BleTransport>,
        epoch: u64,
        events: mpsc::UnboundedSender<Event>,
    ) -> Self {
        let (tx, mut writes) = mpsc::unbounded_channel::<Vec<u8>>();
        let writer = CharacteristicWriter(tx);
        let session = Arc::new(RwLock::new(RingSession::new(Box::new(writer.clone()))));
        let mut incoming = transport.subscribe();
        let reader_session = Arc::clone(&session);
        let reader_events = events.clone();
        let reader_task = tokio::spawn(async move {
            loop {
                match incoming.recv().await {
                    Ok(bytes) => {
                        let session = reader_session
                            .read()
                            .unwrap_or_else(|error| error.into_inner());
                        session.push_frame(bytes);
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(broadcast::error::RecvError::Closed) => {
                        let _ = reader_events.send(Event::Lost(
                            epoch,
                            "Ring stopped sending Bluetooth data".into(),
                        ));
                        break;
                    }
                }
            }
        });
        let outgoing = Arc::clone(&transport);
        let writer_task = tokio::spawn(async move {
            while let Some(bytes) = writes.recv().await {
                match tokio::time::timeout(Duration::from_secs(8), outgoing.write(&bytes)).await {
                    Ok(Ok(())) => {}
                    Ok(Err(error)) => {
                        let _ = events.send(Event::Lost(epoch, error.to_string()));
                        break;
                    }
                    Err(_) => {
                        let _ =
                            events.send(Event::Lost(epoch, "Timed out writing to the ring".into()));
                        break;
                    }
                }
            }
        });
        Self {
            transport,
            writer,
            session,
            reader_task,
            writer_task,
        }
    }

    fn session(&self) -> Arc<RingSession> {
        self.session
            .read()
            .unwrap_or_else(|error| error.into_inner())
            .clone()
    }

    fn renew_session(&self) {
        *self
            .session
            .write()
            .unwrap_or_else(|error| error.into_inner()) =
            RingSession::new(Box::new(self.writer.clone()));
    }

    async fn close(self) {
        self.session().cancel("Bluetooth connection closed".into());
        self.reader_task.abort();
        self.writer_task.abort();
        let _ = self.transport.disconnect().await;
    }
}

struct SharedTransport(Arc<BleTransport>);

#[async_trait::async_trait]
impl Transport for SharedTransport {
    async fn write(&self, data: &[u8]) -> oura_link::Result<()> {
        self.0.write(data).await
    }

    fn subscribe(&self) -> broadcast::Receiver<Vec<u8>> {
        self.0.subscribe()
    }
}

struct LiveEvents {
    epoch: u64,
    tx: mpsc::UnboundedSender<Event>,
}

impl LiveListener for LiveEvents {
    fn on_beat(&self, beat: LiveBeat) {
        let _ = self.tx.send(Event::Beat(
            self.epoch,
            Reading {
                unix_ms: beat.unix_ms.round() as i64,
                bpm: beat.smoothed_bpm,
                hrv: beat.rmssd_ms,
                stress: beat.stress,
            },
        ));
    }

    fn on_motion(&self, _motion: LiveMotion) {}

    fn on_state(&self, state: String) {
        let _ = self.tx.send(Event::LiveState(self.epoch, state));
    }
}

impl SyncProgressListener for LiveEvents {
    fn on_progress(&self, stage: String, _bytes_left: u64, events_synced: u32) {
        let stage = match stage.as_str() {
            "auth" => "Checking ring key",
            "setup" | "time" => "Preparing",
            "sync" | "rebase" => "Syncing",
            _ => return,
        };
        let _ = self
            .tx
            .send(Event::Progress(self.epoch, stage.into(), events_synced));
    }
}

struct Worker {
    store: Storage,
    preferences: Preferences,
    state: Snapshot,
    published: Arc<RwLock<Snapshot>>,
    event_tx: mpsc::UnboundedSender<Event>,
    epoch: u64,
    link: Option<Link>,
    relay: Option<RelayPoller>,
    discovery_id: u64,
    discovered_relays: Vec<DiscoveredRelay>,
    scan_in_progress: bool,
    connect_in_progress: bool,
    pairing: bool,
    resetting: bool,
    live_active: bool,
    live_ready: bool,
    sync_pending: bool,
    next_retry: Option<Instant>,
    retry_delay: Duration,
    next_sync: Option<Instant>,
}

impl Worker {
    async fn run(
        mut self,
        mut commands: mpsc::UnboundedReceiver<Command>,
        mut events: mpsc::UnboundedReceiver<Event>,
    ) {
        if self.preferences.relay_url.is_some() {
            self.resume_relay();
        } else {
            self.load_selection();
            if self.preferences.autoconnect {
                self.connect_selected();
            }
        }
        self.publish();
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                command = commands.recv() => {
                    let Some(command) = command else { break };
                    self.state.error = self.dispatch(command).await.err().map(|error| error.to_string());
                    self.publish();
                }
                event = events.recv() => {
                    let Some(event) = event else { break };
                    self.receive(event).await;
                    self.publish();
                }
                _ = tick.tick() => {
                    let now = Instant::now();
                    if self.preferences.relay_url.is_some() {
                        self.poll_relay();
                        self.publish();
                        continue;
                    }
                    if self.next_retry.is_some_and(|retry| retry <= now) {
                        self.next_retry = None;
                        self.connect_selected();
                        self.publish();
                    }
                    if self.next_sync.is_some_and(|next| next <= now) {
                        self.next_sync = Some(now + Duration::from_secs(300));
                        self.sync_pending = true;
                        self.start_pending_sync();
                        self.publish();
                    }
                }
            }
        }
        self.detach().await;
    }

    fn publish(&self) {
        *self
            .published
            .write()
            .unwrap_or_else(|error| error.into_inner()) = self.state.clone();
    }

    async fn dispatch(&mut self, command: Command) -> Result<(), DesktopError> {
        let command = match command {
            Command::ConfigureRelay { url, token } => {
                let ipv4 = self.preferences.relay_ipv4.filter(|_| {
                    self.preferences.relay_url.as_ref().is_some_and(|saved| {
                        url::Url::parse(saved).ok() == url::Url::parse(url.trim()).ok()
                    })
                });
                self.configure_relay(&url, &token, ipv4).await?;
                return Ok(());
            }
            Command::PairPhone(link) => {
                let (ip, token) = parse_phone_pairing(&link).ok_or_else(|| {
                    DesktopError::State("Paste the pairing link from Nora on your iPhone".into())
                })?;
                let client = RelayClient::phone(ip, &token)?;
                let probe = client.clone();
                tokio::task::spawn_blocking(move || probe.check_phone())
                    .await
                    .map_err(|_| DesktopError::State("Could not verify the iPhone relay".into()))?
                    .map_err(DesktopError::State)?;
                self.save_relay(client, &token).await?;
                return Ok(());
            }
            Command::FindRelay => {
                self.find_relay();
                return Ok(());
            }
            Command::SelectRelay(url) => {
                let index = self
                    .discovered_relays
                    .iter()
                    .position(|relay| relay.url == url)
                    .ok_or_else(|| {
                        DesktopError::State("Find your relay again before selecting it.".into())
                    })?;
                let found = self.discovered_relays.remove(index);
                let result = self
                    .configure_relay(&found.url, &found.read_token, found.ipv4)
                    .await;
                if result.is_err() {
                    self.discovered_relays.insert(index, found);
                }
                return result;
            }
            Command::UseDirectBluetooth => {
                self.clear_discovery();
                let mut preferences = self.preferences.clone();
                let previous = preferences.relay_url.take();
                preferences.relay_ipv4 = None;
                self.store.save_preferences(&preferences)?;
                self.preferences = preferences;
                if let Some(previous) = previous {
                    let _ = self.store.clear_relay_token(&previous);
                }
                self.relay = None;
                self.detach().await;
                self.state.relay_url = None;
                self.state.relay_status.clear();
                self.state.selected_id = self.preferences.ring_id.clone();
                self.load_selection();
                if self.preferences.autoconnect {
                    self.connect_selected();
                }
                return Ok(());
            }
            other => other,
        };
        if self.preferences.relay_url.is_some() {
            return self.dispatch_relay(command);
        }
        match command {
            Command::Scan => self.scan()?,
            Command::Connect(id) => {
                if id.trim().is_empty() {
                    return Err(DesktopError::State("Select a ring first".into()));
                }
                if self.state.selected_id.as_deref() != Some(id.as_str()) {
                    self.preferences.serial = None;
                    self.preferences.last_sync = None;
                }
                self.detach().await;
                self.preferences.ring_id = Some(id.clone());
                self.preferences.autoconnect = true;
                self.state.selected_id = Some(id);
                self.store.save_preferences(&self.preferences)?;
                self.load_selection();
                self.connect_selected();
            }
            Command::Disconnect => {
                self.preferences.autoconnect = false;
                self.store.save_preferences(&self.preferences)?;
                self.detach().await;
            }
            Command::Pair(key) => self.pair(key)?,
            Command::Sync => {
                if self.link.is_none() || !self.state.paired {
                    return Err(DesktopError::State("Connect a paired ring to sync".into()));
                }
                self.sync_pending = true;
                self.start_pending_sync();
            }
            Command::SetLive(enabled) => {
                self.state.live_enabled = enabled;
                self.preferences.live_enabled = Some(enabled);
                self.store.save_preferences(&self.preferences)?;
                if enabled {
                    self.start_live();
                } else if self.live_active && !self.state.syncing {
                    if let Some(link) = &self.link {
                        link.session().cancel("Live paused".into());
                    }
                }
            }
            Command::Locate => self.locate()?,
            Command::Backup(path) => self.copy_database(path, true)?,
            Command::Export(path) => self.copy_database(path, false)?,
            Command::CheckIntegrity => self.check_integrity()?,
            Command::LoadEvents { filter, limit } => {
                let path = self.database_path()?;
                let tx = self.event_tx.clone();
                let epoch = self.epoch;
                tokio::task::spawn_blocking(move || {
                    let raw = nora_core::events_json(path, filter, limit.clamp(1, 1000));
                    let events = serde_json::from_str(&raw).unwrap_or(Value::Null);
                    let _ = tx.send(Event::Events(epoch, events));
                });
            }
            Command::FactoryReset(serial) => self.reset(serial)?,
            Command::ConfigureRelay { .. }
            | Command::PairPhone(_)
            | Command::FindRelay
            | Command::SelectRelay(_)
            | Command::UseDirectBluetooth => unreachable!(),
            Command::Forget => {
                self.detach().await;
                if let Some(id) = self.state.selected_id.as_deref() {
                    self.store.clear_key(id)?;
                }
                self.preferences.autoconnect = false;
                self.state.paired = false;
                self.store.save_preferences(&self.preferences)?;
                self.state.notice =
                    Some("Ring key removed from this computer. Local history was kept.".into());
            }
        }
        Ok(())
    }

    async fn configure_relay(
        &mut self,
        url: &str,
        token: &str,
        ipv4: Option<Ipv4Addr>,
    ) -> Result<(), DesktopError> {
        let client = RelayClient::new(url, token, ipv4)?;
        self.save_relay(client, token).await
    }

    async fn save_relay(&mut self, client: RelayClient, token: &str) -> Result<(), DesktopError> {
        self.store
            .configure_relay(&mut self.preferences, &client, token)?;
        self.clear_discovery();
        self.detach().await;
        self.enter_relay(client);
        Ok(())
    }

    fn clear_discovery(&mut self) {
        self.discovery_id = self.discovery_id.wrapping_add(1);
        self.discovered_relays.clear();
        self.state.relay_candidates.clear();
        self.state.relay_discovering = false;
        self.state.relay_discovery_status.clear();
    }

    fn find_relay(&mut self) {
        if self.state.relay_discovering {
            return;
        }
        self.clear_discovery();
        self.state.relay_discovering = true;
        self.state.relay_discovery_status = "Looking for Nora relays on your tailnet…".into();
        let id = self.discovery_id;
        let events = self.event_tx.clone();
        tokio::spawn(async move {
            let result = discovery::find_relays().await;
            let _ = events.send(Event::RelayDiscovered(id, result));
        });
    }

    async fn receive_discovered_relays(&mut self, result: Result<Vec<DiscoveredRelay>, String>) {
        self.state.relay_discovering = false;
        let mut relays = match result {
            Ok(relays) => relays,
            Err(message) => {
                self.state.relay_discovery_status = message;
                return;
            }
        };
        match relays.len() {
            0 => {
                self.state.relay_discovery_status = "No Nora relay found on your tailnet.".into();
            }
            1 => {
                if let Some(relay) = relays.pop() {
                    if let Err(error) = self
                        .configure_relay(&relay.url, &relay.read_token, relay.ipv4)
                        .await
                    {
                        self.state.relay_discovery_status = error.to_string();
                    }
                }
            }
            _ => {
                self.state.relay_candidates =
                    relays.iter().map(|relay| relay.url.clone()).collect();
                self.discovered_relays = relays;
                self.state.relay_discovery_status = "Choose a Nora relay.".into();
            }
        }
    }

    fn resume_relay(&mut self) {
        let Some(url) = self.preferences.relay_url.clone() else {
            return;
        };
        let client = self
            .store
            .relay_token(&url)
            .and_then(|key| {
                key.ok_or_else(|| {
                    DesktopError::State("Enter the relay read token in Settings".into())
                })
            })
            .and_then(|token| RelayClient::new(&url, &token, self.preferences.relay_ipv4));
        match client {
            Ok(client) => self.enter_relay(client),
            Err(error) => {
                self.state.relay_status = "Relay setup needed".into();
                self.state.error = Some(error.to_string());
            }
        }
    }

    async fn set_relay_address(&mut self, ipv4: Ipv4Addr) -> Result<(), DesktopError> {
        let Some(relay) = self
            .relay
            .as_ref()
            .filter(|relay| relay.client.ipv4.is_none())
        else {
            return Ok(());
        };
        let client = relay.client.with_ipv4(ipv4)?;
        if client.ipv4.is_none() {
            return Ok(());
        }
        let mut preferences = self.preferences.clone();
        preferences.relay_ipv4 = client.ipv4;
        self.store.save_preferences(&preferences)?;
        self.preferences = preferences;
        self.detach().await;
        self.enter_relay(client);
        Ok(())
    }

    fn enter_relay(&mut self, client: RelayClient) {
        let previous_url = self.state.relay_url.clone();
        self.state.relay_url = Some(client.url.clone());
        self.state.relay_status = "Connecting to relay".into();
        self.state.selected_id = None;
        self.state.serial = None;
        self.state.paired = false;
        self.state.battery_percent = None;
        self.state.charging = None;
        self.state.rssi = None;
        self.state.raw_events = Value::Null;
        self.state.phase = Phase::Connecting;
        self.state.live_status = "Waiting for live data".into();
        if previous_url.as_deref() != Some(client.url.as_str()) || self.relay.is_none() {
            let cached = self.store.relay_history(&client.url).unwrap_or(Value::Null);
            self.state.summary = cached.get("summary").cloned().unwrap_or(Value::Null);
            self.state.hourly_hr = cached.get("hourlyHR").cloned().unwrap_or(Value::Null);
            self.state.last_sync_unix_ms = cached.get("updatedAtMs").and_then(Value::as_u64);
            let database = self.store.relay_database(&client.url);
            self.state.history = storage::history(&database).unwrap_or_default();
            self.state.bpm = self.state.history.last().map(|reading| reading.bpm);
            self.state.hrv = self.state.history.last().and_then(|reading| reading.hrv);
            self.state.stress = self.state.history.last().and_then(|reading| reading.stress);
        }
        if let Some(url) = url::Url::parse(&client.url)
            .ok()
            .filter(|url| client.ipv4.is_none() && tailnet_origin(url))
        {
            let epoch = self.epoch;
            let events = self.event_tx.clone();
            tokio::spawn(async move {
                if let Some(ipv4) = discovery::address_for(&url).await {
                    let _ = events.send(Event::RelayAddressFound(epoch, ipv4));
                }
            });
        }
        let pairing = client.phone_pairing();
        let mut poller = RelayPoller::new(client);
        // A phone connection: also listen for what the iPhone pushes on every wake,
        // so readings keep arriving while its app is in the background.
        #[cfg(target_os = "linux")]
        if let Some((phone, token)) = pairing {
            let events = self.event_tx.clone();
            let epoch = self.epoch;
            poller.push = Some(
                tokio::spawn(async move {
                    let Some(local) = discovery::local_phone_address(phone).await else {
                        return;
                    };
                    relay::push::listen(local, phone, token, move |pushed| {
                        let _ = events.send(match pushed {
                            relay::push::Pushed::Live(live) => {
                                Event::RelayLive(epoch, Ok(Some(live)))
                            }
                            relay::push::Pushed::History(history) => {
                                Event::RelayHistory(epoch, Ok(Some(history)))
                            }
                        });
                    })
                    .await;
                })
                .abort_handle(),
            );
        }
        #[cfg(not(target_os = "linux"))]
        let _ = pairing;
        self.relay = Some(poller);
        self.poll_relay();
    }

    fn dispatch_relay(&mut self, command: Command) -> Result<(), DesktopError> {
        match command {
            Command::Sync => {
                if self.relay.is_none() {
                    self.resume_relay();
                }
                if let Some(relay) = &mut self.relay {
                    relay.paused = false;
                    relay.next_live = Instant::now();
                    relay.next_history = Instant::now();
                    self.poll_relay();
                } else {
                    return Err(DesktopError::State(
                        "Configure the relay before refreshing".into(),
                    ));
                }
            }
            Command::Disconnect => {
                if let Some(relay) = &mut self.relay {
                    relay.paused = true;
                    relay.live_pending = false;
                    relay.history_pending = false;
                }
                self.epoch = self.epoch.wrapping_add(1);
                self.state.phase = Phase::Idle;
                self.state.syncing = false;
                self.state.relay_status = "Relay paused".into();
                self.state.live_status = "Paused".into();
            }
            Command::SetLive(enabled) => {
                self.state.live_enabled = enabled;
                self.preferences.live_enabled = Some(enabled);
                self.store.save_preferences(&self.preferences)?;
                if enabled {
                    if let Some(relay) = &mut self.relay {
                        relay.next_live = Instant::now();
                    }
                    self.poll_relay();
                } else {
                    self.state.live_status = "Paused".into();
                }
            }
            Command::Backup(path) => self.copy_database(path, true)?,
            Command::Export(path) => self.copy_database(path, false)?,
            Command::CheckIntegrity => self.check_integrity()?,
            _ => {
                return Err(DesktopError::State(
                    "This action requires Direct Bluetooth mode".into(),
                ))
            }
        }
        Ok(())
    }

    fn poll_relay(&mut self) {
        let Some(relay) = &mut self.relay else { return };
        if relay.paused {
            return;
        }
        let now = Instant::now();
        let epoch = self.epoch;
        if self.state.live_enabled && !relay.live_pending && relay.next_live <= now {
            relay.live_pending = true;
            let client = relay.client.clone();
            let events = self.event_tx.clone();
            tokio::task::spawn_blocking(move || {
                let _ = events.send(Event::RelayLive(epoch, client.live()));
            });
        }
        if !relay.history_pending && relay.next_history <= now {
            relay.history_pending = true;
            self.state.syncing = true;
            let client = relay.client.clone();
            let events = self.event_tx.clone();
            tokio::task::spawn_blocking(move || {
                let _ = events.send(Event::RelayHistory(epoch, client.history()));
            });
        }
    }

    fn receive_relay_live(&mut self, result: Result<Option<RelayLive>, String>) {
        let Some(relay) = &mut self.relay else { return };
        relay.live_pending = false;
        relay.next_live = Instant::now() + Duration::from_secs(if result.is_err() { 4 } else { 1 });
        if !self.state.live_enabled {
            return;
        }
        match result {
            Ok(Some(live)) => {
                self.state.phase = Phase::Connected;
                self.state.error = relay.history_error.clone();
                self.state.relay_status = "Connected to relay".into();
                let age = now_ms().saturating_sub(live.updated_at_ms.max(0) as u64);
                self.state.live_status = match live.state.as_str() {
                    "streaming" | "live" | "Live" if age <= 8_000 => "Live",
                    "starting" | "waitingForSignal" | "connecting" => "Finding your pulse",
                    "no_signal" | "noSignal" => "Waiting for pulse",
                    _ => "Last reading",
                }
                .into();
                if let Some(bpm) = live.bpm.filter(|value| value.is_finite() && *value > 0.0) {
                    let reading = Reading {
                        unix_ms: live.updated_at_ms,
                        bpm,
                        hrv: live.hrv.filter(|value| value.is_finite()),
                        stress: live.stress.filter(|value| value.is_finite()),
                    };
                    if reading.unix_ms > 0
                        && self
                            .state
                            .history
                            .last()
                            .is_none_or(|last| last.unix_ms < reading.unix_ms)
                    {
                        self.state.bpm = Some(reading.bpm);
                        self.state.hrv = reading.hrv;
                        self.state.stress = reading.stress;
                        if self.state.history.len() == 900 {
                            self.state.history.remove(0);
                        }
                        self.state.history.push(reading);
                        let database = self.store.relay_database(&relay.client.url);
                        if let Err(error) = storage::record(&database, &reading) {
                            self.state.error = Some(error.to_string());
                        }
                    }
                }
            }
            Ok(None) => {
                self.state.phase = Phase::Connected;
                self.state.error = relay.history_error.clone();
                self.state.relay_status = "Waiting for Nora on iPhone".into();
                self.state.live_status = "Waiting for live data".into();
            }
            Err(error) => {
                self.state.phase = Phase::Reconnecting;
                self.state.live_status = "Last reading".into();
                self.state.relay_status = "Reconnecting to relay".into();
                self.state.error = Some(error);
            }
        }
    }

    fn receive_relay_history(&mut self, result: Result<Option<RelayHistory>, String>) {
        let Some(relay) = &mut self.relay else { return };
        relay.history_pending = false;
        self.state.syncing = false;
        relay.next_history =
            Instant::now() + Duration::from_secs(if result.is_err() { 10 } else { 30 });
        match result {
            Ok(Some(history)) if history.summary.is_object() && history.hourly_hr.is_object() => {
                self.state.phase = Phase::Connected;
                self.state.relay_status = "Connected to relay".into();
                relay.history_error = None;
                self.state.error = None;
                let timestamp = u64::try_from(history.updated_at_ms).ok();
                if timestamp == self.state.last_sync_unix_ms
                    && self.state.summary == history.summary
                    && self.state.hourly_hr == history.hourly_hr
                {
                    return;
                }
                self.state.last_sync_unix_ms = timestamp;
                self.state.summary = history.summary;
                self.state.hourly_hr = history.hourly_hr;
                self.state.battery_percent = self
                    .state
                    .summary
                    .pointer("/device/battery_pct")
                    .and_then(Value::as_u64)
                    .and_then(|value| u8::try_from(value).ok());
                self.state.notice = Some("History updated from iPhone".into());
                let payload = serde_json::json!({
                    "summary": self.state.summary,
                    "hourlyHR": self.state.hourly_hr,
                    "updatedAtMs": self.state.last_sync_unix_ms
                });
                if let Err(error) = self.store.save_relay_history(&relay.client.url, &payload) {
                    self.state.error = Some(error.to_string());
                }
            }
            Ok(Some(_)) => {
                let message =
                    "Nora on your iPhone sent history this device couldn't read".to_owned();
                relay.history_error = Some(message.clone());
                self.state.error = Some(message);
            }
            Ok(None) => self.state.notice = Some("Waiting for history from Nora on iPhone".into()),
            Err(error) => {
                relay.history_error = Some(error.clone());
                self.state.error = Some(error);
            }
        }
    }

    fn scan(&mut self) -> Result<(), DesktopError> {
        if self.scan_in_progress || self.connect_in_progress {
            return Err(DesktopError::State(
                "A Bluetooth discovery is already running".into(),
            ));
        }
        self.scan_in_progress = true;
        if self.link.is_none() {
            self.state.phase = Phase::Scanning;
        }
        let tx = self.event_tx.clone();
        tokio::spawn(async move {
            let result = ble::scan("Oura", Duration::from_secs(5))
                .await
                .map(|rings| {
                    rings
                        .into_iter()
                        .map(|ring| Device {
                            id: ring.id,
                            name: ring.name,
                            rssi: ring.rssi,
                        })
                        .collect()
                })
                .map_err(|error| error.to_string());
            let _ = tx.send(Event::Scanned(result));
        });
        Ok(())
    }

    fn connect_selected(&mut self) {
        let Some(id) = self.state.selected_id.clone() else {
            return;
        };
        if self.link.is_some() || self.connect_in_progress {
            return;
        }
        if self.scan_in_progress {
            self.next_retry = Some(Instant::now() + Duration::from_secs(1));
            return;
        }
        self.epoch = self.epoch.wrapping_add(1);
        self.connect_in_progress = true;
        self.state.phase = if self.retry_delay > Duration::from_secs(2) {
            Phase::Reconnecting
        } else {
            Phase::Connecting
        };
        let tx = self.event_tx.clone();
        let epoch = self.epoch;
        let key = self.store.key(&id).ok().flatten();
        tokio::spawn(async move {
            let result = async {
                let transport = Arc::new(
                    BleTransport::connect("Oura", Some(&id), Duration::from_secs(10)).await?,
                );
                let client = OuraClient::new(SharedTransport(transport.clone()));
                let (battery, serial) = tokio::time::timeout(Duration::from_secs(5), async {
                    if let Some(key) = key.as_deref().and_then(decode_key) {
                        if client.authenticate(&key).await.is_err() {
                            return (None, None);
                        }
                    }
                    (
                        client.battery().await.ok().map(|value| value.percent),
                        client.serial().await.ok(),
                    )
                })
                .await
                .unwrap_or_default();
                Ok::<_, oura_link::Error>(ConnectedRing {
                    transport,
                    battery,
                    serial,
                })
            }
            .await
            .map_err(|error| error.to_string());
            let _ = tx.send(Event::Opened(epoch, result));
        });
    }

    async fn detach(&mut self) {
        self.epoch = self.epoch.wrapping_add(1);
        self.next_retry = None;
        self.next_sync = None;
        self.connect_in_progress = false;
        self.pairing = false;
        self.resetting = false;
        self.live_active = false;
        self.live_ready = false;
        self.sync_pending = false;
        self.state.syncing = false;
        self.state.phase = Phase::Idle;
        self.state.live_status = "Paused".into();
        self.state.battery_percent = None;
        self.state.charging = None;
        self.state.rssi = None;
        if let Some(link) = self.link.take() {
            let _ = tokio::time::timeout(Duration::from_secs(3), link.close()).await;
        }
    }

    fn load_selection(&mut self) {
        self.state.serial = self.preferences.serial.clone();
        self.state.last_sync_unix_ms = self.preferences.last_sync;
        self.state.history.clear();
        self.state.bpm = None;
        self.state.hrv = None;
        self.state.stress = None;
        self.state.raw_events = Value::Null;
        self.state.summary = Value::Null;
        self.state.hourly_hr = Value::Null;
        let Some(id) = self.state.selected_id.as_deref() else {
            self.state.paired = false;
            return;
        };
        self.state.paired = match self.store.key(id) {
            Ok(value) => value.is_some(),
            Err(error) => {
                self.state.error = Some(error.to_string());
                false
            }
        };
        let database = self.store.database(id);
        self.state.history = storage::history(&database).unwrap_or_default();
        self.state.bpm = self.state.history.last().map(|reading| reading.bpm);
        self.state.hrv = self.state.history.last().and_then(|reading| reading.hrv);
        self.state.stress = self.state.history.last().and_then(|reading| reading.stress);
        self.load_summary();
    }

    fn load_summary(&self) {
        let Some(id) = self.state.selected_id.as_deref() else {
            return;
        };
        let tx = self.event_tx.clone();
        let epoch = self.epoch;
        let database = self.store.database(id);
        tokio::task::spawn_blocking(move || {
            let (summary, hourly) = storage::summaries(&database);
            let _ = tx.send(Event::Summary(epoch, summary, hourly));
        });
    }

    fn key(&self) -> Result<String, DesktopError> {
        let id = self
            .state
            .selected_id
            .as_deref()
            .ok_or_else(|| DesktopError::State("Choose a ring first".into()))?;
        self.store.key(id)?.ok_or_else(|| {
            DesktopError::State("Enter the ring key or pair a factory-reset ring".into())
        })
    }

    fn session(&self) -> Result<Arc<RingSession>, DesktopError> {
        self.link
            .as_ref()
            .map(Link::session)
            .ok_or_else(|| DesktopError::State("Connect to the ring first".into()))
    }

    fn database_path(&self) -> Result<String, DesktopError> {
        if let Some(url) = &self.preferences.relay_url {
            return Ok(self
                .store
                .relay_database(url)
                .to_string_lossy()
                .into_owned());
        }
        let id = self
            .state
            .selected_id
            .as_deref()
            .ok_or_else(|| DesktopError::State("Choose a ring first".into()))?;
        Ok(self.store.database(id).to_string_lossy().into_owned())
    }

    fn listener(&self) -> Box<LiveEvents> {
        Box::new(LiveEvents {
            epoch: self.epoch,
            tx: self.event_tx.clone(),
        })
    }

    fn start_live(&mut self) {
        if !self.state.live_enabled
            || self.live_active
            || self.state.syncing
            || self.pairing
            || self.resetting
            || !self.state.paired
        {
            return;
        }
        let (Ok(session), Ok(key)) = (self.session(), self.key()) else {
            return;
        };
        self.live_active = true;
        self.live_ready = false;
        self.state.live_status = "Starting live".into();
        let listener = self.listener();
        let epoch = self.epoch;
        let tx = self.event_tx.clone();
        let baseline = LiveBaseline {
            resting_hr: self
                .state
                .summary
                .pointer("/vitals/rhr/baseline")
                .and_then(Value::as_f64)
                .unwrap_or(60.0),
            rmssd_ms: self
                .state
                .summary
                .pointer("/vitals/hrv/baseline")
                .and_then(Value::as_f64)
                .unwrap_or(45.0),
        };
        tokio::spawn(async move {
            let failure = match session.live(key, baseline, false, listener).await {
                Err(SyncError::Interrupted { .. }) | Ok(_) => None,
                Err(error) => Some(error.to_string()),
            };
            let _ = tx.send(Event::LiveEnded(epoch, failure));
        });
    }

    fn start_pending_sync(&mut self) {
        if !self.sync_pending
            || self.state.syncing
            || self.pairing
            || self.resetting
            || (self.live_active && !self.live_ready)
        {
            return;
        }
        let (Ok(session), Ok(database), Ok(key)) =
            (self.session(), self.database_path(), self.key())
        else {
            return;
        };
        self.sync_pending = false;
        self.next_sync = Some(Instant::now() + Duration::from_secs(300));
        self.state.syncing = true;
        self.state.events_synced = 0;
        let listener = self.listener();
        let epoch = self.epoch;
        let tx = self.event_tx.clone();
        tokio::spawn(async move {
            let result = session
                .sync(database, key, listener)
                .await
                .map_err(|error| error.to_string());
            let _ = tx.send(Event::Synced(epoch, result));
        });
    }

    fn pair(&mut self, key: Option<String>) -> Result<(), DesktopError> {
        if self.live_active || self.state.syncing || self.pairing || self.resetting {
            return Err(DesktopError::State(
                "Pause the live session before changing the ring key".into(),
            ));
        }
        let session = self.session()?;
        let database = self.database_path()?;
        let key = key.map(|value| {
            value
                .chars()
                .filter(|ch| !ch.is_ascii_whitespace())
                .collect::<String>()
        });
        if key.as_deref().is_some_and(|key| decode_key(key).is_none()) {
            return Err(DesktopError::State(
                "Use a 32-character hexadecimal key".into(),
            ));
        }
        if self.state.paired && key.is_none() {
            return Err(DesktopError::State("This ring is already paired".into()));
        }
        self.pairing = true;
        self.state.notice = Some("Checking ring pairing".into());
        let epoch = self.epoch;
        let tx = self.event_tx.clone();
        let listener = self.listener();
        tokio::spawn(async move {
            let result = if let Some(key) = key {
                session
                    .sync(database, key.clone(), listener)
                    .await
                    .map(|report| PairReport {
                        serial: report.serial,
                        key_hex: key,
                        minted: false,
                    })
            } else {
                session.pair(None).await
            }
            .map_err(|error| error.to_string());
            let _ = tx.send(Event::Paired(epoch, result));
        });
        Ok(())
    }

    fn reset(&mut self, confirm_serial: String) -> Result<(), DesktopError> {
        if self.live_active || self.state.syncing || self.pairing || self.resetting {
            return Err(DesktopError::State(
                "Pause live and wait for sync to finish before resetting".into(),
            ));
        }
        let session = self.session()?;
        let key = self.key()?;
        if self.state.serial.as_deref() != Some(confirm_serial.trim())
            || confirm_serial.trim().is_empty()
        {
            return Err(DesktopError::State(
                "Type the connected ring’s full serial to confirm the reset".into(),
            ));
        }
        self.resetting = true;
        let epoch = self.epoch;
        let tx = self.event_tx.clone();
        tokio::spawn(async move {
            let result = session
                .factory_reset(key, confirm_serial.trim().to_owned())
                .await
                .map_err(|error| error.to_string());
            let _ = tx.send(Event::Reset(epoch, result));
        });
        Ok(())
    }

    fn locate(&mut self) -> Result<(), DesktopError> {
        let Some(id) = self.state.selected_id.clone() else {
            return Err(DesktopError::State("Choose a ring to locate".into()));
        };
        let epoch = self.epoch;
        let tx = self.event_tx.clone();
        tokio::spawn(async move {
            let result = async {
                let manager = Manager::new().await.map_err(|error| error.to_string())?;
                for adapter in manager
                    .adapters()
                    .await
                    .map_err(|error| error.to_string())?
                {
                    for peripheral in adapter
                        .peripherals()
                        .await
                        .map_err(|error| error.to_string())?
                    {
                        if peripheral.id().to_string() == id {
                            if let Some(value) = peripheral
                                .properties()
                                .await
                                .map_err(|error| error.to_string())?
                                .and_then(|p| p.rssi)
                            {
                                return Ok(value);
                            }
                        }
                    }
                }
                Err("No Bluetooth signal reading is available yet".into())
            }
            .await;
            let _ = tx.send(Event::Located(epoch, result));
        });
        Ok(())
    }

    fn check_integrity(&self) -> Result<(), DesktopError> {
        let path = self.database_path()?;
        let tx = self.event_tx.clone();
        tokio::task::spawn_blocking(move || {
            let result = nora_core::database_integrity(path)
                .map(|status| format!("Database integrity: {status}"))
                .map_err(|error| error.to_string());
            let _ = tx.send(Event::Stored(result));
        });
        Ok(())
    }

    fn copy_database(&mut self, destination: PathBuf, backup: bool) -> Result<(), DesktopError> {
        if destination.exists() {
            return Err(DesktopError::State("Choose a new file for the copy".into()));
        }
        let source = self.database_path()?;
        let tx = self.event_tx.clone();
        tokio::task::spawn_blocking(move || {
            let result = storage::copy_database(source, &destination, backup)
                .map(|_| format!("Saved {}", destination.display()))
                .map_err(|error| error.to_string());
            let _ = tx.send(Event::Stored(result));
        });
        Ok(())
    }

    fn receive_result<T>(&mut self, result: Result<T, String>) -> Option<T> {
        match result {
            Ok(value) => Some(value),
            Err(error) => {
                self.state.error = Some(error);
                None
            }
        }
    }

    fn retry(&mut self) {
        if self.preferences.autoconnect {
            self.state.phase = Phase::Reconnecting;
            self.next_retry = Some(Instant::now() + self.retry_delay);
            self.retry_delay = (self.retry_delay * 2).min(Duration::from_secs(30));
        } else {
            self.state.phase = Phase::Idle;
        }
    }

    async fn receive(&mut self, event: Event) {
        match event {
            Event::Scanned(result) => {
                self.scan_in_progress = false;
                if self.preferences.relay_url.is_some() {
                    return;
                }
                if self.state.phase == Phase::Scanning {
                    self.state.phase = Phase::Idle;
                }
                if let Some(devices) = self.receive_result(result) {
                    self.state.devices = devices;
                    if self.state.devices.is_empty() {
                        self.state.notice = Some("No rings found nearby".into());
                    }
                }
            }
            Event::Opened(epoch, Ok(ring)) if epoch != self.epoch => {
                tokio::spawn(async move {
                    let _ = ring.transport.disconnect().await;
                });
            }
            Event::Opened(epoch, result) if epoch == self.epoch => {
                self.connect_in_progress = false;
                if let Some(ring) = self.receive_result(result) {
                    self.state.phase = Phase::Connected;
                    self.state.error = None;
                    self.retry_delay = Duration::from_secs(2);
                    self.state.battery_percent = ring.battery;
                    self.state.serial = ring.serial.or_else(|| self.preferences.serial.clone());
                    self.link = Some(Link::open(ring.transport, epoch, self.event_tx.clone()));
                    self.load_summary();
                    self.start_live();
                    self.sync_pending = self.state.paired;
                    self.start_pending_sync();
                } else {
                    self.retry();
                }
            }
            Event::Lost(epoch, error) if epoch == self.epoch => {
                self.detach().await;
                self.state.error = Some(error);
                self.retry();
            }
            Event::LiveState(epoch, state) if epoch == self.epoch && self.live_active => {
                match state.as_str() {
                    "ready" => {
                        self.live_ready = true;
                        self.start_pending_sync();
                    }
                    "auth" | "starting" => self.state.live_status = "Finding your pulse".into(),
                    "streaming" => self.state.live_status = "Live".into(),
                    "no_signal" => self.state.live_status = "Waiting for pulse".into(),
                    "stopped" => self.state.live_status = "Paused".into(),
                    _ => {}
                }
            }
            Event::Beat(epoch, reading) if epoch == self.epoch && self.live_active => {
                self.state.bpm = Some(reading.bpm);
                self.state.hrv = reading.hrv;
                self.state.stress = reading.stress;
                if self.state.history.len() == 900 {
                    self.state.history.remove(0);
                }
                self.state.history.push(reading);
                if let Some(id) = self.state.selected_id.as_deref() {
                    if let Err(error) = storage::record(&self.store.database(id), &reading) {
                        self.state.error = Some(error.to_string());
                    }
                }
            }
            Event::LiveEnded(epoch, error) if epoch == self.epoch => {
                self.live_active = false;
                self.live_ready = false;
                self.state.live_status = "Paused".into();
                if self.state.live_enabled && !self.state.syncing {
                    self.detach().await;
                    self.state.error = error;
                    self.retry();
                } else if !self.state.syncing {
                    if let Some(link) = &self.link {
                        link.renew_session();
                    }
                    self.start_pending_sync();
                }
            }
            Event::Progress(epoch, stage, count) if epoch == self.epoch => {
                self.state.events_synced = count;
                self.state.notice = Some(stage);
            }
            Event::Synced(epoch, result) if epoch == self.epoch => {
                self.state.syncing = false;
                if let Some(report) = self.receive_result(result) {
                    self.preferences.last_sync = Some(now_ms());
                    self.preferences.serial = Some(report.serial.clone());
                    self.state.serial = Some(report.serial);
                    self.state.events_synced = report.events_synced;
                    self.state.last_sync_unix_ms = self.preferences.last_sync;
                    self.state.notice = Some("History synced".into());
                    if let Err(error) = self.store.save_preferences(&self.preferences) {
                        self.state.error = Some(error.to_string());
                    }
                    self.load_summary();
                }
                if !self.state.live_enabled && self.live_active {
                    if let Some(link) = &self.link {
                        link.session().cancel("Live paused".into());
                    }
                } else {
                    if !self.live_active {
                        self.start_live();
                    }
                    self.start_pending_sync();
                }
            }
            Event::Paired(epoch, result) if epoch == self.epoch => {
                self.pairing = false;
                if let Some(report) = self.receive_result(result) {
                    if let Some(id) = self.state.selected_id.as_deref() {
                        if let Err(error) = self.store.save_key(id, &report.key_hex) {
                            self.state.error = Some(error.to_string());
                            return;
                        }
                    }
                    self.preferences.serial = Some(report.serial.clone());
                    self.state.serial = Some(report.serial);
                    self.state.paired = true;
                    self.state.notice = Some("Ring paired".into());
                    if let Err(error) = self.store.save_preferences(&self.preferences) {
                        self.state.error = Some(error.to_string());
                    }
                    self.start_live();
                    self.sync_pending = true;
                    self.start_pending_sync();
                }
            }
            Event::Reset(epoch, result) if epoch == self.epoch => {
                self.resetting = false;
                if self.receive_result(result).is_some() {
                    if let Some(id) = self.state.selected_id.as_deref() {
                        if let Err(error) = self.store.clear_key(id) {
                            self.state.error = Some(error.to_string());
                        }
                    }
                    self.preferences.autoconnect = false;
                    self.preferences.serial = None;
                    self.preferences.last_sync = None;
                    self.state.paired = false;
                    self.state.serial = None;
                    if let Err(error) = self.store.save_preferences(&self.preferences) {
                        self.state.error = Some(error.to_string());
                    }
                    self.detach().await;
                    self.state.notice =
                        Some("Ring reset. Previously synced history was kept.".into());
                }
            }
            Event::Located(epoch, result) if epoch == self.epoch => {
                if let Some(rssi) = self.receive_result(result) {
                    self.state.rssi = Some(rssi);
                }
            }
            Event::Summary(epoch, summary, hourly) if epoch == self.epoch => {
                self.state.battery_percent = summary
                    .pointer("/device/battery_pct")
                    .and_then(Value::as_u64)
                    .and_then(|value| u8::try_from(value).ok())
                    .or(self.state.battery_percent);
                self.state.summary = summary;
                self.state.hourly_hr = hourly;
            }
            Event::Stored(result) => {
                if let Some(notice) = self.receive_result(result) {
                    self.state.notice = Some(notice);
                }
            }
            Event::Events(epoch, events) if epoch == self.epoch => self.state.raw_events = events,
            Event::RelayLive(epoch, result) if epoch == self.epoch => {
                self.receive_relay_live(result)
            }
            Event::RelayHistory(epoch, result) if epoch == self.epoch => {
                self.receive_relay_history(result)
            }
            Event::RelayDiscovered(id, result) if id == self.discovery_id => {
                self.receive_discovered_relays(result).await
            }
            Event::RelayAddressFound(epoch, ipv4) if epoch == self.epoch => {
                if let Err(error) = self.set_relay_address(ipv4).await {
                    self.state.error = Some(error.to_string());
                }
            }
            _ => {}
        }
    }
}

fn decode_key(key: &str) -> Option<[u8; 16]> {
    hex::decode(key).ok()?.try_into().ok()
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or_default()
}
