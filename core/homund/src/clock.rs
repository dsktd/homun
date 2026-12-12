//! The wall clock as time since the Unix epoch, in the three shapes the daemon uses.

use std::time::Duration;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

/// Time since the epoch (zero when the clock reads before it).
pub fn since_epoch() -> Duration {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default()
}

/// Whole seconds since the epoch.
pub fn secs() -> i64 {
    since_epoch().as_secs() as i64
}

/// Seconds since the epoch, with the fraction.
pub fn secs_f64() -> f64 {
    since_epoch().as_secs_f64()
}
