//! The host signer of askd's asks (design/ask, ALLOW-PLAN step 4): `neom sign`.
//!
//! askd's request socket has no answer verb, and its state is mounted read-only in the
//! containers. This program is the desktop's way to answer: it runs on the host, as the user,
//! shows one ask in a layer-shell popup and writes the verdict through `ask::Store::answer` on
//! askd's state directory, which only the host can write. Holding the Allow button is the
//! signature of the desktop cut; an Ed25519 device signature goes in front of `Store::answer`
//! when the phone arrives.
//!
//! What keeps a container from producing an allow, and where it is tested:
//!
//! - There is no command line, environment variable or file that answers: an allow exists only
//!   as the end of a hold in the popup (`sign::command`, `hold::Hold`).
//! - The signer refuses to run inside a container (`sign::container`), and a state directory it
//!   cannot write gives no verdict.
//! - Every string of an ask is the asking agent's. It is shown with hidden, bidirectional and
//!   unusual characters spelled out, and an ask that cannot be shown whole can only be denied
//!   (`text`, `sign::View`).
//! - The answer carries the hash of what was shown, so an ask that changed under the popup is
//!   refused by the store.
//! - The hold counts on the signer's own clock, from a press that began on the button after the
//!   popup had been up for `hold::ARM_MS`, and it ends when the button is let go or left.
//!
//! - A client of the compositor that may make input (virtual pointer or keyboard) could hold the
//!   button, so the containers get a filtered Wayland socket (`lib/wayland.nu`). The signer checks
//!   that itself and refuses when it does not hold (`guard`).

pub mod draw;
pub mod guard;
pub mod hold;
pub mod sign;
pub mod text;
pub mod ui;
