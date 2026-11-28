use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::RingClock;

const MINUTE: i64 = 60;
const QUIET_SPAN: i64 = 20 * MINUTE;
const QUIET_MAX_GAP: i64 = 5 * MINUTE;
const FRESHNESS: i64 = 7 * MINUTE;
const ACTIVE_SPAN: i64 = 2 * MINUTE;
const ACTIVE_MAX_GAP: i64 = 3 * MINUTE;
const ACTIVE_FRESHNESS: i64 = 3 * MINUTE;
const ASLEEP_MAX_GAP: i64 = 5 * MINUTE;

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Movement {
    Quiet,
    Moderate,
    Active,
}

pub(crate) fn evidence(events: &[(i64, u8, String, i64)], clock: &RingClock, now: i64) -> Value {
    let mut movement = BTreeMap::<i64, (Movement, i64)>::new();
    let mut ring_states = BTreeMap::<i64, (bool, i64)>::new();
    let mut nocturnal_temperature = false;
    for (ds, tag, payload, captured) in events {
        if !matches!(tag, 0x47 | 0x6a | 0x75) || *captured < now - QUIET_SPAN - 2 * FRESHNESS {
            continue;
        }
        let resolved = clock.resolve(*ds, *captured);
        if !resolved.source.is_dated() || !resolved.unix.is_finite() || resolved.unix <= 0.0 {
            continue;
        }
        let at = resolved.unix.floor() as i64;
        let age = now - at;
        if !(0..=QUIET_SPAN + FRESHNESS).contains(&age) {
            continue;
        }
        let Ok(value) = serde_json::from_str::<Value>(payload) else {
            continue;
        };
        let minute = at.div_euclid(MINUTE);
        if let Some(level) = classify_movement(*tag, &value) {
            let sample = (level, at);
            movement
                .entry(minute)
                .and_modify(|previous| *previous = (*previous).max(sample))
                .or_insert(sample);
        }
        if *tag == 0x6a && age <= FRESHNESS + ASLEEP_MAX_GAP {
            if let Some(state) = value["sleep_state"].as_i64() {
                let asleep = state == 1
                    && value["average_hr"]
                        .as_f64()
                        .is_some_and(|bpm| (25.0..=150.0).contains(&bpm));
                ring_states
                    .entry(minute)
                    .and_modify(|(previously_asleep, latest)| {
                        *previously_asleep &= asleep;
                        *latest = (*latest).max(at);
                    })
                    .or_insert((asleep, at));
            }
        }
        if *tag == 0x75 && age <= FRESHNESS {
            nocturnal_temperature |= value["temps_c"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_f64)
                .any(|temperature| (20.0..=45.0).contains(&temperature));
        }
    }

    let motion = if recent_motion_run(
        &movement,
        now,
        Movement::Active,
        (3, ACTIVE_SPAN, ACTIVE_MAX_GAP, ACTIVE_FRESHNESS),
    ) {
        "active"
    } else if recent_motion_run(
        &movement,
        now,
        Movement::Quiet,
        (5, QUIET_SPAN, QUIET_MAX_GAP, FRESHNESS),
    ) {
        "quiet"
    } else {
        "unknown"
    };
    let mut states = ring_states.values().rev();
    let asleep = states.next().is_some_and(|&(asleep, latest)| {
        asleep
            && now - latest <= FRESHNESS
            && states
                .take_while(|&&(asleep, at)| asleep && latest - at <= ASLEEP_MAX_GAP)
                .any(|&(_, at)| latest - at >= MINUTE)
    });
    json!({
        "evaluated_unix": now,
        "motion": motion,
        "ring_state": if asleep { "asleep" } else { "unknown" },
        "nocturnal_temperature": nocturnal_temperature,
    })
}

fn classify_movement(tag: u8, value: &Value) -> Option<Movement> {
    let (amount, high) = match tag {
        0x47 => (
            value["motion_seconds"]
                .as_u64()
                .filter(|value| *value <= 31)?,
            10,
        ),
        0x6a => (
            value["motion_count"]
                .as_u64()
                .filter(|value| *value < 120)?,
            15,
        ),
        _ => return None,
    };
    Some(if amount <= 3 {
        Movement::Quiet
    } else if amount >= high {
        Movement::Active
    } else {
        Movement::Moderate
    })
}

fn recent_motion_run(
    movement: &BTreeMap<i64, (Movement, i64)>,
    now: i64,
    expected: Movement,
    (minimum_samples, minimum_span, max_gap, freshness): (usize, i64, i64, i64),
) -> bool {
    let Some(&(level, latest)) = movement.values().next_back() else {
        return false;
    };
    if level != expected || now - latest > freshness {
        return false;
    }
    let mut previous = latest;
    for (index, &(level, at)) in movement.values().rev().skip(1).enumerate() {
        if level != expected || previous - at > max_gap {
            break;
        }
        if index + 2 >= minimum_samples && latest - at >= minimum_span {
            return true;
        }
        previous = at;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_800_000_000;
    const ANCHOR: i64 = NOW - 90 * MINUTE;

    fn record(at: i64, tag: u8, payload: Value) -> (i64, u8, String, i64) {
        ((at - ANCHOR) * 10, tag, payload.to_string(), at + 10)
    }

    fn evaluate(mut events: Vec<(i64, u8, String, i64)>) -> Value {
        events.push(record(ANCHOR, 0x42, json!({"unix_time": ANCHOR})));
        events.sort_by_key(|row| row.3);
        let clock = RingClock::from_events(&events);
        evidence(&events, &clock, NOW)
    }

    fn movement(ages_minutes: &[i64], seconds: u64) -> Vec<(i64, u8, String, i64)> {
        ages_minutes
            .iter()
            .map(|age| record(NOW - age * MINUTE, 0x47, json!({"motion_seconds": seconds})))
            .collect()
    }

    #[test]
    fn quiet_requires_covered_recent_movement_and_does_not_infer_asleep() {
        let mut events = movement(&[24, 19, 14, 9, 4], 2);
        events.push(record(NOW - 30, 0x53, json!({"state": 0})));
        let result = evaluate(events.clone());
        assert_eq!(
            result,
            json!({
                "evaluated_unix": NOW,
                "motion": "quiet",
                "ring_state": "unknown",
                "nocturnal_temperature": false,
            })
        );
        events.remove(2);
        assert_eq!(evaluate(events)["motion"], "unknown");
        assert_eq!(
            evaluate(movement(&[25, 24, 23, 22, 21, 20, 4], 0))["motion"],
            "unknown"
        );
    }

    #[test]
    fn stale_future_and_unanchored_rows_cannot_be_positive_evidence() {
        let mut events = movement(&[34, 29, 24, 19, 14, 9], 1);
        events.extend([
            record(NOW - 8 * MINUTE, 0x75, json!({"temps_c": [33.5]})),
            record(NOW + MINUTE, 0x75, json!({"temps_c": [33.5]})),
            record(NOW - MINUTE, 0x46, json!({"temps_c": [33.5]})),
        ]);
        let result = evaluate(events);
        assert_eq!(result["motion"], "unknown");
        assert_eq!(result["nocturnal_temperature"], false);

        let no_anchor = movement(&[24, 19, 14, 9, 4], 0);
        let clock = RingClock::from_events(&no_anchor);
        assert_eq!(evidence(&no_anchor, &clock, NOW)["motion"], "unknown");
    }

    #[test]
    fn repeats_and_brief_rollovers_do_not_count_as_sustained_wake_movement() {
        assert_eq!(evaluate(movement(&[3, 2, 1], 12))["motion"], "active");
        assert_eq!(evaluate(movement(&[3, 2, 1, 1], 2))["motion"], "unknown");
        assert_eq!(evaluate(movement(&[2, 1, 1], 25))["motion"], "unknown");
        assert_eq!(evaluate(movement(&[5, 4, 3], 12))["motion"], "active");
        assert_eq!(evaluate(movement(&[6, 5, 4], 12))["motion"], "unknown");
    }

    #[test]
    fn asleep_requires_fresh_distinct_sleep_windows_and_temperature_is_separate() {
        let asleep = |age| {
            record(
                NOW - age * MINUTE,
                0x6a,
                json!({"sleep_state": 1, "average_hr": 54, "motion_count": 2}),
            )
        };
        let first = asleep(5);
        let recent = asleep(2);
        assert_eq!(
            evaluate(vec![recent.clone(), recent.clone()])["ring_state"],
            "unknown"
        );
        assert_eq!(
            evaluate(vec![asleep(10), asleep(8)])["ring_state"],
            "unknown"
        );
        let result = evaluate(vec![
            first.clone(),
            recent.clone(),
            record(NOW - 5, 0x75, json!({"temps_c": [0.0, 33.5]})),
        ]);
        assert_eq!(result["ring_state"], "asleep");
        assert_eq!(result["motion"], "unknown");
        assert_eq!(result["nocturnal_temperature"], true);

        let conflicting = record(NOW - 2 * MINUTE + 15, 0x6a, json!({"sleep_state": 2}));
        assert_eq!(
            evaluate(vec![first.clone(), recent.clone(), conflicting])["ring_state"],
            "unknown"
        );
        let intermediate = record(
            NOW - 2 * MINUTE - 30,
            0x6a,
            json!({"sleep_state": 1, "average_hr": 54}),
        );
        assert_eq!(
            evaluate(vec![first, intermediate, recent])["ring_state"],
            "asleep"
        );
    }
}
