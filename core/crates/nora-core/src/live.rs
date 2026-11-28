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
//!   `CONNECTED_LIVE`, streams until [`RingSession::cancel`], and always restores
//!   `AUTOMATIC` on the way out so the ring keeps logging in the background.

use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;

use oura_link::client::{parse_acm_frame, parse_live_hr_frames};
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
    smoothed: Option<f64>,
    beats: u32,
    rejected: u32,
    sum_bpm: f64,
    min_bpm: Option<u16>,
    max_bpm: Option<u16>,
    first_ms: Option<f64>,
    last_ms: Option<f64>,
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
        if !(300..=2000).contains(&ibi_ms) || self.is_artifact(ibi_ms) {
            self.rejected += 1;
            return None;
        }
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

fn now_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64() * 1000.0)
        .unwrap_or(0.0)
}

/// How often the live mode is re-asserted. The ring drops CONNECTED_LIVE on its own
/// after a while on some firmware; re-sending the mode is idempotent and cheap.
const REASSERT_EVERY: Duration = Duration::from_secs(90);
/// No beat for this long → tell the UI the signal is gone (ring off / loose fit).
const NO_SIGNAL_AFTER: Duration = Duration::from_secs(8);
const FIRST_SIGNAL_AFTER: Duration = Duration::from_secs(25);

#[uniffi::export(async_runtime = "tokio")]
impl RingSession {
    /// Stream live heart rate (and optionally motion) until [`RingSession::cancel`].
    ///
    /// Unlike `sync`, cancellation is not abrupt: the loop notices the stop signal,
    /// then restores daytime HR to `AUTOMATIC` and turns realtime motion off before
    /// returning, so a closed live screen never leaves the ring in a battery-hungry
    /// streaming mode.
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

        let mut commands = tokio::select! {
            biased;
            _ = stop.changed() => return Err(SyncError::Interrupted { reason: "cancelled before live setup".into() }),
            commands = self.commands.lock() => commands,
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
        let live_on =
            protocol::req_set_feature_mode(feature::DAYTIME_HR, feature_mode::CONNECTED_LIVE);
        let mut restore_subscription = None;
        let mut restore_mode = false;
        let setup = tokio::select! {
            biased;
            _ = stop.changed() => Err(SyncError::Interrupted { reason: "cancelled during live setup".into() }),
            result = tokio::time::timeout(Duration::from_secs(6), async {
                let status = client.feature_status(feature::DAYTIME_HR).await
                    .map_err(|e| SyncError::Failed(e.to_string()))?;
                if status.mode > feature_mode::CONNECTED_LIVE
                    || status.subscription & !(subscription_mode::STATE | subscription_mode::LATEST | subscription_mode::FEATURE_DATA) != 0
                {
                    return Err(SyncError::Failed("unexpected heart rate feature status".into()));
                }
                restore_mode = true;
                if status.mode != feature_mode::CONNECTED_LIVE {
                    client.set_feature_mode(feature::DAYTIME_HR, feature_mode::CONNECTED_LIVE).await
                        .map_err(|e| SyncError::Failed(e.to_string()))?;
                }
                if status.subscription != subscription_mode::LATEST {
                    restore_subscription = Some(status.subscription);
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
            if let Some(subscription) = restore_subscription {
                let _ = transport
                    .write(&protocol::req_set_feature_subscription(
                        feature::DAYTIME_HR,
                        subscription,
                    ))
                    .await;
            }
            if restore_mode {
                let _ = transport
                    .write(&protocol::req_set_feature_mode(
                        feature::DAYTIME_HR,
                        feature_mode::AUTOMATIC,
                    ))
                    .await;
            }
            return Err(error);
        }
        if with_motion {
            // Time-boxed by the ring itself (60 min) in case we never get to teardown.
            let _ = transport
                .write(&protocol::req_set_realtime(protocol::realtime::ACM, 60, 0))
                .await;
        }

        drop(commands);
        listener.on_state("ready".into());
        let mut metrics = LiveMetrics::new(baseline);
        let mut reassert = tokio::time::interval(REASSERT_EVERY);
        reassert.tick().await; // first tick is immediate; we just sent it
        let mut last_beat = tokio::time::Instant::now();
        let mut signal = false;
        let mut waiting_for_first_beat = true;
        let mut keepalive_pending = false;
        let mut recovery_requested = false;
        let mut watchdog = tokio::time::interval(Duration::from_secs(2));

        loop {
            tokio::select! {
                biased;
                _ = stop.changed() => break,
                _ = reassert.tick() => {
                    keepalive_pending = true;
                }
                _ = watchdog.tick() => {
                    if signal && !recovery_requested && last_beat.elapsed() >= Duration::from_secs(6) {
                        recovery_requested = true;
                        keepalive_pending = true;
                    }
                    if keepalive_pending {
                        if let Ok(_commands) = self.commands.try_lock() {
                            let _ = transport.write(&live_on).await;
                            listener.on_state("keeping_sensor_warm".into());
                            keepalive_pending = false;
                        }
                    }
                    let timeout = if waiting_for_first_beat { FIRST_SIGNAL_AFTER } else { NO_SIGNAL_AFTER };
                    if (signal || waiting_for_first_beat) && last_beat.elapsed() >= timeout {
                        signal = false;
                        waiting_for_first_beat = false;
                        metrics.reset_signal();
                        listener.on_state("no_signal".into());
                    }
                }
                frame = rx.recv() => match frame {
                    Ok(frame) => {
                        for s in parse_live_hr_frames(&frame) {
                            if let Some(beat) = metrics.push(now_ms(), s.ibi_ms) {
                                last_beat = tokio::time::Instant::now();
                                recovery_requested = false;
                                waiting_for_first_beat = false;
                                if !signal {
                                    signal = true;
                                    listener.on_state("streaming".into());
                                }
                                listener.on_beat(beat);
                            }
                        }
                        if with_motion {
                            for m in parse_acm_frame(&frame) {
                                listener.on_motion(LiveMotion {
                                    unix_ms: now_ms(),
                                    x: m.x, y: m.y, z: m.z,
                                    magnitude: m.magnitude(),
                                });
                            }
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => break,
                }
            }
        }

        // Teardown — always, even when cancelled.
        let _commands = self.commands.lock().await;
        if let Some(subscription) = restore_subscription {
            let _ = transport
                .write(&protocol::req_set_feature_subscription(
                    feature::DAYTIME_HR,
                    subscription,
                ))
                .await;
        }
        let _ = transport
            .write(&protocol::req_set_feature_mode(
                feature::DAYTIME_HR,
                feature_mode::AUTOMATIC,
            ))
            .await;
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
}
