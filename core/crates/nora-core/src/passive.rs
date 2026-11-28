//! Passive background heart rate and the rest watchdog.
//!
//! * [`RingSession::passive`] — for the app in the background with the BLE link
//!   still open. It never changes the ring's daytime-HR **mode** (so the ring's own
//!   AUTOMATIC schedule and its night recording are untouched); it only adds the
//!   `LATEST` bit to the daytime-HR **subscription** so the ring pushes each
//!   reading it takes on its own, and forwards those to the app until
//!   [`RingSession::stop_passive`] / [`RingSession::cancel`]. Teardown restores the
//!   original subscription.
//! * [`RingSession::ensure_rested`] — the cheap "lost night" watchdog the app calls
//!   whenever live is not intended (every sync runs it too).
//!
//! What the protocol notes say about subscriptions: nothing beyond the names.
//! `SubscriptionMode` (`OFF`/`STATE`/`LATEST`/`FEATURE_DATA`, a bitmask, from the
//! official app's enum) is set with `SetFeatureSubscription` (`2f 03 26 <cap>
//! <mode>`, reply ext `0x27`); indications arrive as ext `0x28` (`IND1`) frames
//! `[cap, status, state, timeSince, IBI]`. Upstream (oura-link, protocol.rs, the
//! open_health port) only ever uses `LATEST` together with `CONNECTED_LIVE`, so
//! whether `LATEST` in `AUTOMATIC` pushes the ring's periodic daytime samples is
//! **unverified on hardware**: the naming suggests it does ("latest value"
//! indications whenever the feature produces one), and `STATE` suggests
//! state-change indications. This module therefore surfaces every `IND1` frame,
//! beat or not, as a [`PassiveReading`] with its raw status/state bytes, and any
//! unsolicited daytime-HR feature-status frame as an `on_state` tag, so the app's
//! trace shows exactly what the ring sends.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use oura_link::client::daytime_hr_indications;
use oura_link::transport::Transport;
use oura_link::OuraClient;
use oura_protocol::protocol::{feature, subscription_mode, Packet};

use crate::{
    check_features, parse_key, FfiTransport, LiveRunning, RestStore, RingFeatureStatus,
    RingSession, SyncError, SYNC_CHECKED_FEATURES,
};

/// One daytime-HR indication the ring pushed on its own.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PassiveReading {
    /// Phone wall-clock receive time, unix milliseconds.
    pub unix_ms: f64,
    /// Present when the indication carries a VALID, plausible inter-beat interval.
    pub bpm: Option<u16>,
    pub ibi_ms: Option<u16>,
    /// Raw indication header bytes (meaning undocumented upstream).
    pub ring_status: u8,
    pub ring_state: u8,
    /// Raw "time since" field (unit undocumented upstream).
    pub time_since: u16,
}

/// Swift implements this to receive passive readings. Called from a Rust worker.
#[uniffi::export(callback_interface)]
pub trait PassiveListener: Send + Sync {
    fn on_reading(&self, reading: PassiveReading);
    /// Machine tags: "auth", "starting", "passive", "stopped",
    /// `feature_status:2:<mode>:<subscription>` (unsolicited status frames),
    /// `feature_rested:…` (a leftover live mode was undone first).
    fn on_state(&self, state: String);
}

/// Whether a [`RingSession::stop_passive`] arrived since the last `passive` call
/// consumed one (`seen`); marks `current` as seen either way.
fn stop_requested_before_start(seen: &AtomicU64, current: u64) -> bool {
    seen.swap(current, Ordering::SeqCst) != current
}

/// Marks every stop requested so far as consumed when a `passive` call returns, so
/// only stops that arrive *between* calls carry over to the next one.
struct StopSeen<'a>(&'a RingSession);

impl Drop for StopSeen<'_> {
    fn drop(&mut self) {
        let current = *self.0.passive_stop.borrow();
        self.0.passive_stop_seen.store(current, Ordering::SeqCst);
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PassiveSummary {
    pub readings: u32,
    pub beats: u32,
    /// Daytime-HR mode while passive ran (never changed by passive).
    pub mode: u8,
    /// Subscription before passive; restored at teardown when it was changed.
    pub original_subscription: u8,
    pub subscription_changed: bool,
}

/// The subscription passive asks for, or `None` when `original` already has
/// `LATEST`. Keeps whatever other bits the ring had (e.g. the official app's
/// `STATE`).
pub(crate) fn passive_subscription(original: u8) -> Option<u8> {
    (original & subscription_mode::LATEST == 0).then_some(original | subscription_mode::LATEST)
}

/// An unsolicited daytime-HR feature-status frame inside a notification.
fn status_tags(frame: &[u8]) -> impl Iterator<Item = String> {
    Packet::parse_many(frame).into_iter().filter_map(|packet| {
        (packet.ext_tag() == Some(0x21)
            && packet.payload.len() >= 6
            && packet.payload[1] == feature::DAYTIME_HR)
            .then(|| format!("feature_status:2:{}:{}", packet.payload[2], packet.payload[5]))
    })
}

fn reading(indication: oura_link::client::DaytimeHrIndication) -> PassiveReading {
    PassiveReading {
        unix_ms: crate::live::now_ms(),
        bpm: indication.sample.map(|s| s.bpm),
        ibi_ms: indication.sample.map(|s| s.ibi_ms),
        ring_status: indication.status,
        ring_state: indication.state,
        time_since: indication.time_since,
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl RingSession {
    /// Forward the ring's own daytime heart-rate readings without changing its
    /// measurement mode, until [`RingSession::stop_passive`] or
    /// [`RingSession::cancel`]. See the module docs. `db_path` (the ring DB the
    /// app syncs into) persists a "passive owns the subscription" marker and the
    /// ring's rest state, so a crash mid-passive is undone by the next sync /
    /// [`RingSession::ensure_rested`]; pass `None` to keep both in memory only.
    ///
    /// Fails if a `live` or another `passive` call is running on this session.
    pub async fn passive(
        &self,
        key_hex: String,
        db_path: Option<String>,
        listener: Box<dyn PassiveListener>,
    ) -> Result<PassiveSummary, SyncError> {
        let key = parse_key(&key_hex)
            .ok_or_else(|| SyncError::Failed("auth key must be 32 hex chars".into()))?;
        let client = OuraClient::new(FfiTransport {
            tx: self.tx.clone(),
            writer: self.writer.clone(),
        });
        let mut stop = self.stop.subscribe();
        let mut passive_stop = self.passive_stop.subscribe();
        if let Some(reason) = stop.borrow().clone() {
            return Err(SyncError::Interrupted { reason });
        }
        if self.live_running.load(Ordering::SeqCst) || self.passive_running.load(Ordering::SeqCst) {
            return Err(SyncError::Failed("live or passive is already running".into()));
        }
        // A stop requested before this call subscribed (e.g. the app asked for live
        // while passive was still being started) would otherwise be lost: honour it.
        let _seen = StopSeen(self);
        if stop_requested_before_start(&self.passive_stop_seen, *passive_stop.borrow_and_update()) {
            listener.on_state("stopped".into());
            return Err(SyncError::Interrupted { reason: "passive stopped before start".into() });
        }

        let (drain, mut commands) = tokio::select! {
            biased;
            _ = stop.changed() => return Err(SyncError::Interrupted { reason: "cancelled before passive setup".into() }),
            _ = passive_stop.changed() => return Err(SyncError::Interrupted { reason: "passive stopped".into() }),
            locks = async {
                let drain = self.drain.lock().await;
                (drain, self.commands.lock().await)
            } => locks,
        };
        listener.on_state("auth".into());
        let transport = client.transport();
        let mut rx = transport.subscribe();
        // Original subscription, set just before Nora writes a new one.
        let pending_restore = std::sync::Mutex::new(None::<u8>);
        let setup = async {
            commands
                .authenticate(&client, &key)
                .await
                .map_err(|e| SyncError::Failed(e.to_string()))?;
            listener.on_state("starting".into());
            let serial = match &db_path {
                Some(_) => Some(client.serial().await.map_err(|e| SyncError::Failed(e.to_string()))?),
                None => None,
            };
            let store = db_path
                .as_deref()
                .zip(serial.as_deref())
                .map(|(db_path, serial)| RestStore { db_path, serial });
            let read = || async {
                client
                    .feature_status(feature::DAYTIME_HR)
                    .await
                    .map_err(|e| SyncError::Failed(e.to_string()))
                    .and_then(|status| {
                        crate::live::valid_hr_status(&status)
                            .then_some(status)
                            .ok_or_else(|| SyncError::Failed("unexpected heart rate feature status".into()))
                    })
            };
            let mut status = read().await?;
            // Undo a leftover live mode / crashed passive first, so "original"
            // below is the ring's real rest state.
            if self.apply_rest(&client, &status, store, &|tag| listener.on_state(tag)).await {
                status = read().await?;
            }
            let target = passive_subscription(status.subscription);
            if let Some(target) = target {
                if let Some(store) = store {
                    store.set_passive_marker(true).map_err(SyncError::Failed)?;
                }
                *pending_restore.lock().unwrap_or_else(|e| e.into_inner()) = Some(status.subscription);
                let code = client
                    .set_feature_subscription(feature::DAYTIME_HR, target)
                    .await
                    .map_err(|e| SyncError::Failed(e.to_string()))?;
                if code != 0 {
                    return Err(SyncError::Failed(format!(
                        "ring rejected heart rate subscription ({code:#04x})"
                    )));
                }
            }
            Ok((status, target.is_some(), serial))
        };
        let setup = tokio::select! {
            biased;
            _ = stop.changed() => Err(SyncError::Interrupted { reason: "cancelled during passive setup".into() }),
            result = tokio::time::timeout(Duration::from_secs(10), setup) => {
                result.unwrap_or_else(|_| Err(SyncError::Failed("passive setup timed out".into())))
            }
        };
        let (status, changed, serial) = match setup {
            Ok(setup) => setup,
            Err(error) => {
                // Undo a subscription write that may have landed. With a DB the
                // persisted marker stays, so the watchdog repeats this if the
                // write is lost.
                // Awaited (bounded), so the next session on the link never
                // overlaps this write or receives its reply.
                let original = *pending_restore.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(original) = original {
                    let restored = tokio::time::timeout(
                        crate::live::RESTORE_STEP_TIMEOUT,
                        client.set_feature_subscription(feature::DAYTIME_HR, original),
                    )
                    .await
                    .is_ok_and(|result| result.is_ok_and(|code| code == 0));
                    if !restored {
                        listener.on_state("subscription_restore_pending".into());
                    }
                }
                return Err(error);
            }
        };
        let running = LiveRunning::enter(&self.passive_running);
        drop(commands);
        drop(drain);
        while rx.try_recv().is_ok() {}
        listener.on_state("passive".into());

        let mut summary = PassiveSummary {
            readings: 0,
            beats: 0,
            mode: status.mode,
            original_subscription: status.subscription,
            subscription_changed: changed,
        };
        loop {
            tokio::select! {
                biased;
                _ = stop.changed() => break,
                _ = passive_stop.changed() => break,
                frame = rx.recv() => match frame {
                    Ok(frame) => {
                        for indication in daytime_hr_indications(&frame) {
                            summary.readings += 1;
                            summary.beats += u32::from(indication.sample.is_some());
                            listener.on_reading(reading(indication));
                        }
                        for tag in status_tags(&frame) {
                            listener.on_state(tag);
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
        }

        // Teardown: put the subscription back; clear the marker only once the
        // ring confirmed it, otherwise the next sync / ensure_rested does it.
        let _commands = self.commands.lock().await;
        if changed {
            let restored = tokio::time::timeout(
                crate::live::RESTORE_STEP_TIMEOUT,
                client.set_feature_subscription(feature::DAYTIME_HR, status.subscription),
            )
            .await
            .is_ok_and(|result| result.is_ok_and(|code| code == 0));
            if restored {
                if let (Some(db_path), Some(serial)) = (db_path.as_deref(), serial.as_deref()) {
                    let _ = RestStore { db_path, serial }.set_passive_marker(false);
                }
            } else {
                listener.on_state("subscription_restore_pending".into());
            }
        }
        drop(running);
        listener.on_state("stopped".into());
        Ok(summary)
    }

    /// End a running [`RingSession::passive`] call (its teardown still restores the
    /// subscription) without cancelling the session, so `live` or `sync` can follow
    /// on the same link. A stop requested while no passive call is running is kept
    /// and makes the next `passive` call on this session return `Interrupted` at
    /// once (before touching the ring), so a stop that races passive start-up is
    /// never lost.
    pub fn stop_passive(&self) {
        self.passive_stop.send_modify(|generation| *generation = generation.wrapping_add(1));
    }

    /// The "lost night" watchdog, for whenever live is not intended (app start,
    /// background refresh, leaving the live screen). Authenticates, reads RESTING_HR,
    /// SPO2, DAYTIME_HR and EXERCISE_HR, switches OFF resting HR / SpO2 to
    /// AUTOMATIC, and — unless a `live`/`passive` call is running on this session
    /// — puts a leftover CONNECTED_LIVE daytime HR or a crashed passive
    /// subscription back to the ring's recorded rest state (default AUTOMATIC +
    /// subscription OFF). Every sync runs the same check. `db_path` persists the
    /// rest state (`store_meta`), as in `sync`.
    pub async fn ensure_rested(
        &self,
        key_hex: String,
        db_path: Option<String>,
    ) -> Result<Vec<RingFeatureStatus>, SyncError> {
        let key = parse_key(&key_hex)
            .ok_or_else(|| SyncError::Failed("auth key must be 32 hex chars".into()))?;
        let client = OuraClient::new(FfiTransport {
            tx: self.tx.clone(),
            writer: self.writer.clone(),
        });
        let mut stop = self.stop.subscribe();
        if let Some(reason) = stop.borrow().clone() {
            return Err(SyncError::Interrupted { reason });
        }
        let work = async {
            let _drain = self.drain.lock().await;
            let mut commands = self.commands.lock().await;
            commands
                .authenticate(&client, &key)
                .await
                .map_err(|e| SyncError::Failed(e.to_string()))?;
            let serial = match &db_path {
                Some(_) => Some(client.serial().await.map_err(|e| SyncError::Failed(e.to_string()))?),
                None => None,
            };
            let store = db_path
                .as_deref()
                .zip(serial.as_deref())
                .map(|(db_path, serial)| RestStore { db_path, serial });
            Ok(check_features(self, &client, &SYNC_CHECKED_FEATURES, store, &|_| {}).await)
        };
        tokio::select! {
            biased;
            _ = stop.changed() => Err(SyncError::Interrupted {
                reason: stop.borrow().clone().unwrap_or_else(|| "cancelled".into()) }),
            result = work => result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn passive_adds_latest_and_keeps_other_bits() {
        use subscription_mode::*;
        assert_eq!(passive_subscription(OFF), Some(LATEST));
        assert_eq!(passive_subscription(STATE), Some(STATE | LATEST));
        assert_eq!(passive_subscription(LATEST), None);
        assert_eq!(passive_subscription(STATE | LATEST | FEATURE_DATA), None);
    }

    #[test]
    fn surfaces_unsolicited_daytime_hr_status_frames() {
        let frame = [0x2f, 0x06, 0x21, 0x02, 0x01, 0x00, 0x00, 0x02, 0x2f, 0x06, 0x21, 0x08, 0x01, 0, 0, 0];
        assert_eq!(status_tags(&frame).collect::<Vec<_>>(), ["feature_status:2:1:2"]);
    }

    #[tokio::test]
    async fn passive_subscribes_without_touching_mode_and_restores_on_stop() {
        use std::sync::{Arc, Mutex};
        // Ring in AUTOMATIC with subscription STATE (as the official app may leave it).
        struct Ring {
            session: Mutex<Option<Arc<RingSession>>>,
            subscription: Mutex<u8>,
            writes: Mutex<Vec<Vec<u8>>>,
        }
        impl crate::BleWriter for Ring {
            fn write(&self, data: Vec<u8>) {
                self.writes.lock().unwrap().push(data.clone());
                let session = self.session.lock().unwrap().clone().unwrap();
                match (data.first(), data.get(2)) {
                    (Some(0x2f), Some(0x20)) => {
                        let sub = *self.subscription.lock().unwrap();
                        session.push_frame(vec![0x2f, 0x06, 0x21, 0x02, 0x01, 0, 0, sub]);
                    }
                    (Some(0x2f), Some(0x26)) => {
                        *self.subscription.lock().unwrap() = data[4];
                        session.push_frame(vec![0x2f, 0x03, 0x27, 0x02, 0x00]);
                    }
                    _ => {}
                }
            }
        }
        struct Listener {
            session: Arc<RingSession>,
            readings: Mutex<Vec<PassiveReading>>,
        }
        impl PassiveListener for Listener {
            fn on_reading(&self, reading: PassiveReading) {
                let mut readings = self.readings.lock().unwrap();
                readings.push(reading);
                if readings.len() == 2 {
                    self.session.stop_passive();
                }
            }
            fn on_state(&self, state: String) {
                if state == "passive" {
                    // One valid 60 bpm beat, then a beat-less indication.
                    self.session.push_frame(vec![0x2f, 0x08, 0x28, 0x02, 0x01, 0x03, 0x05, 0x00, 0xe8, 0x13]);
                    self.session.push_frame(vec![0x2f, 0x08, 0x28, 0x02, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00]);
                }
            }
        }
        let ring = Arc::new(Ring {
            session: Mutex::new(None),
            subscription: Mutex::new(subscription_mode::STATE),
            writes: Mutex::new(Vec::new()),
        });
        struct Shared(Arc<Ring>);
        impl crate::BleWriter for Shared {
            fn write(&self, data: Vec<u8>) {
                self.0.write(data)
            }
        }
        let session = RingSession::new(Box::new(Shared(ring.clone())));
        *ring.session.lock().unwrap() = Some(session.clone());
        let key = "0123456789abcdef0123456789abcdef";
        session.commands.lock().await.authenticated_key = crate::parse_key(key);
        let listener = Box::new(Listener { session: session.clone(), readings: Mutex::new(Vec::new()) });
        let summary = tokio::time::timeout(
            Duration::from_secs(5),
            session.passive(key.into(), None, listener),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(
            summary,
            PassiveSummary {
                readings: 2,
                beats: 1,
                mode: 1,
                original_subscription: subscription_mode::STATE,
                subscription_changed: true
            }
        );
        let writes = ring.writes.lock().unwrap().clone();
        assert!(writes.iter().all(|w| w.get(2) != Some(&0x22)), "mode must never be written: {writes:x?}");
        let subscriptions: Vec<u8> = writes.iter().filter(|w| w.get(2) == Some(&0x26)).map(|w| w[4]).collect();
        assert_eq!(subscriptions, [subscription_mode::STATE | subscription_mode::LATEST, subscription_mode::STATE]);
        assert_eq!(*ring.subscription.lock().unwrap(), subscription_mode::STATE);
        assert!(!session.passive_running.load(Ordering::SeqCst));
        assert_eq!(
            *session.rest.lock().unwrap(),
            Some(crate::RestState { mode: 1, subscription: subscription_mode::STATE })
        );
    }

    #[tokio::test]
    async fn passive_refuses_while_live_runs_and_stop_passive_is_harmless() {
        struct Silent;
        impl crate::BleWriter for Silent {
            fn write(&self, _: Vec<u8>) {}
        }
        struct Ignore;
        impl PassiveListener for Ignore {
            fn on_reading(&self, _: PassiveReading) {}
            fn on_state(&self, _: String) {}
        }
        let session = RingSession::new(Box::new(Silent));
        session.stop_passive();
        let _live = LiveRunning::enter(&session.live_running);
        let result = session
            .passive("0123456789abcdef0123456789abcdef".into(), None, Box::new(Ignore))
            .await;
        assert!(matches!(result, Err(SyncError::Failed(_))));
    }

    #[test]
    fn a_stop_counts_once_and_only_when_new() {
        let seen = AtomicU64::new(0);
        assert!(!stop_requested_before_start(&seen, 0));
        assert!(stop_requested_before_start(&seen, 1));
        assert!(!stop_requested_before_start(&seen, 1));
    }

    #[tokio::test]
    async fn a_stop_requested_before_passive_starts_is_honoured_once() {
        use std::sync::{Arc, Mutex};
        struct Recording(Arc<Mutex<Vec<Vec<u8>>>>);
        impl crate::BleWriter for Recording {
            fn write(&self, data: Vec<u8>) {
                self.0.lock().unwrap().push(data);
            }
        }
        struct Ignore;
        impl PassiveListener for Ignore {
            fn on_reading(&self, _: PassiveReading) {}
            fn on_state(&self, _: String) {}
        }
        let writes = Arc::new(Mutex::new(Vec::new()));
        let session = RingSession::new(Box::new(Recording(writes.clone())));
        let key = "0123456789abcdef0123456789abcdef";
        session.commands.lock().await.authenticated_key = crate::parse_key(key);
        // The app asked for live while passive was still being started.
        session.stop_passive();
        let result = session.passive(key.into(), None, Box::new(Ignore)).await;
        assert!(
            matches!(&result, Err(SyncError::Interrupted { reason }) if reason == "passive stopped before start"),
            "{result:?}"
        );
        assert!(writes.lock().unwrap().is_empty(), "nothing may be written to the ring");
        // That stop is consumed: the next call really starts (and here fails on
        // the silent ring instead of being interrupted).
        let result = tokio::time::timeout(
            Duration::from_secs(12),
            session.passive(key.into(), None, Box::new(Ignore)),
        )
        .await
        .unwrap();
        assert!(matches!(result, Err(SyncError::Failed(_))), "{result:?}");
        assert!(!writes.lock().unwrap().is_empty());
    }
}
