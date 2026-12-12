//! Hold to confirm: the state of the Allow button. Times are milliseconds of the signer's own
//! monotonic clock, never the time an input event carries.

/// How long after the popup appears a press is ignored: a click already on its way (to the
/// window below, or a double click) must not land on Allow.
pub const ARM_MS: u64 = 1200;
/// How long the button is held for an allow.
pub const HOLD_MS: u64 = 1500;

pub struct Hold {
    shown: u64,
    down: Option<u64>,
}

impl Hold {
    /// The button of a popup that appeared at `now`.
    pub fn new(now: u64) -> Self {
        Self { shown: now, down: None }
    }

    /// A button press at `now`, on the Allow button or not. A press before the popup is armed
    /// starts nothing, and stays nothing however long it is held.
    pub fn press(
        &mut self,
        now: u64,
        on_allow: bool,
    ) {
        self.down = (on_allow && now >= self.shown + ARM_MS).then_some(now);
    }

    /// The button was let go, or the pointer left the Allow button or the popup.
    pub fn cancel(&mut self) {
        self.down = None;
    }

    /// How much of the hold is done at `now`, 0 to 1.
    pub fn progress(
        &self,
        now: u64,
    ) -> f32 {
        self.down
            .map_or(0.0, |down| (now.saturating_sub(down) as f32 / HOLD_MS as f32).min(1.0))
    }

    /// Whether the hold is complete at `now`.
    pub fn confirmed(
        &self,
        now: u64,
    ) -> bool {
        self.down.is_some_and(|down| now.saturating_sub(down) >= HOLD_MS)
    }
}

#[cfg(test)]
mod test {
    use super::*;

    #[test]
    fn test_a_full_hold_confirms() {
        let mut h = Hold::new(0);
        h.press(ARM_MS, true);
        assert!(!h.confirmed(ARM_MS));
        assert!(!h.confirmed(ARM_MS + HOLD_MS - 1));
        assert!((h.progress(ARM_MS + HOLD_MS / 2) - 0.5).abs() < 0.01);
        assert!(h.confirmed(ARM_MS + HOLD_MS));
    }

    #[test]
    fn test_a_click_does_not_confirm() {
        // Press and release, as fast or as often as an injected click stream likes.
        let mut h = Hold::new(0);
        for i in 0..1000 {
            let t = ARM_MS + i * 10;
            h.press(t, true);
            assert!(!h.confirmed(t + 9));
            h.cancel();
            assert!(!h.confirmed(t + HOLD_MS * 2), "a released button never confirms");
        }
    }

    #[test]
    fn test_a_press_before_the_popup_is_armed_never_counts() {
        let mut h = Hold::new(5000);
        h.press(5000 + ARM_MS - 1, true);
        assert!(!h.confirmed(5000 + ARM_MS + HOLD_MS * 10), "held since before arming");
        assert_eq!(h.progress(5000 + ARM_MS + HOLD_MS), 0.0);
        // Letting go and pressing again, once armed, is a real hold.
        h.cancel();
        h.press(5000 + ARM_MS, true);
        assert!(h.confirmed(5000 + ARM_MS + HOLD_MS));
    }

    #[test]
    fn test_only_the_allow_button_counts() {
        let mut h = Hold::new(0);
        h.press(ARM_MS, false);
        assert!(!h.confirmed(ARM_MS + HOLD_MS));
        // A hold that leaves the button starts over.
        h.press(ARM_MS, true);
        h.cancel();
        h.press(ARM_MS + HOLD_MS - 1, true);
        assert!(!h.confirmed(ARM_MS + HOLD_MS));
    }

    #[test]
    fn test_a_clock_that_goes_back_does_not_confirm() {
        let mut h = Hold::new(0);
        h.press(ARM_MS + 100, true);
        assert!(!h.confirmed(0));
        assert_eq!(h.progress(0), 0.0);
    }
}
