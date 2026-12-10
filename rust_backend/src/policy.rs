//! Transport fallback policy: a cost model over live link metrics plus
//! hysteresis, mirroring the cost function C_i(w) described in the research
//! draft. USB is preferred over Wi-Fi over Bluetooth; switches require
//! sustained degradation plus a cost margin, and every switch carries a
//! minimum dwell time so the session cannot flap.
//!
//! The weights below are documented hypotheses (the paper explicitly notes
//! they are uncalibrated); they live here as named constants so an E2E
//! calibration pass can retune them in one place.

use std::time::{Duration, Instant};

use crate::{CommType, LinkMetrics};

/// Weight for one millisecond of round-trip latency L_i.
pub const WEIGHT_LATENCY: f64 = 1.0;
/// Weight for one millisecond of jitter J_i.
pub const WEIGHT_JITTER: f64 = 0.4;
/// Bandwidth term: WEIGHT_BANDWIDTH * 1000 / (goodput_kbps + COST_EPSILON).
pub const WEIGHT_BANDWIDTH: f64 = 4000.0;
/// Weight for one tenth of a permille of loss P_i.
pub const WEIGHT_LOSS: f64 = 2.0;
/// Weight for the (modelled, not measured) energy term E_i in 0..1.
pub const WEIGHT_ENERGY: f64 = 800.0;
/// Static preference adder encoding the USB > Wi-Fi > Bluetooth hierarchy.
pub const PREFERENCE_BIAS_USB: f64 = 0.0;
pub const PREFERENCE_BIAS_WIFI: f64 = 600.0;
pub const PREFERENCE_BIAS_BLUETOOTH: f64 = 2500.0;
/// Guard against dividing by a dead link.
pub const COST_EPSILON: f64 = 1.0;

/// Metrics older than this are considered stale and replaced by priors.
pub const METRICS_STALE_MS: f64 = 5000.0;
/// Loss above this permille makes an evaluation sample count as degraded.
pub const BAD_LOSS_PERMILLE: f64 = 30.0;
/// Round-trip latency above this makes a sample count as degraded.
pub const BAD_ROUND_TRIP_MS: f64 = 250.0;
/// Consecutive degraded samples required before any switch may fire.
pub const DEGRADE_SAMPLES_REQUIRED: u32 = 3;
/// Minimum time between two transport switches (anti-flap dwell).
pub const MIN_SWITCH_INTERVAL: Duration = Duration::from_millis(6000);
/// A less-preferred link must beat the current cost by this margin.
pub const DEMOTE_MARGIN: f64 = 0.15;
/// A more-preferred link must beat the current cost by this margin.
pub const SWITCH_BACK_MARGIN: f64 = 0.30;

/// Prior measurements used before a link has ever been measured on this
/// session. Tuned to the observed hardware: USB via adb tunnel ~ LAN-speed
/// and reliable, Wi-Fi UDP on a home 2.4/5 GHz network, Bluetooth SPP
/// RFCOMM with a ~900 kbit/s realistic ceiling.
fn prior_metrics(kind: CommType) -> LinkMetrics {
    let (round_trip_ms, jitter_ms, goodput_kbps, loss_permille) = match kind {
        CommType::Usb => (2.0, 1.0, 25000.0, 0.0),
        CommType::Wifi => (20.0, 12.0, 6000.0, 5.0),
        CommType::Bluetooth => (180.0, 40.0, 900.0, 20.0),
    };
    LinkMetrics {
        round_trip_ms,
        jitter_ms,
        goodput_kbps,
        loss_permille,
        frames_sent: 0,
        frames_failed: 0,
        age_ms: 0.0,
    }
}

fn energy_assumption(kind: CommType) -> f64 {
    match kind {
        CommType::Usb => 0.0,
        CommType::Wifi => 0.35,
        CommType::Bluetooth => 0.6,
    }
}

fn preference_bias(kind: CommType) -> f64 {
    match kind {
        CommType::Usb => PREFERENCE_BIAS_USB,
        CommType::Wifi => PREFERENCE_BIAS_WIFI,
        CommType::Bluetooth => PREFERENCE_BIAS_BLUETOOTH,
    }
}

/// Preference rank: lower is more preferred (USB > Wi-Fi > Bluetooth).
fn preference_rank(kind: CommType) -> u8 {
    match kind {
        CommType::Usb => 0,
        CommType::Wifi => 1,
        CommType::Bluetooth => 2,
    }
}

/// C_i(w): expected cost of running video session w over link i.
pub fn link_cost(kind: CommType, metrics: &LinkMetrics) -> f64 {
    WEIGHT_LATENCY * metrics.round_trip_ms.max(0.0)
        + WEIGHT_JITTER * metrics.jitter_ms.max(0.0)
        + WEIGHT_BANDWIDTH * 1000.0 / (metrics.goodput_kbps.max(0.0) + COST_EPSILON)
        + WEIGHT_LOSS * (metrics.loss_permille.max(0.0) / 10.0)
        + WEIGHT_ENERGY * energy_assumption(kind)
        + preference_bias(kind)
}

/// Availability state of a candidate link, as observed by the caller.
#[derive(Clone, Debug, PartialEq)]
pub enum LinkState {
    /// Known absent: no adapter, no peer, or the last attempt failed hard.
    Unavailable,
    /// Present but never measured on this session; priors are used.
    Prior,
    /// Present with measurements from a running or recent session.
    Measured(LinkMetrics),
}

/// Encoding parameters the policy wants the session to run at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EncoderProfile {
    pub max_width: u32,
    pub max_height: u32,
    pub fps: u32,
    pub bitrate_kbps: u32,
    pub gop_frames: u32,
    /// True when even the scaled-down video does not fit the link: the
    /// session should send a JPEG still on change instead of a video feed.
    pub still_image_mode: bool,
}

/// Per-link encoding envelopes. `measured_goodput_kbps` (0 when unknown)
/// caps the target bitrate to 75-85 % of what the link actually carried.
pub fn profile_for_link(kind: CommType, measured_goodput_kbps: f64) -> EncoderProfile {
    let (max_fps, target_bitrate, width, height) = match kind {
        CommType::Usb => (30, 6000, 1920, 1080),
        CommType::Wifi => (25, 3000, 1280, 720),
        CommType::Bluetooth => (15, 1400, 854, 480),
    };
    // Wi-Fi with plenty of headroom upgrades to full HD.
    let (max_fps, target_bitrate, mut width, mut height) =
        if kind == CommType::Wifi && measured_goodput_kbps >= 6000.0 {
            (30, 4500, 1920, 1080)
        } else {
            (max_fps, target_bitrate, width, height)
        };

    let share = if kind == CommType::Bluetooth {
        0.75
    } else {
        0.85
    };
    let mut bitrate_kbps = target_bitrate;
    if measured_goodput_kbps > 0.0 {
        let capped = (measured_goodput_kbps * share) as u32;
        bitrate_kbps = bitrate_kbps.min(capped.max(100));
    }

    if kind == CommType::Wifi && bitrate_kbps < 1200 {
        width = 854;
        height = 480;
    }
    // Below this the session is better served by change-triggered stills.
    if bitrate_kbps < 450 {
        return EncoderProfile {
            max_width: width,
            max_height: height,
            fps: 1,
            bitrate_kbps: 0,
            gop_frames: 1,
            still_image_mode: true,
        };
    }

    // Frame rate scales with the bitrate cap: roughly one 120 kbit/s worth
    // of bits per rendered frame, floored at 5 fps, under the link ceiling.
    let fps = (bitrate_kbps / 120).clamp(5, max_fps);
    EncoderProfile {
        max_width: width,
        max_height: height,
        fps,
        bitrate_kbps,
        gop_frames: fps * 2,
        still_image_mode: false,
    }
}

/// What the policy decided on this evaluation tick.
#[derive(Clone, Debug, PartialEq)]
pub struct PolicyDecision {
    /// Transport to switch to, or None to keep the current one.
    pub switch_to: Option<CommType>,
    /// Encoding parameters to (re)apply for the effective link.
    pub profile: EncoderProfile,
    /// Human-readable rationale for the log/UI.
    pub reason: String,
}

/// One evaluated link with its cost, kept for the decision string.
#[derive(Clone, Copy, Debug)]
struct ScoredLink {
    kind: CommType,
    cost: f64,
    metrics: LinkMetrics,
    measured: bool,
}

#[derive(Clone, Debug, Default)]
struct EngineState {
    current: Option<CommType>,
    degrade_streak: u32,
    last_switch_at: Option<Instant>,
}

/// Session-scoped fallback state. The FFI layer keeps one of these behind a
/// mutex and calls [`PolicyEngine::evaluate`] once per second.
#[derive(Debug, Default)]
pub struct PolicyEngine {
    state: EngineState,
}

impl PolicyEngine {
    pub fn new() -> Self {
        Self::default()
    }

    /// Current link as tracked by the engine (for cross-checking with the
    /// session the UI actually runs).
    pub fn current(&self) -> Option<CommType> {
        self.state.current
    }

    /// Forget all hysteresis state (new pairing, manual re-scan, restart).
    pub fn reset(&mut self) {
        self.state = EngineState::default();
    }

    /// Evaluate one tick of the fallback policy.
    ///
    /// * `current` — the transport the live session runs on.
    /// * `current_metrics` — its latest metrics (None when unknown).
    /// * `candidates` — every link the caller can start a session over,
    ///   ideally including `current` itself. `current` is only treated as
    ///   gone when it is listed explicitly as [`LinkState::Unavailable`].
    pub fn evaluate(
        &mut self,
        current: CommType,
        current_metrics: Option<&LinkMetrics>,
        candidates: &[(CommType, LinkState)],
    ) -> PolicyDecision {
        self.state.current = Some(current);

        let current_explicitly_unavailable = candidates
            .iter()
            .any(|(kind, state)| *kind == current && *state == LinkState::Unavailable);

        // Score every link the caller offers (Unavailable ones dropped).
        let mut scored: Vec<ScoredLink> = Vec::new();
        for (kind, state) in candidates {
            if *state == LinkState::Unavailable {
                continue;
            }
            let (metrics, measured) = match state {
                LinkState::Measured(metrics) if metrics.age_ms <= METRICS_STALE_MS => {
                    (*metrics, true)
                }
                _ => (prior_metrics(*kind), false),
            };
            scored.push(ScoredLink {
                cost: link_cost(*kind, &metrics),
                kind: *kind,
                metrics,
                measured,
            });
        }

        let current_entry = scored
            .iter()
            .find(|entry| entry.kind == current)
            .cloned()
            .unwrap_or_else(|| {
                // The running link was not listed at all; score it from the
                // metrics the caller hands us directly, or from priors.
                let (metrics, measured) = match current_metrics {
                    Some(metrics) if metrics.age_ms <= METRICS_STALE_MS => (*metrics, true),
                    _ => (prior_metrics(current), false),
                };
                ScoredLink {
                    cost: link_cost(current, &metrics),
                    kind: current,
                    metrics,
                    measured,
                }
            });

        let profile = profile_for_link(
            current,
            if current_entry.measured {
                current_entry.metrics.goodput_kbps
            } else {
                0.0
            },
        );

        if metrics_are_bad(current_metrics) {
            self.state.degrade_streak += 1;
        } else {
            self.state.degrade_streak = 0;
        }

        let Some(best) = scored
            .iter()
            .filter(|entry| entry.kind != current)
            .min_by(|a, b| {
                a.cost
                    .partial_cmp(&b.cost)
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .cloned()
        else {
            return PolicyDecision {
                switch_to: None,
                profile,
                reason: format!(
                    "no alternative link available (current {current:?} degraded {}/{} samples)",
                    self.state.degrade_streak, DEGRADE_SAMPLES_REQUIRED
                ),
            };
        };

        // The running transport is known dead: move immediately, dwell and
        // streaks do not protect a link that is not there.
        if current_explicitly_unavailable {
            self.commit_switch(best.kind);
            return PolicyDecision {
                switch_to: Some(best.kind),
                profile: profile_for_link(
                    best.kind,
                    if best.measured {
                        best.metrics.goodput_kbps
                    } else {
                        0.0
                    },
                ),
                reason: format!(
                    "current {current:?} is unavailable; switching to {best:?} (cost {:.0} vs {:.0})",
                    best.cost, current_entry.cost
                ),
            };
        }

        if self.state.degrade_streak < DEGRADE_SAMPLES_REQUIRED {
            return PolicyDecision {
                switch_to: None,
                profile,
                reason: format!(
                    "current {current:?} degraded {}/{DEGRADE_SAMPLES_REQUIRED} samples (cost {:.0}, best {best:?} {:.0})",
                    self.state.degrade_streak, current_entry.cost, best.cost
                ),
            };
        }

        let going_to_more_preferred = preference_rank(best.kind) < preference_rank(current);
        let margin = if going_to_more_preferred {
            SWITCH_BACK_MARGIN
        } else {
            DEMOTE_MARGIN
        };
        let dwell_open = self
            .state
            .last_switch_at
            .is_none_or(|at| at.elapsed() >= MIN_SWITCH_INTERVAL);

        if best.cost * (1.0 + margin) < current_entry.cost && dwell_open {
            self.commit_switch(best.kind);
            return PolicyDecision {
                switch_to: Some(best.kind),
                profile: profile_for_link(
                    best.kind,
                    if best.measured {
                        best.metrics.goodput_kbps
                    } else {
                        0.0
                    },
                ),
                reason: format!(
                    "switch {current:?} -> {best:?}: cost {:.0} beats {:.0} by more than {:.0} % after {} degraded samples",
                    best.cost,
                    current_entry.cost,
                    margin * 100.0,
                    self.state.degrade_streak
                ),
            };
        }

        PolicyDecision {
            switch_to: None,
            profile,
            reason: format!(
                "keep {current:?} (cost {:.0}, best {best:?} {:.0}, needed margin {:.0} %, dwell {})",
                current_entry.cost,
                best.cost,
                margin * 100.0,
                if dwell_open { "open" } else { "locked" }
            ),
        }
    }

    fn commit_switch(&mut self, kind: CommType) {
        self.state.current = Some(kind);
        self.state.last_switch_at = Some(Instant::now());
        self.state.degrade_streak = 0;
    }
}

/// True when the current link's own metrics look bad regardless of how the
/// alternatives score (the paper's per-link degradation trigger). Goodput
/// is deliberately not checked here: the encoding profile already adapts to
/// it, so "the pipe is smaller than hoped" is handled by rate control, not
/// by a transport switch — only latency spikes and loss count as pain.
fn metrics_are_bad(metrics: Option<&LinkMetrics>) -> bool {
    let Some(metrics) = metrics else {
        return false;
    };
    if metrics.age_ms > METRICS_STALE_MS {
        // No traffic and no stats: cannot judge, do not count a sample.
        return false;
    }
    metrics.loss_permille >= BAD_LOSS_PERMILLE || metrics.round_trip_ms >= BAD_ROUND_TRIP_MS
}

#[cfg(test)]
mod tests {
    use super::*;

    fn metrics(round_trip_ms: f64, goodput_kbps: f64, loss_permille: f64) -> LinkMetrics {
        LinkMetrics {
            round_trip_ms,
            jitter_ms: 10.0,
            goodput_kbps,
            loss_permille,
            frames_sent: 100,
            frames_failed: 0,
            age_ms: 100.0,
        }
    }

    #[test]
    fn prior_cost_ordering_is_usb_wifi_bluetooth() {
        let usb = link_cost(CommType::Usb, &prior_metrics(CommType::Usb));
        let wifi = link_cost(CommType::Wifi, &prior_metrics(CommType::Wifi));
        let bluetooth = link_cost(CommType::Bluetooth, &prior_metrics(CommType::Bluetooth));
        assert!(usb < wifi, "usb {usb} < wifi {wifi}");
        assert!(wifi < bluetooth, "wifi {wifi} < bt {bluetooth}");
    }

    #[test]
    fn keeps_current_link_when_it_is_the_best_option() {
        let mut engine = PolicyEngine::new();
        let candidates = vec![
            (
                CommType::Usb,
                LinkState::Measured(metrics(2.0, 25000.0, 0.0)),
            ),
            (
                CommType::Wifi,
                LinkState::Measured(metrics(20.0, 6000.0, 5.0)),
            ),
            (
                CommType::Bluetooth,
                LinkState::Measured(metrics(180.0, 900.0, 20.0)),
            ),
        ];
        for _ in 0..5 {
            let decision = engine.evaluate(
                CommType::Usb,
                Some(&metrics(2.0, 25000.0, 0.0)),
                &candidates,
            );
            assert_eq!(decision.switch_to, None);
        }
        assert_eq!(engine.current(), Some(CommType::Usb));
    }

    #[test]
    fn requires_consecutive_degraded_samples_before_switching() {
        let mut engine = PolicyEngine::new();
        let degraded = metrics(300.0, 1500.0, 80.0);
        let candidates = vec![
            (CommType::Wifi, LinkState::Measured(degraded)),
            (
                CommType::Usb,
                LinkState::Measured(metrics(2.0, 25000.0, 0.0)),
            ),
        ];
        // Samples 1 and 2: stay on Wi-Fi even though USB is far cheaper.
        let first = engine.evaluate(CommType::Wifi, Some(&degraded), &candidates);
        assert_eq!(first.switch_to, None);
        let second = engine.evaluate(CommType::Wifi, Some(&degraded), &candidates);
        assert_eq!(second.switch_to, None);
        // Sample 3: cross over to USB (the cost margin is enormous).
        let third = engine.evaluate(CommType::Wifi, Some(&degraded), &candidates);
        assert_eq!(third.switch_to, Some(CommType::Usb));
        assert_eq!(engine.current(), Some(CommType::Usb));
        // Profile after the switch targets USB capabilities.
        assert_eq!(third.profile.max_width, 1920);
    }

    #[test]
    fn never_switches_for_a_single_bad_sample() {
        let mut engine = PolicyEngine::new();
        let degraded = metrics(400.0, 900.0, 200.0);
        let candidates = vec![
            (CommType::Wifi, LinkState::Measured(degraded)),
            (
                CommType::Usb,
                LinkState::Measured(metrics(2.0, 25000.0, 0.0)),
            ),
        ];
        let decision = engine.evaluate(CommType::Wifi, Some(&degraded), &candidates);
        assert_eq!(decision.switch_to, None);
    }

    #[test]
    fn switches_immediately_when_current_link_is_unavailable() {
        let mut engine = PolicyEngine::new();
        let decision = engine.evaluate(
            CommType::Wifi,
            None,
            &[
                (CommType::Wifi, LinkState::Unavailable),
                (
                    CommType::Bluetooth,
                    LinkState::Measured(metrics(180.0, 900.0, 20.0)),
                ),
            ],
        );
        assert_eq!(decision.switch_to, Some(CommType::Bluetooth));
        assert_eq!(engine.current(), Some(CommType::Bluetooth));
        assert!(!decision.profile.still_image_mode);
        assert!(decision.profile.max_height <= 480);
    }

    #[test]
    fn dwell_time_blocks_a_switch_back() {
        let mut engine = PolicyEngine::new();
        let degraded_wifi = metrics(300.0, 1500.0, 80.0);
        let healthy_usb = metrics(2.0, 25000.0, 0.0);
        let candidates = vec![
            (CommType::Wifi, LinkState::Measured(degraded_wifi)),
            (CommType::Usb, LinkState::Measured(healthy_usb)),
        ];
        // The switch fires on the third consecutive degraded sample
        // (streak is incremented inside evaluate before the threshold check),
        // so only two priming calls precede the deciding evaluate.
        for _ in 0..2 {
            engine.evaluate(CommType::Wifi, Some(&degraded_wifi), &candidates);
        }
        let switched = engine.evaluate(CommType::Wifi, Some(&degraded_wifi), &candidates);
        assert_eq!(switched.switch_to, Some(CommType::Usb));

        // Now USB looks terrible and Wi-Fi looks merely bad; the margin
        // would allow a switch back but the 6 s dwell must hold it.
        let usb_bad = metrics(600.0, 500.0, 400.0);
        let candidates = vec![
            (CommType::Wifi, LinkState::Measured(degraded_wifi)),
            (CommType::Usb, LinkState::Measured(usb_bad)),
        ];
        for _ in 0..4 {
            let decision = engine.evaluate(CommType::Usb, Some(&usb_bad), &candidates);
            assert_eq!(
                decision.switch_to, None,
                "switch back inside the dwell window: {}",
                decision.reason
            );
        }
    }

    #[test]
    fn does_not_downgrade_to_bluetooth_just_because_wifi_is_degraded() {
        let mut engine = PolicyEngine::new();
        let degraded_wifi = metrics(150.0, 2000.0, 40.0);
        let candidates = vec![
            (CommType::Wifi, LinkState::Measured(degraded_wifi)),
            (
                CommType::Bluetooth,
                LinkState::Measured(metrics(180.0, 900.0, 20.0)),
            ),
        ];
        for _ in 0..6 {
            let decision = engine.evaluate(CommType::Wifi, Some(&degraded_wifi), &candidates);
            assert_eq!(
                decision.switch_to, None,
                "Bluetooth must stay a last resort: {}",
                decision.reason
            );
        }
    }

    #[test]
    fn profiles_cap_bitrate_at_measured_goodput() {
        let wifi_roomy = profile_for_link(CommType::Wifi, 8000.0);
        assert_eq!((wifi_roomy.max_width, wifi_roomy.max_height), (1920, 1080));
        assert_eq!(wifi_roomy.bitrate_kbps, 4500);
        let wifi_thin = profile_for_link(CommType::Wifi, 900.0);
        assert!(wifi_thin.bitrate_kbps <= 900);
        assert_eq!((wifi_thin.max_width, wifi_thin.max_height), (854, 480));
        let dead = profile_for_link(CommType::Bluetooth, 300.0);
        assert!(dead.still_image_mode);
        let bt = profile_for_link(CommType::Bluetooth, 1500.0);
        assert!(!bt.still_image_mode);
        assert!(bt.bitrate_kbps <= 1400);
        assert!(bt.max_height <= 480);
        assert!(bt.fps <= 15);
        let usb = profile_for_link(CommType::Usb, 0.0);
        assert_eq!((usb.max_width, usb.max_height), (1920, 1080));
        assert_eq!(usb.bitrate_kbps, 6000);
    }

    #[test]
    fn stale_measured_metrics_fall_back_to_priors() {
        let mut engine = PolicyEngine::new();
        let mut stale_usb = metrics(2.0, 25000.0, 0.0);
        stale_usb.age_ms = 60_000.0;
        let healthy_wifi = metrics(20.0, 6000.0, 5.0);
        let decision = engine.evaluate(
            CommType::Wifi,
            Some(&healthy_wifi),
            &[
                (CommType::Wifi, LinkState::Measured(healthy_wifi)),
                (CommType::Usb, LinkState::Measured(stale_usb)),
            ],
        );
        // Wi-Fi is healthy: no degraded samples, so USB priors alone must
        // not cause a switch.
        assert_eq!(decision.switch_to, None);
    }

    #[test]
    fn prior_usb_candidate_beats_degraded_wifi() {
        let mut engine = PolicyEngine::new();
        // Wi-Fi carries 1.5 Mbps but loses 4 % of frames: latency is fine,
        // the loss marks every sample degraded.
        let degraded_wifi = metrics(40.0, 1500.0, 40.0);
        let candidates = vec![
            (CommType::Wifi, LinkState::Measured(degraded_wifi)),
            (CommType::Usb, LinkState::Prior),
        ];
        let mut switched = None;
        for _ in 0..6 {
            let decision = engine.evaluate(CommType::Wifi, Some(&degraded_wifi), &candidates);
            if let Some(target) = decision.switch_to {
                switched = Some(target);
                break;
            }
        }
        // Prior (never measured) USB scores far cheaper than lossy Wi-Fi;
        // after three degraded samples the policy hands over.
        assert_eq!(switched, Some(CommType::Usb));
    }

    #[test]
    fn reset_clears_hysteresis() {
        let mut engine = PolicyEngine::new();
        engine.evaluate(
            CommType::Wifi,
            Some(&metrics(300.0, 100.0, 90.0)),
            &[(
                CommType::Wifi,
                LinkState::Measured(metrics(300.0, 100.0, 90.0)),
            )],
        );
        engine.reset();
        assert_eq!(engine.current(), None);
    }
}
