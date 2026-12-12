//! `homund session`: how a role's claude runs, started, compacted, rotated and recycled, for both
//! kinds of session. It replaces four scripts of `container/`, one verb each, with the same files,
//! markers and environment, so a role switches between them by `session.impl` alone:
//!
//! - `broker <dir> [claude args]`: a headless `claude -p` on stream-json (container/session-broker)
//! - `relay <cmd> [args]`: an interactive claude on a pty that types `/compact` when the user's
//!   Emacs asks (container/compact-relay)
//! - `rotate plan|start ...`: a fresh session seeded from an outgrown transcript
//!   (container/session-rotate)
//! - `recycle <role> [idle [min]]`: end an idle side role's claude so it starts fresh
//!   (container/role-recycle)

pub mod broker;
pub mod caps;
pub mod docs;
pub mod past;
pub mod recycle;
pub mod relay;
pub mod rotate;
pub mod safe;
pub mod shim;
pub mod state;

use std::fs;
use std::io::Read;
use std::process::ExitCode;

pub const HELP: &str = "\
homund session <verb>: start, compact, rotate and recycle a role's session
  broker <dir> [claude args...]   a headless claude -p on stream-json, restarted on exit
  relay <cmd> [args...]           an interactive claude on a pty, /compact typed for Emacs
  rotate plan [<session>] [transcript <file>] [threshold <mb>] [turns <n>] [show]
  rotate start <session>          seed and pin a new session when the transcript outgrew
  recycle <role> [idle [min]]     end an idle side role's claude so its next start is fresh
  docs [<dir>]                    serve the tasks and inbox documents on <dir>/<name>.sock (shim form, read only)
  follow <role> [<stream dir>]    serve a role's shim.sock read only by following its journal (no broker needed)
  tap <role|socket> [verify [<s>]] print a broker's shim socket as JSON lines; verify replays against a snapshot
  op <role|socket> say <text>|interrupt|background|stop <agent>|rewind <block>|approve <id>|deny <id> [<msg>]  send one input op, print its ack
  help                            this text";

pub fn run(args: &[String]) -> ExitCode {
    let rest = args.get(1..).unwrap_or_default();
    match args.first().map(String::as_str) {
        Some("broker") => broker::main(rest),
        Some("relay") => relay::main(rest),
        Some("rotate") => rotate::main(rest),
        Some("recycle") => recycle::main(rest),
        Some("docs") => docs::main(rest),
        Some("follow") => shim::follow(rest),
        Some("tap") => shim::tap(rest),
        Some("op") => shim::op(rest),
        Some("schema") if rest.first().map(String::as_str) == Some("session") => {
            println!("{}", serde_json::to_string_pretty(&state::schema()).unwrap_or_default());
            ExitCode::SUCCESS
        }
        Some("help") => {
            println!("{HELP}");
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("{HELP}");
            ExitCode::from(2)
        }
    }
}

/// Replace `path` atomically without following a symlink.
pub use safe::write_atomic;
pub use safe::write_atomic_mode;

/// A random (version 4) UUID, as Python's uuid4 prints it.
pub fn uuid4() -> String {
    let mut b = [0u8; 16];
    if fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut b))
        .is_err()
    {
        let t = crate::clock::since_epoch().as_nanos()
            ^ u128::from(std::process::id()) << 64;
        b = t.to_le_bytes();
    }
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    )
}

pub use crate::clock::secs_f64 as now;

pub fn home() -> std::path::PathBuf {
    std::env::var_os("HOME").unwrap_or_default().into()
}

/// The first `n` characters of `s`.
pub fn cut(
    s: &str,
    n: usize,
) -> &str {
    s.char_indices().nth(n).map_or(s, |(i, _)| &s[..i])
}
