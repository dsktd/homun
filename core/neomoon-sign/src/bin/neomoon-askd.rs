//! `neomoon-askd [<socket>]`: askd, the verifier of permission asks, under a name of its own for
//! the host's user unit `neomoon-ask`. It is the session daemon's `ask serve` (the same code,
//! `neomoon_core::askd`), shipped with the signer because both are the host half of an allow and
//! neither is in the image.

use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = vec!["serve".to_string()];
    args.extend(std::env::args().skip(1));
    if args.len() > 2 || args.get(1).is_some_and(|a| a.starts_with('-')) {
        eprintln!("usage: neomoon-askd [<socket>]");
        return ExitCode::from(2);
    }
    neomoon_core::askd::run(&args)
}
