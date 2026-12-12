//! The scheduler's forecast alarms (`ResetAlarms` in container/services/scheduler/serve.py): the
//! burn-7d alarm of every 7d reset the forecast shows, decided once, when its reset is first seen, and kept in the state file as `{"<reset epoch>": {"<alarm>": at|null}}`.

use std::collections::BTreeMap;

use serde_json::Map;
use serde_json::Value;

const BURN7_BEFORE: i64 = 4500; // 75 minutes
const BURN7_MIN_AWAY: i64 = 4800; // 80 minutes
const SAME_RESET: i64 = 600; // resets this close are one reset
/// A forecast alarm found this late (the service was down) is dropped, not fired.
pub const LATE: i64 = 600;
/// burn-7d only while the week is projected under this at its reset.
pub const BURN7_UNDER: f64 = 97.0;
pub const NAMES: [&str; 1] = ["burn-7d"];

#[derive(Default)]
pub struct ResetAlarms {
    resets: BTreeMap<i64, BTreeMap<String, Option<i64>>>,
}

impl ResetAlarms {
    pub fn from_json(saved: Option<&Value>) -> Self {
        let mut resets = BTreeMap::new();
        for (key, plan) in saved.and_then(Value::as_object).into_iter().flatten() {
            let Ok(reset) = key.parse::<i64>() else {
                continue;
            };
            // alarm names retired since (burn-5h, window-open) are dropped
            let plan = plan
                .as_object()
                .into_iter()
                .flatten()
                .filter(|(name, _)| NAMES.contains(&name.as_str()))
                .map(|(name, at)| (name.to_owned(), at.as_i64()));
            resets.insert(reset, plan.collect());
        }
        Self { resets }
    }

    pub fn to_json(&self) -> Value {
        let map: Map<String, Value> = self
            .resets
            .iter()
            .map(|(reset, plan)| (reset.to_string(), serde_json::json!(plan)))
            .collect();
        Value::Object(map)
    }

    /// Learn the 7d reset from the forecast; burn-7d is planned only if there is time.
    pub fn observe(
        &mut self,
        resets_at: i64,
        now: i64,
    ) {
        if resets_at <= now {
            return;
        }
        let key = self
            .resets
            .keys()
            .copied()
            .find(|k| (resets_at - k).abs() < SAME_RESET)
            .unwrap_or(resets_at);
        let plan = self.resets.entry(key).or_default();
        if plan.contains_key("burn-7d") {
            return;
        }
        plan.insert(
            "burn-7d".into(),
            (key - now > BURN7_MIN_AWAY).then(|| key - BURN7_BEFORE),
        );
        self.resets.retain(|k, _| *k >= now - 86400);
    }

    /// `(name, at, reset)` not yet fired, soonest first.
    pub fn pending(&self) -> Vec<(String, i64, i64)> {
        let mut found: Vec<_> = self
            .resets
            .iter()
            .flat_map(|(reset, plan)| {
                plan.iter()
                    .filter_map(|(name, at)| Some((name.clone(), (*at)?, *reset)))
            })
            .collect();
        found.sort_by_key(|(_, at, _)| *at);
        found
    }

    pub fn finish(
        &mut self,
        name: &str,
        reset: i64,
    ) {
        if let Some(plan) = self.resets.get_mut(&reset) {
            plan.insert(name.to_owned(), None);
        }
    }
}

/// A forecast number as Python's f-string shows it ("?" when it is missing).
fn show(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(v) if !v.is_null() => v.to_string(),
        _ => "?".into(),
    }
}

/// The message of the burn-7d alarm.
pub fn message(fc: &Value) -> String {
    let burn = &fc["burn"];
    format!(
        "burn-7d: about 75 minutes to the 7d reset: pick items from \
         `tracker list tag burn` by their properties, within {} points and {} slots",
        show(burn.get("points")),
        show(burn.get("slots"))
    )
}

/// Whether the due burn-7d alarm may be sent: a burn budget of at least one point and a week
/// projected under BURN7_UNDER.
pub fn allowed(fc: &Value) -> bool {
    let num = |p: &str| fc.pointer(p).and_then(Value::as_f64);
    num("/burn/points").unwrap_or(0.0) >= 1.0
        && num("/seven_day/projected_at_reset").is_some_and(|p| p < BURN7_UNDER)
}
