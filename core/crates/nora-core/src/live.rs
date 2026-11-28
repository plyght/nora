//! Live streaming: beat-by-beat heart rate, rolling HRV, a live stress index and
//! optional motion, while the app is connected to the ring.
//!
//! The ring's history drain gives us everything *eventually*; this module is what
//! makes Nora feel live. Two parts:
//!
//! * [`LiveMetrics`] — a pure, deterministic processor. Feed it inter-beat
//!   intervals, it rejects artifacts and emits a [`LiveBeat`] with rolling RMSSD,
//!   a smoothed BPM and a 0–100 stress index relative to the user's baselines.
//!   Pure so it is unit-tested here and reused by the demo data generator.
//! * [`RingSession::live`] — authenticates, switches daytime HR to
//!   `CONNECTED_LIVE`, streams until [`RingSession::cancel`], and on the way out
//!   restores exactly the mode and subscription the ring had before (only what Nora
//!   changed), so the user's own ring configuration survives a live session.

use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;

use oura_link::client::{live_hr_notifications, parse_acm_frame};
use oura_link::transport::Transport;
use oura_link::OuraClient;
use oura_protocol::protocol::{self, feature, feature_mode, subscription_mode};

use crate::{parse_key, FfiTransport, RingSession, SyncError};

/// One accepted beat, with everything the live screen renders.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LiveBeat {
    /// Phone wall-clock time of the beat, unix milliseconds.
    pub unix_ms: f64,
    /// Instantaneous rate from this beat's interval.
    pub bpm: u16,
    /// This beat's inter-beat interval (ms).
    pub ibi_ms: u16,
    /// Exponentially smoothed BPM — what the big number shows (no jitter).
    pub smoothed_bpm: f64,
    /// RMSSD over the rolling window (ms); `None` until enough clean beats.
    pub rmssd_ms: Option<f64>,
    /// 0 (calm) … 100 (high load); `None` until RMSSD is available.
    pub stress: Option<f64>,
    /// Beats accepted so far this session.
    pub beats: u32,
    /// Beats rejected as artifacts so far this session.
    pub rejected: u32,
}

/// Live accelerometer reading (raw ring units) and its magnitude.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LiveMotion {
    pub unix_ms: f64,
    pub x: i16,
    pub y: i16,
    pub z: i16,
    pub magnitude: f64,
}

/// Baselines the stress index is measured against. Zero/negative values fall back
/// to population defaults.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct LiveBaseline {
    pub resting_hr: f64,
    pub rmssd_ms: f64,
}

/// What a finished live session observed.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LiveSummary {
    pub beats: u32,
    pub rejected: u32,
    pub duration_s: f64,
    pub mean_bpm: Option<f64>,
    pub min_bpm: Option<u16>,
    pub max_bpm: Option<u16>,
    pub rmssd_ms: Option<f64>,
}

/// Swift implements this to receive the live stream. Called from a Rust worker
/// thread; the Swift side hops to the main actor.
#[uniffi::export(callback_interface)]
pub trait LiveListener: Send + Sync {
    fn on_beat(&self, beat: LiveBeat);
    fn on_motion(&self, motion: LiveMotion);
    /// Short machine tags: "auth", "starting", "streaming", "no_signal", "stopped".
    fn on_state(&self, state: String);
}

const WINDOW: usize = 32; // beats in the rolling HRV window
const MIN_RMSSD_BEATS: usize = 12;
const DEFAULT_RESTING_HR: f64 = 60.0;
const DEFAULT_RMSSD: f64 = 45.0;

/// Pure beat processor. See module docs.
#[derive(Debug, uniffi::Object)]
pub struct LiveMetricsHandle {
    inner: std::sync::Mutex<LiveMetrics>,
}

#[uniffi::export]
impl LiveMetricsHandle {
    /// Swift-side access to the same processor (used by demo mode and tests), so
    /// a simulated stream is scored exactly like a real one.
    #[uniffi::constructor]
    pub fn new(baseline: LiveBaseline) -> Arc<Self> {
        Arc::new(Self { inner: std::sync::Mutex::new(LiveMetrics::new(baseline)) })
    }

    pub fn push(&self, unix_ms: f64, ibi_ms: u16) -> Option<LiveBeat> {
        self.inner.lock().unwrap().push(unix_ms, ibi_ms)
    }

    pub fn summary(&self) -> LiveSummary {
        self.inner.lock().unwrap().summary()
    }
}

#[derive(Debug, Clone)]
pub struct LiveMetrics {
    baseline: LiveBaseline,
    window: VecDeque<u16>,
    rebaseline: Option<PulseCandidate>,
    smoothed: Option<f64>,
    beats: u32,
    rejected: u32,
    sum_bpm: f64,
    min_bpm: Option<u16>,
    max_bpm: Option<u16>,
    first_ms: Option<f64>,
    last_ms: Option<f64>,
}

#[derive(Debug, Clone)]
struct PulseCandidate {
    min_ms: u16,
    max_ms: u16,
    last_at_ms: f64,
    count: u8,
}

impl PulseCandidate {
    fn advance(self, unix_ms: f64, ibi_ms: u16) -> Option<Self> {
        let min_ms = self.min_ms.min(ibi_ms);
        let max_ms = self.max_ms.max(ibi_ms);
        let recent = (0.0..=3_000.0).contains(&(unix_ms - self.last_at_ms));
        let coherent = u32::from(max_ms) * 100 <= u32::from(min_ms) * 112;
        (recent && coherent).then_some(Self {
            min_ms,
            max_ms,
            last_at_ms: unix_ms,
            count: self.count + 1,
        })
    }
}

impl LiveMetrics {
    pub fn new(baseline: LiveBaseline) -> Self {
        let baseline = LiveBaseline {
            resting_hr: if baseline.resting_hr > 20.0 { baseline.resting_hr } else { DEFAULT_RESTING_HR },
            rmssd_ms: if baseline.rmssd_ms > 1.0 { baseline.rmssd_ms } else { DEFAULT_RMSSD },
        };
        Self {
            baseline,
            window: VecDeque::with_capacity(WINDOW + 1),
            rebaseline: None,
            smoothed: None,
            beats: 0,
            rejected: 0,
            sum_bpm: 0.0,
            min_bpm: None,
            max_bpm: None,
            first_ms: None,
            last_ms: None,
        }
    }

    /// Feed one interval. Returns the processed beat, or `None` if rejected.
    pub fn push(&mut self, unix_ms: f64, ibi_ms: u16) -> Option<LiveBeat> {
        // Physiological bounds: 30–200 bpm.
        if !(300..=2000).contains(&ibi_ms) {
            self.rebaseline = None;
            self.rejected += 1;
            return None;
        }
        if self.is_artifact(ibi_ms) {
            let candidate = self
                .rebaseline
                .take()
                .and_then(|candidate| candidate.advance(unix_ms, ibi_ms))
                .unwrap_or(PulseCandidate {
                    min_ms: ibi_ms,
                    max_ms: ibi_ms,
                    last_at_ms: unix_ms,
                    count: 1,
                });
            if candidate.count < 4 {
                self.rebaseline = Some(candidate);
                self.rejected += 1;
                return None;
            }
            self.reset_signal();
        }
        self.rebaseline = None;
        self.window.push_back(ibi_ms);
        if self.window.len() > WINDOW {
            self.window.pop_front();
        }
        let bpm = (60_000.0 / ibi_ms as f64).round() as u16;
        // Light smoothing so the hero number breathes instead of flickering.
        let smoothed = match self.smoothed {
            None => bpm as f64,
            Some(prev) => prev + 0.25 * (bpm as f64 - prev),
        };
        self.smoothed = Some(smoothed);
        self.beats += 1;
        self.sum_bpm += bpm as f64;
        self.min_bpm = Some(self.min_bpm.map_or(bpm, |m| m.min(bpm)));
        self.max_bpm = Some(self.max_bpm.map_or(bpm, |m| m.max(bpm)));
        self.first_ms.get_or_insert(unix_ms);
        self.last_ms = Some(unix_ms);

        let rmssd = self.rmssd();
        let stress = rmssd.map(|r| stress_index(smoothed, r, self.baseline));
        Some(LiveBeat {
            unix_ms,
            bpm,
            ibi_ms,
            smoothed_bpm: (smoothed * 10.0).round() / 10.0,
            rmssd_ms: rmssd.map(|r| (r * 10.0).round() / 10.0),
            stress: stress.map(|s| s.round()),
            beats: self.beats,
            rejected: self.rejected,
        })
    }

    fn reset_signal(&mut self) {
        self.window.clear();
        self.rebaseline = None;
        self.smoothed = None;
    }

    /// Reject an interval that jumps more than 25% from the window median — the
    /// standard successive-difference artifact filter (missed/extra beats).
    fn is_artifact(&self, ibi_ms: u16) -> bool {
        if self.window.len() < 4 {
            return false;
        }
        let mut sorted: Vec<u16> = self.window.iter().copied().collect();
        sorted.sort_unstable();
        let median = sorted[sorted.len() / 2] as f64;
        ((ibi_ms as f64 - median) / median).abs() > 0.25
    }

    fn rmssd(&self) -> Option<f64> {
        if self.window.len() < MIN_RMSSD_BEATS {
            return None;
        }
        let ibis: Vec<u16> = self.window.iter().copied().collect();
        oura_analysis::ported::hrv::rmssd(&ibis)
    }

    pub fn summary(&self) -> LiveSummary {
        LiveSummary {
            beats: self.beats,
            rejected: self.rejected,
            duration_s: match (self.first_ms, self.last_ms) {
                (Some(a), Some(b)) => ((b - a) / 1000.0).max(0.0),
                _ => 0.0,
            },
            mean_bpm: (self.beats > 0).then(|| self.sum_bpm / self.beats as f64),
            min_bpm: self.min_bpm,
            max_bpm: self.max_bpm,
            rmssd_ms: self.rmssd(),
        }
    }
}

/// 0–100 load index. Two equally weighted parts, each 0 at/below baseline:
/// HR elevation above resting (saturating at +40 bpm) and RMSSD suppression below
/// baseline on a log scale (saturating at a quarter of baseline). Log scale because
/// RMSSD is roughly log-normal: halving it is the same step anywhere on the range.
pub fn stress_index(bpm: f64, rmssd_ms: f64, baseline: LiveBaseline) -> f64 {
    let hr_part = ((bpm - baseline.resting_hr) / 40.0).clamp(0.0, 1.0);
    let ratio = (rmssd_ms.max(1.0) / baseline.rmssd_ms).ln(); // 0 at baseline, <0 below
    let hrv_part = (-ratio / 4f64.ln()).clamp(0.0, 1.0);
    (100.0 * (0.5 * hr_part + 0.5 * hrv_part)).clamp(0.0, 100.0)
}

pub(crate) fn now_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64() * 1000.0)
        .unwrap_or(0.0)
}

/// How often the live mode is re-asserted. The ring drops CONNECTED_LIVE on its own
/// after a while on some firmware; re-sending the mode is idempotent and cheap.
/// This is the *first* retry interval: consecutive attempts that bring back no beat
/// back off exponentially up to [`REASSERT_MAX`] (see [`recovery_backoff`]).
const REASSERT_EVERY: Duration = Duration::from_secs(90);
/// Ceiling for the recovery backoff. A ring that stays silent after several forced
/// re-asserts is most likely off the finger or deliberately pausing its sensor;
/// hammering it every 90 s only costs battery.
const REASSERT_MAX: Duration = Duration::from_secs(10 * 60);
/// No beat for this long → tell the UI the signal is gone (ring off / loose fit).
const NO_SIGNAL_AFTER: Duration = Duration::from_secs(8);
const FIRST_SIGNAL_AFTER: Duration = Duration::from_secs(25);
const LIVE_NOTIFICATION_TIMEOUT: Duration = Duration::from_secs(12);
const WATCHDOG_FRAME_LIMIT: usize = 32;

fn process_live_frame(
    frame: &[u8],
    metrics: &mut LiveMetrics,
    signal: &mut bool,
    last_hr_notification: &mut tokio::time::Instant,
    with_motion: bool,
    listener: &dyn LiveListener,
) -> bool {
    let mut accepted = false;
    for sample in live_hr_notifications(frame) {
        *last_hr_notification = tokio::time::Instant::now();
        if let Some(beat) = sample.and_then(|sample| metrics.push(now_ms(), sample.ibi_ms)) {
            accepted = true;
            if !*signal {
                *signal = true;
                listener.on_state("streaming".into());
            }
            listener.on_beat(beat);
        }
    }
    if with_motion {
        for motion in parse_acm_frame(frame) {
            listener.on_motion(LiveMotion {
                unix_ms: now_ms(),
                x: motion.x,
                y: motion.y,
                z: motion.z,
                magnitude: motion.magnitude(),
            });
        }
    }
    accepted
}

fn accept_queued_live_beat(
    rx: &mut tokio::sync::broadcast::Receiver<Vec<u8>>,
    mut process_frame: impl FnMut(&[u8]) -> bool,
) -> bool {
    for _ in 0..WATCHDOG_FRAME_LIMIT {
        match rx.try_recv() {
            Ok(frame) => {
                if process_frame(&frame) {
                    return true;
                }
            }
            Err(tokio::sync::broadcast::error::TryRecvError::Lagged(_)) => continue,
            Err(_) => break,
        }
    }
    false
}

fn live_recovery_due(
    now: tokio::time::Instant,
    last_hr_notification: tokio::time::Instant,
    next_recovery: tokio::time::Instant,
) -> bool {
    now >= next_recovery && now.duration_since(last_hr_notification) >= LIVE_NOTIFICATION_TIMEOUT
}

/// Delay before the next forced recovery after `attempts` consecutive recoveries
/// that brought back no beat: 90 s, 3 min, 6 min, then 10 min from there on.
fn recovery_backoff(attempts: u32) -> Duration {
    REASSERT_EVERY
        .saturating_mul(1u32 << attempts.min(8))
        .min(REASSERT_MAX)
}

/// What a live session changed on the ring's daytime-HR feature, holding the value
/// each setting had *before* Nora touched it. `None` means Nora never changed that
/// setting, so teardown leaves it alone.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct LiveRestore {
    mode: Option<u8>,
    subscription: Option<u8>,
}

impl LiveRestore {
    /// Record the mode the ring had before Nora (is about to) set CONNECTED_LIVE.
    /// Recorded *before* the write: a write whose response is lost may still have
    /// been applied, and restoring the original value is a no-op otherwise. Only
    /// the first observation counts — later ones see Nora's own changes.
    fn note_mode(&mut self, original: u8) {
        if self.mode.is_none() {
            self.mode = Some(original);
        }
    }

    /// Record the status live setup first sees. A ring that is *already*
    /// CONNECTED_LIVE is a leftover of an earlier session that never reached
    /// teardown (app killed, link lost): nobody configures that mode on purpose and
    /// it is battery-hungry, so teardown puts it back to the ring's rest state as
    /// last recorded by a sync (`rest`), or `AUTOMATIC` with subscription OFF when
    /// none is known.
    fn note_initial(&mut self, mode: u8, subscription: u8, rest: Option<crate::RestState>) {
        if mode == feature_mode::CONNECTED_LIVE {
            let target = rest.unwrap_or_default();
            self.mode.get_or_insert(target.mode);
            if subscription != target.subscription {
                self.subscription.get_or_insert(target.subscription);
            }
        } else {
            self.note_mode(mode);
            self.note_subscription(subscription);
        }
    }

    /// Record the subscription the ring had before Nora set it to LATEST.
    fn note_subscription(&mut self, original: u8) {
        if self.subscription.is_none() && original != subscription_mode::LATEST {
            self.subscription = Some(original);
        }
    }

    /// The frames teardown sends, in order: subscription first (it was changed
    /// last), then mode. [`restore_after_live`] sends exactly these, one at a
    /// time, each awaited.
    #[cfg(test)]
    fn frames(&self) -> Vec<Vec<u8>> {
        let mut frames = Vec::new();
        if let Some(subscription) = self.subscription {
            frames.push(protocol::req_set_feature_subscription(
                feature::DAYTIME_HR,
                subscription,
            ));
        }
        if let Some(mode) = self.mode {
            frames.push(protocol::req_set_feature_mode(feature::DAYTIME_HR, mode));
        }
        frames
    }
}

/// How long each confirmed teardown step waits for the ring's acknowledgement.
pub(crate) const RESTORE_STEP_TIMEOUT: Duration = Duration::from_secs(3);

/// Put back what live changed (see [`LiveRestore::frames`] for the order), each
/// step awaited until the ring acknowledges it, at most [`RESTORE_STEP_TIMEOUT`]
/// each. So `live` returns only once the ring has answered (or provably will
/// not): the next session on the link never overlaps teardown writes, and the
/// replies are not mistaken for the next session's. Failures are reported through
/// `report` as `live_restore_failed:<what>` and never abort the other step.
/// Returns whether every step was confirmed.
async fn restore_after_live<T: Transport>(
    client: &OuraClient<T>,
    restore: LiveRestore,
    report: &(dyn Fn(String) + Sync),
) -> bool {
    let mut ok = true;
    if let Some(subscription) = restore.subscription {
        match tokio::time::timeout(
            RESTORE_STEP_TIMEOUT,
            client.set_feature_subscription(feature::DAYTIME_HR, subscription),
        )
        .await
        {
            Ok(Ok(0)) => {}
            Ok(Ok(code)) => {
                ok = false;
                report(format!("live_restore_failed:subscription:{code:#04x}"));
            }
            Ok(Err(_)) => {
                ok = false;
                report("live_restore_failed:subscription".into());
            }
            Err(_) => {
                ok = false;
                report("live_restore_failed:subscription:timeout".into());
            }
        }
    }
    if let Some(mode) = restore.mode {
        match tokio::time::timeout(
            RESTORE_STEP_TIMEOUT,
            client.set_feature_mode(feature::DAYTIME_HR, mode),
        )
        .await
        {
            Ok(Ok(())) => {}
            Ok(Err(_)) => {
                ok = false;
                report("live_restore_failed:mode".into());
            }
            Err(_) => {
                ok = false;
                report("live_restore_failed:mode:timeout".into());
            }
        }
    }
    ok
}

pub(crate) fn valid_hr_status(status: &oura_link::client::FeatureStatus) -> bool {
    status.mode <= feature_mode::CONNECTED_LIVE
        && status.subscription
            & !(subscription_mode::STATE | subscription_mode::LATEST | subscription_mode::FEATURE_DATA)
            == 0
}

/// One recovery check: re-assert CONNECTED_LIVE + LATEST if the ring dropped
/// either. Returns whether anything had to be repaired. Every value the ring held
/// before a repair is recorded into `restore` *before* the write, so teardown can
/// undo it even when this check fails halfway.
async fn restore_live_feature<T: Transport>(
    client: &OuraClient<T>,
    restore: &std::sync::Mutex<LiveRestore>,
) -> oura_link::Result<bool> {
    let note = |f: &dyn Fn(&mut LiveRestore)| f(&mut restore.lock().unwrap_or_else(|e| e.into_inner()));
    let status = client.feature_status(feature::DAYTIME_HR).await?;
    if !valid_hr_status(&status) {
        return Err(oura_link::Error::Protocol(
            "unexpected heart rate feature status".into(),
        ));
    }
    let repair_mode = status.mode != feature_mode::CONNECTED_LIVE;
    let subscription = if repair_mode {
        note(&|r| r.note_mode(status.mode));
        client
            .set_feature_mode(feature::DAYTIME_HR, feature_mode::CONNECTED_LIVE)
            .await?;
        client.feature_status(feature::DAYTIME_HR).await?.subscription
    } else {
        status.subscription
    };
    let repair_subscription = subscription != subscription_mode::LATEST;
    if repair_subscription {
        // The pre-repair subscription is what the ring had before this check
        // touched anything (a mode change can reset it on some firmware).
        note(&|r| {
            r.note_subscription(status.subscription);
            r.note_subscription(subscription);
        });
        let result = client
            .set_feature_subscription(feature::DAYTIME_HR, subscription_mode::LATEST)
            .await?;
        if result != 0 {
            return Err(oura_link::Error::Protocol(format!(
                "ring rejected live heart rate subscription ({result:#04x})"
            )));
        }
    }
    Ok(repair_mode || repair_subscription)
}

#[uniffi::export(async_runtime = "tokio")]
impl RingSession {
    /// Stream live heart rate (and optionally motion) until [`RingSession::cancel`].
    ///
    /// Unlike `sync`, cancellation is not abrupt: the loop notices the stop signal,
    /// then puts daytime HR back to the mode and subscription it had before this
    /// call (only the settings Nora changed; a leftover `CONNECTED_LIVE` from an
    /// interrupted earlier session goes back to `AUTOMATIC`) and turns realtime
    /// motion off before returning, so a closed live screen never leaves the ring in
    /// a battery-hungry streaming mode nor rewrites the user's own configuration.
    ///
    /// When the ring goes silent, the loop periodically re-asserts live mode, backing
    /// off from 90 s to 10 min while attempts bring back no beat. It does not do so
    /// at all while [`RingSession::set_wearer_asleep`] says the wearer is asleep.
    pub async fn live(
        &self,
        key_hex: String,
        baseline: LiveBaseline,
        with_motion: bool,
        listener: Box<dyn LiveListener>,
    ) -> Result<LiveSummary, SyncError> {
        let key = parse_key(&key_hex)
            .ok_or_else(|| SyncError::Failed("auth key must be 32 hex chars".into()))?;
        let transport = FfiTransport {
            tx: self.tx.clone(),
            writer: self.writer.clone(),
        };
        let client = OuraClient::new(transport);
        let mut stop = self.stop.subscribe();
        if let Some(reason) = stop.borrow().clone() {
            return Err(SyncError::Interrupted { reason });
        }
        // While this call runs, sync's rest watchdog leaves DAYTIME_HR alone.
        let _running = crate::LiveRunning::enter(&self.live_running);
        // A passive call owns the subscription: end it and let its teardown put
        // the original back first, or live would record passive's LATEST as the
        // user's original.
        if self.passive_running.load(std::sync::atomic::Ordering::SeqCst) {
            self.stop_passive();
            let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
            while self.passive_running.load(std::sync::atomic::Ordering::SeqCst) {
                if tokio::time::Instant::now() >= deadline {
                    return Err(SyncError::Failed("passive session did not stop".into()));
                }
                tokio::select! {
                    biased;
                    _ = stop.changed() => return Err(SyncError::Interrupted { reason: "cancelled before live setup".into() }),
                    _ = tokio::time::sleep(Duration::from_millis(25)) => {}
                }
            }
        }

        // Setup waits for any running history drain (both apps start live before
        // syncing, so this is normally free) so feature writes never interleave
        // with a drain's batches. Teardown below needs only `commands`.
        let (drain, mut commands) = tokio::select! {
            biased;
            _ = stop.changed() => return Err(SyncError::Interrupted { reason: "cancelled before live setup".into() }),
            locks = async {
                let drain = self.drain.lock().await;
                (drain, self.commands.lock().await)
            } => locks,
        };
        listener.on_state("auth".into());
        tokio::select! {
            biased;
            _ = stop.changed() => {
                return Err(SyncError::Interrupted { reason: "cancelled during auth".into() });
            }
            r = commands.authenticate(&client, &key) => { r.map_err(|e| SyncError::Failed(e.to_string()))?; }
        }

        listener.on_state("starting".into());
        let transport = client.transport();
        let mut rx = transport.subscribe();
        while rx.try_recv().is_ok() {}
        let restore = std::sync::Mutex::new(LiveRestore::default());
        let note = |f: &dyn Fn(&mut LiveRestore)| f(&mut restore.lock().unwrap_or_else(|e| e.into_inner()));
        let setup = tokio::select! {
            biased;
            _ = stop.changed() => Err(SyncError::Interrupted { reason: "cancelled during live setup".into() }),
            result = tokio::time::timeout(Duration::from_secs(6), async {
                let status = client.feature_status(feature::DAYTIME_HR).await
                    .map_err(|e| SyncError::Failed(e.to_string()))?;
                if !valid_hr_status(&status) {
                    return Err(SyncError::Failed("unexpected heart rate feature status".into()));
                }
                // Record originals *before* each write (see `LiveRestore`).
                let rest = *self.rest.lock().unwrap_or_else(|e| e.into_inner());
                note(&|r| r.note_initial(status.mode, status.subscription, rest));
                if status.mode != feature_mode::CONNECTED_LIVE {
                    client.set_feature_mode(feature::DAYTIME_HR, feature_mode::CONNECTED_LIVE).await
                        .map_err(|e| SyncError::Failed(e.to_string()))?;
                }
                if status.subscription != subscription_mode::LATEST {
                    note(&|r| r.note_subscription(status.subscription));
                    let code = client.set_feature_subscription(feature::DAYTIME_HR, subscription_mode::LATEST).await
                        .map_err(|e| SyncError::Failed(e.to_string()))?;
                    if code != 0 {
                        return Err(SyncError::Failed(format!("ring rejected live heart rate subscription ({code:#04x})")));
                    }
                }
                Ok(())
            }) => result.unwrap_or_else(|_| Err(SyncError::Failed("live heart rate setup timed out".into()))),
        };
        if let Err(error) = setup {
            // Undo whatever setup may have changed, confirmed, before returning.
            let restore = *restore.lock().unwrap_or_else(|e| e.into_inner());
            restore_after_live(&client, restore, &|tag| listener.on_state(tag)).await;
            return Err(error);
        }
        if with_motion {
            // Time-boxed by the ring itself (60 min) in case we never get to teardown.
            let _ = transport
                .write(&protocol::req_set_realtime(protocol::realtime::ACM, 60, 0))
                .await;
        }

        drop(commands);
        drop(drain);
        listener.on_state("ready".into());
        let mut metrics = LiveMetrics::new(baseline);
        let mut last_beat = tokio::time::Instant::now();
        let mut last_hr_notification = last_beat;
        let mut next_recovery = last_beat;
        let mut recovery_attempts = 0u32;
        let mut recovery = None;
        let mut signal = false;
        let mut waiting_for_first_beat = true;
        let mut watchdog = tokio::time::interval(Duration::from_secs(2));
        watchdog.tick().await; // first tick is immediate; we just sent it

        loop {
            tokio::select! {
                biased;
                _ = stop.changed() => break,
                result = async {
                    match recovery.as_mut() {
                        Some(check) => check.await,
                        None => std::future::pending().await,
                    }
                }, if recovery.is_some() => {
                    recovery = None;
                    match result {
                        Ok(Ok(true)) => listener.on_state("keeping_sensor_warm".into()),
                        Ok(Ok(false)) => listener.on_state("live_sensor_configured".into()),
                        _ => listener.on_state("live_sensor_check_failed".into()),
                    }
                }
                _ = watchdog.tick() => {
                    let timeout = if waiting_for_first_beat { FIRST_SIGNAL_AFTER } else { NO_SIGNAL_AFTER };
                    let signal_expired = (signal || waiting_for_first_beat) && last_beat.elapsed() >= timeout;
                    let recovery_due = live_recovery_due(tokio::time::Instant::now(), last_hr_notification, next_recovery);
                    if (signal_expired || recovery_due) && accept_queued_live_beat(&mut rx, |frame| {
                            process_live_frame(frame, &mut metrics, &mut signal, &mut last_hr_notification, with_motion, &*listener)
                        })
                    {
                        last_beat = tokio::time::Instant::now();
                        waiting_for_first_beat = false;
                        recovery_attempts = 0;
                    }
                    if (signal || waiting_for_first_beat) && last_beat.elapsed() >= timeout {
                        signal = false;
                        waiting_for_first_beat = false;
                        metrics.reset_signal();
                        listener.on_state("no_signal".into());
                    }
                    let now = tokio::time::Instant::now();
                    if recovery.is_some() || !live_recovery_due(now, last_hr_notification, next_recovery) {
                        continue;
                    }
                    // The wearer is asleep (per the app's sleep evidence): the ring may
                    // be pausing daytime HR on purpose, and forcing CONNECTED_LIVE all
                    // night can keep it from recording the night itself. Stay quiet and
                    // look again on the normal schedule.
                    if self.wearer_asleep.load(std::sync::atomic::Ordering::Relaxed) {
                        next_recovery = now + REASSERT_EVERY;
                        continue;
                    }
                    // Never interleave feature writes with a history drain or another
                    // command sequence; recovery is not urgent and simply waits.
                    if self.drain_active() { continue }
                    let Ok(commands) = self.commands.try_lock() else { continue };
                    next_recovery = now + recovery_backoff(recovery_attempts);
                    recovery_attempts = recovery_attempts.saturating_add(1);
                    let client = &client;
                    let restore = &restore;
                    recovery = Some(Box::pin(async move {
                        let _commands = commands;
                        tokio::time::timeout(Duration::from_secs(3), restore_live_feature(client, restore)).await
                    }));
                }
                frame = rx.recv() => match frame {
                    Ok(frame) => {
                        if process_live_frame(&frame, &mut metrics, &mut signal, &mut last_hr_notification, with_motion, &*listener) {
                            last_beat = tokio::time::Instant::now();
                            waiting_for_first_beat = false;
                            recovery_attempts = 0;
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
        }

        drop(recovery);
        // Teardown — always, even when cancelled.
        // The commands lock is only ever held briefly (auth / stream setup / a
        // recovery check), never across a history drain, so this does not wait
        // behind a long sync.
        let _commands = self.commands.lock().await;
        // Confirmed: each restore waits for the ring's ack (bounded), so the app's
        // next session on this link starts only after the ring is rested.
        let restore = *restore.lock().unwrap_or_else(|e| e.into_inner());
        if restore_after_live(&client, restore, &|tag| listener.on_state(tag)).await
            && restore != LiveRestore::default()
        {
            listener.on_state("live_restored".into());
        }
        if with_motion {
            let _ = transport.write(&protocol::req_realtime_off()).await;
        }
        listener.on_state("stopped".into());
        Ok(metrics.summary())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base() -> LiveBaseline {
        LiveBaseline { resting_hr: 55.0, rmssd_ms: 50.0 }
    }

    #[test]
    fn needs_enough_beats_before_hrv() {
        let mut m = LiveMetrics::new(base());
        for i in 0..(MIN_RMSSD_BEATS - 1) {
            let b = m.push(i as f64 * 1000.0, 1000).unwrap();
            assert!(b.rmssd_ms.is_none());
        }
        let b = m.push(99_000.0, 1000).unwrap();
        assert_eq!(b.rmssd_ms, Some(0.0));
    }

    #[test]
    fn rejects_out_of_range_and_jumps() {
        let mut m = LiveMetrics::new(base());
        assert!(m.push(0.0, 200).is_none()); // 300 bpm
        for i in 0..8 {
            m.push(i as f64, 900);
        }
        assert!(m.push(10.0, 450).is_none()); // doubled beat → artifact
        assert!(m.push(11.0, 920).is_some());
        assert_eq!(m.summary().rejected, 2);
    }

    #[test]
    fn reacquires_on_a_sustained_shift_and_restarts_hrv() {
        let mut metrics = LiveMetrics::new(base());
        for index in 0..12 {
            metrics.push(index as f64 * 1_000.0, 1_000).unwrap();
        }
        assert_eq!(metrics.summary().rmssd_ms, Some(0.0));
        for (at, ibi) in [(12_000.0, 665), (12_650.0, 650), (13_320.0, 670)] {
            assert!(metrics.push(at, ibi).is_none());
        }
        let beat = metrics.push(13_980.0, 660).unwrap();
        assert_eq!(beat.bpm, 91);
        assert_eq!(beat.smoothed_bpm, 91.0);
        assert_eq!(beat.rmssd_ms, None);
        assert_eq!(beat.stress, None);
        assert_eq!(beat.rejected, 3);
        assert!(metrics.push(14_640.0, 660).is_some());
    }

    #[test]
    fn incoherent_stale_and_interrupted_jumps_do_not_rebaseline() {
        let mut metrics = LiveMetrics::new(base());
        for index in 0..12 {
            metrics.push(index as f64 * 1_000.0, 1_000).unwrap();
        }
        for (at, ibi) in [
            (12_000.0, 650),
            (12_700.0, 550),
            (13_400.0, 650),
            (14_100.0, 1_400),
            (14_800.0, 650),
            (15_500.0, 650),
            (16_200.0, 200),
            (16_900.0, 650),
            (17_600.0, 650),
            (21_000.0, 650),
            (21_700.0, 650),
        ] {
            assert!(metrics.push(at, ibi).is_none(), "accepted {ibi} at {at}");
        }
        let normal = metrics.push(22_400.0, 1_000).unwrap();
        assert_eq!(normal.smoothed_bpm, 60.0);
        assert_eq!(normal.rmssd_ms, Some(0.0));
        for at in [23_100.0, 23_800.0, 24_500.0] {
            assert!(metrics.push(at, 650).is_none());
        }
    }

    #[test]
    fn live_recovery_requires_notification_silence_and_observes_the_retry_limit() {
        let last = tokio::time::Instant::now();
        let elapsed = last + LIVE_NOTIFICATION_TIMEOUT;
        assert!(!live_recovery_due(elapsed - Duration::from_millis(1), last, last));
        assert!(live_recovery_due(elapsed, last, last));
        assert!(!live_recovery_due(elapsed, elapsed, last));
        assert!(!live_recovery_due(elapsed, last, elapsed + REASSERT_EVERY));
    }

    #[test]
    fn recovery_backs_off_exponentially_to_ten_minutes() {
        let secs: Vec<u64> = (0..6).map(|n| recovery_backoff(n).as_secs()).collect();
        assert_eq!(secs, [90, 180, 360, 600, 600, 600]);
        assert_eq!(recovery_backoff(u32::MAX), REASSERT_MAX);
    }

    #[test]
    fn teardown_restores_only_what_nora_changed_to_its_original_value() {
        // A user who turned daytime HR OFF gets OFF back, not AUTOMATIC; a
        // subscription that was already LATEST is left alone.
        let mut restore = LiveRestore::default();
        restore.note_mode(feature_mode::OFF);
        restore.note_subscription(subscription_mode::LATEST);
        assert_eq!(restore, LiveRestore { mode: Some(feature_mode::OFF), subscription: None });
        assert_eq!(
            restore.frames(),
            vec![protocol::req_set_feature_mode(feature::DAYTIME_HR, feature_mode::OFF)]
        );

        // REQUESTED stays REQUESTED; a later observation (Nora's own change, or a
        // recovery that saw the ring drop live) never overwrites the original.
        let mut restore = LiveRestore::default();
        restore.note_mode(feature_mode::REQUESTED);
        restore.note_subscription(subscription_mode::STATE);
        restore.note_mode(feature_mode::AUTOMATIC);
        restore.note_subscription(subscription_mode::OFF);
        assert_eq!(
            restore.frames(),
            vec![
                protocol::req_set_feature_subscription(feature::DAYTIME_HR, subscription_mode::STATE),
                protocol::req_set_feature_mode(feature::DAYTIME_HR, feature_mode::REQUESTED),
            ]
        );

        // A leftover live mode from an interrupted session goes back to the rest
        // state a sync recorded, or AUTOMATIC + subscription OFF when unknown.
        let mut restore = LiveRestore::default();
        restore.note_initial(feature_mode::CONNECTED_LIVE, subscription_mode::LATEST, None);
        assert_eq!(
            restore,
            LiveRestore {
                mode: Some(feature_mode::AUTOMATIC),
                subscription: Some(subscription_mode::OFF)
            }
        );
        let rest = crate::RestState { mode: feature_mode::REQUESTED, subscription: subscription_mode::LATEST };
        let mut restore = LiveRestore::default();
        restore.note_initial(feature_mode::CONNECTED_LIVE, subscription_mode::LATEST, Some(rest));
        assert_eq!(restore, LiveRestore { mode: Some(feature_mode::REQUESTED), subscription: None });
        // A normal ring: originals as read.
        let mut restore = LiveRestore::default();
        restore.note_initial(feature_mode::AUTOMATIC, subscription_mode::STATE, Some(rest));
        assert_eq!(
            restore,
            LiveRestore { mode: Some(feature_mode::AUTOMATIC), subscription: Some(subscription_mode::STATE) }
        );

        // Setup failed before reading status: nothing is written back.
        assert!(LiveRestore::default().frames().is_empty());
    }

    #[test]
    fn wearer_asleep_flag_defaults_off_and_is_settable() {
        struct Silent;
        impl crate::BleWriter for Silent {
            fn write(&self, _: Vec<u8>) {}
        }
        let session = RingSession::new(Box::new(Silent));
        assert!(!session.wearer_asleep.load(std::sync::atomic::Ordering::Relaxed));
        session.set_wearer_asleep(true);
        assert!(session.wearer_asleep.load(std::sync::atomic::Ordering::Relaxed));
        assert!(!session.drain_active());
    }

    #[test]
    fn watchdog_checks_queued_frames_without_draining_an_unbounded_backlog() {
        let (tx, mut rx) = tokio::sync::broadcast::channel(64);
        for _ in 0..4 {
            tx.send(vec![0]).unwrap();
        }
        tx.send(vec![1]).unwrap();
        let accepted = |frame: &[u8]| frame == [1];
        assert!(accept_queued_live_beat(&mut rx, accepted));

        for _ in 0..WATCHDOG_FRAME_LIMIT {
            tx.send(vec![0]).unwrap();
        }
        tx.send(vec![1]).unwrap();
        assert!(!accept_queued_live_beat(&mut rx, accepted));
        assert!(accept_queued_live_beat(&mut rx, accepted));
    }

    #[test]
    fn reacquires_after_signal_loss_without_reusing_the_old_baseline() {
        let mut metrics = LiveMetrics::new(base());
        for i in 0..12 {
            metrics.push(i as f64 * 1000.0, 1000).unwrap();
        }
        assert!(metrics.push(12_000.0, 650).is_none());

        metrics.reset_signal();
        let beat = metrics.push(24_000.0, 650).unwrap();
        assert_eq!(beat.bpm, 92);
        assert_eq!(beat.smoothed_bpm, 92.0);
        assert!(beat.rmssd_ms.is_none());
        assert_eq!(metrics.summary().beats, 13);
    }

    #[test]
    fn smoothing_does_not_jitter() {
        let mut m = LiveMetrics::new(base());
        m.push(0.0, 1000); // 60
        let b = m.push(1.0, 900).unwrap(); // 67 instantaneous
        assert!(b.smoothed_bpm > 60.0 && b.smoothed_bpm < 67.0);
    }

    #[test]
    fn stress_is_zero_at_baseline_and_rises_with_load() {
        let calm = stress_index(55.0, 50.0, base());
        let loaded = stress_index(85.0, 20.0, base());
        let maxed = stress_index(140.0, 5.0, base());
        assert_eq!(calm, 0.0);
        assert!(loaded > 40.0 && loaded < 90.0, "{loaded}");
        assert_eq!(maxed, 100.0);
    }

    #[test]
    fn defaults_replace_missing_baselines() {
        let m = LiveMetrics::new(LiveBaseline { resting_hr: 0.0, rmssd_ms: 0.0 });
        assert_eq!(m.baseline.resting_hr, DEFAULT_RESTING_HR);
        assert_eq!(m.baseline.rmssd_ms, DEFAULT_RMSSD);
    }

    #[test]
    fn summary_tracks_range() {
        let mut m = LiveMetrics::new(base());
        for (i, ibi) in [1000u16, 950, 1000, 1050, 1000].iter().enumerate() {
            m.push(i as f64 * 1000.0, *ibi);
        }
        let s = m.summary();
        assert_eq!(s.beats, 5);
        assert_eq!(s.min_bpm, Some(57));
        assert_eq!(s.max_bpm, Some(63));
        assert_eq!(s.duration_s, 4.0);
    }

    /// A fake ring for `live`: daytime HR starts AUTOMATIC with subscription OFF.
    /// Replies arrive on another thread after `latency` (like BLE), and every
    /// reply that reached the session is counted. `silent_after_cancel` drops
    /// teardown replies (a ring that stopped answering).
    struct LiveRing {
        session: std::sync::Mutex<Option<Arc<RingSession>>>,
        mode: std::sync::Mutex<u8>,
        subscription: std::sync::Mutex<u8>,
        writes: std::sync::Mutex<Vec<Vec<u8>>>,
        replies: std::sync::atomic::AtomicU32,
        latency: Duration,
        silent_after_cancel: bool,
        cancelled: std::sync::atomic::AtomicBool,
    }

    impl LiveRing {
        fn new(latency: Duration, silent_after_cancel: bool) -> Arc<Self> {
            Arc::new(Self {
                session: std::sync::Mutex::new(None),
                mode: std::sync::Mutex::new(feature_mode::AUTOMATIC),
                subscription: std::sync::Mutex::new(subscription_mode::OFF),
                writes: std::sync::Mutex::new(Vec::new()),
                replies: std::sync::atomic::AtomicU32::new(0),
                latency,
                silent_after_cancel,
                cancelled: std::sync::atomic::AtomicBool::new(false),
            })
        }
    }

    struct LiveRingWriter(Arc<LiveRing>);
    impl crate::BleWriter for LiveRingWriter {
        fn write(&self, data: Vec<u8>) {
            let ring = &self.0;
            ring.writes.lock().unwrap().push(data.clone());
            if ring.silent_after_cancel && ring.cancelled.load(std::sync::atomic::Ordering::SeqCst) {
                return;
            }
            let reply = match (data.first(), data.get(2)) {
                (Some(0x2f), Some(0x20)) => {
                    let (mode, sub) = (*ring.mode.lock().unwrap(), *ring.subscription.lock().unwrap());
                    vec![0x2f, 0x06, 0x21, feature::DAYTIME_HR, mode, 0, 0, sub]
                }
                (Some(0x2f), Some(0x22)) => {
                    *ring.mode.lock().unwrap() = data[4];
                    vec![0x2f, 0x03, 0x23, feature::DAYTIME_HR, 0x00]
                }
                (Some(0x2f), Some(0x26)) => {
                    *ring.subscription.lock().unwrap() = data[4];
                    vec![0x2f, 0x03, 0x27, feature::DAYTIME_HR, 0x00]
                }
                _ => return,
            };
            let ring = ring.clone();
            std::thread::spawn(move || {
                std::thread::sleep(ring.latency);
                let session = ring.session.lock().unwrap().clone().unwrap();
                session.push_frame(reply);
                ring.replies.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            });
        }
    }

    /// Cancels the session as soon as live is ready, and records every state.
    struct CancelWhenReady {
        ring: Arc<LiveRing>,
        states: Arc<std::sync::Mutex<Vec<String>>>,
    }
    impl LiveListener for CancelWhenReady {
        fn on_beat(&self, _: LiveBeat) {}
        fn on_motion(&self, _: LiveMotion) {}
        fn on_state(&self, state: String) {
            self.states.lock().unwrap().push(state.clone());
            if state == "ready" {
                self.ring.cancelled.store(true, std::sync::atomic::Ordering::SeqCst);
                let session = self.ring.session.lock().unwrap().clone().unwrap();
                session.cancel("not on screen".into());
            }
        }
    }

    async fn run_live_until_ready(ring: &Arc<LiveRing>) -> (Result<LiveSummary, SyncError>, Vec<String>) {
        let session = RingSession::new(Box::new(LiveRingWriter(ring.clone())));
        *ring.session.lock().unwrap() = Some(session.clone());
        let key = "0123456789abcdef0123456789abcdef";
        session.commands.lock().await.authenticated_key = crate::parse_key(key);
        let states = Arc::new(std::sync::Mutex::new(Vec::new()));
        let listener = Box::new(CancelWhenReady { ring: ring.clone(), states: states.clone() });
        let result = tokio::time::timeout(
            Duration::from_secs(15),
            session.live(key.into(), base(), false, listener),
        )
        .await
        .expect("live must return");
        let states = states.lock().unwrap().clone();
        (result, states)
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn live_teardown_returns_only_after_the_ring_acknowledged_the_restore() {
        let ring = LiveRing::new(Duration::from_millis(150), false);
        let (result, states) = run_live_until_ready(&ring).await;
        result.unwrap();
        // Setup: status, mode, subscription; teardown: subscription, mode. Every
        // reply — teardown's included — reached the session before `live` returned,
        // so none can be delivered to the next session on the link.
        let writes = ring.writes.lock().unwrap().clone();
        assert_eq!(
            writes,
            vec![
                protocol::req_feature_status(feature::DAYTIME_HR),
                protocol::req_set_feature_mode(feature::DAYTIME_HR, feature_mode::CONNECTED_LIVE),
                protocol::req_set_feature_subscription(feature::DAYTIME_HR, subscription_mode::LATEST),
                protocol::req_set_feature_subscription(feature::DAYTIME_HR, subscription_mode::OFF),
                protocol::req_set_feature_mode(feature::DAYTIME_HR, feature_mode::AUTOMATIC),
            ]
        );
        assert_eq!(ring.replies.load(std::sync::atomic::Ordering::SeqCst), writes.len() as u32);
        assert_eq!(*ring.mode.lock().unwrap(), feature_mode::AUTOMATIC);
        assert_eq!(*ring.subscription.lock().unwrap(), subscription_mode::OFF);
        assert_eq!(states.last().map(String::as_str), Some("stopped"));
        assert!(states.iter().any(|s| s == "live_restored"), "{states:?}");
        assert!(!states.iter().any(|s| s.starts_with("live_restore_failed")), "{states:?}");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn live_teardown_is_bounded_and_reported_when_the_ring_stops_answering() {
        let ring = LiveRing::new(Duration::from_millis(10), true);
        let started = std::time::Instant::now();
        let (result, states) = run_live_until_ready(&ring).await;
        result.unwrap();
        // Both restore steps were still attempted, each bounded.
        assert_eq!(ring.writes.lock().unwrap().len(), 5);
        assert!(started.elapsed() < 2 * RESTORE_STEP_TIMEOUT + Duration::from_secs(2));
        assert!(states.iter().any(|s| s.starts_with("live_restore_failed:subscription")), "{states:?}");
        assert!(states.iter().any(|s| s.starts_with("live_restore_failed:mode")), "{states:?}");
        assert!(!states.iter().any(|s| s == "live_restored"), "{states:?}");
        assert_eq!(states.last().map(String::as_str), Some("stopped"));
    }
}
