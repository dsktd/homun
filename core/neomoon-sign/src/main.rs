//! `neomoon-sign`: see the crate documentation (lib.rs) and docs/ask-sign.md.

use std::collections::HashSet;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command as Process;
use std::process::ExitCode;
use std::time::Duration;

use neomoon_core::ask::Ask;
use neomoon_core::ask::Store;
use neomoon_core::clock;
use neomoon_sign::draw::Painter;
use neomoon_sign::guard::Paths;
use neomoon_sign::guard::refusal;
use neomoon_sign::sign::Choice;
use neomoon_sign::sign::Command;
use neomoon_sign::sign::View;
use neomoon_sign::sign::answer;
use neomoon_sign::sign::command;
use neomoon_sign::sign::container;
use neomoon_sign::ui::Outcome;
use neomoon_sign::ui::popup;

/// How often `watch` looks for a new ask.
const WATCH: Duration = Duration::from_millis(300);

/// The monospace font: `NEOMOON_SIGN_FONT`, else the one the package was built with, else what
/// fontconfig names.
fn font() -> Result<Painter, String> {
    let path = std::env::var_os("NEOMOON_SIGN_FONT")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| option_env!("NEOMOON_SIGN_FONT_DEFAULT").map(PathBuf::from))
        .or_else(|| {
            let out = Process::new("fc-match").args(["-f", "%{file}", "monospace"]).output().ok()?;
            Some(PathBuf::from(String::from_utf8(out.stdout).ok()?.trim())).filter(|p| p.is_file())
        })
        .ok_or("no font: set NEOMOON_SIGN_FONT to a monospace .ttf")?;
    let bytes = std::fs::read(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    Painter::new(&bytes).map_err(|e| format!("{}: {e}", path.display()))
}

/// Why no ask may be answered now (`guard`): a container could make input on this desktop, or
/// that cannot be checked.
fn unguarded() -> Option<String> {
    match Paths::from_env(&|k| std::env::var(k).ok()) {
        Some(paths) => refusal(&paths),
        None => Some("XDG_RUNTIME_DIR or HOME is not set: cannot check the containers' Wayland socket".into()),
    }
}

/// Shows one ask and writes what the user chose. Whether it is done with (false: put off, or
/// refused by the store, so `watch` leaves it alone).
fn show(
    store: &Store,
    ask: Ask,
    painter: &mut Painter,
) -> Result<bool, String> {
    if let Some(why) = unguarded() {
        return Err(why);
    }
    let view = View::new(ask, &|c| painter.has_glyph(c));
    let id = view.ask().id.clone();
    match popup(store, &view, painter, &clock::secs).map_err(|e| format!("popup: {e}"))? {
        // The socket may have changed while the popup was up: an allow is checked once more.
        Outcome::Chose(Choice::Allow) if unguarded().is_some() => return Err(unguarded().unwrap_or_default()),
        Outcome::Chose(choice) => match answer(store, &view, choice, clock::secs()) {
            Ok(verdict) => println!("{id}: {}", verdict.choice),
            // Refused by the store: leave it to the terminal prompt, and do not show it again.
            Err(why) => {
                eprintln!("neomoon-sign: {id}: no verdict: {why:?}");
                return Ok(false);
            }
        },
        Outcome::Later => return Ok(false),
        Outcome::Gone => {}
    }
    Ok(true)
}

fn run(
    store: &Store,
    cmd: Command,
) -> Result<(), String> {
    let mut painter = font()?;
    match cmd {
        Command::One(id) => {
            let ask = store.get(&id).ok_or(format!("no such ask: {id}"))?;
            show(store, ask, &mut painter).map(|_| ())
        }
        Command::Watch => {
            // Asks the user put off or the store refused: not shown again by this run.
            let mut later = HashSet::new();
            loop {
                let next = store.pending(clock::secs()).into_iter().find(|ask| !later.contains(&ask.id));
                match next {
                    Some(ask) => {
                        let id = ask.id.clone();
                        match show(store, ask, &mut painter) {
                            Ok(true) => {}
                            Ok(false) => {
                                later.insert(id);
                            }
                            // No compositor right now: the terminal prompt stays; try again later.
                            Err(e) => {
                                eprintln!("neomoon-sign: {id}: {e}");
                                std::thread::sleep(Duration::from_secs(5));
                            }
                        }
                    }
                    None => std::thread::sleep(WATCH),
                }
            }
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = match command(&args) {
        Ok(cmd) => cmd,
        Err(usage) => {
            eprint!("{usage}");
            return ExitCode::from(2);
        }
    };
    if let Some(why) = container(Path::new("/"), &|k| std::env::var(k).ok()) {
        eprintln!("neomoon-sign: this is a container ({why}): asks are answered on the host only");
        return ExitCode::from(3);
    }
    if let Some(why) = unguarded() {
        eprintln!("neomoon-sign: refusing to answer asks: {why}. See docs/ask-sign.md (`neom doctor`, row neomoon.wayland)");
        return ExitCode::from(4);
    }
    match run(&Store::from_env(), cmd) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("neomoon-sign: {e}");
            ExitCode::FAILURE
        }
    }
}
