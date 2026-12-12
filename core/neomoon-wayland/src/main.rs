//! neomoon-wayland: a Wayland socket for the containers that the compositor treats as sandboxed.
//!
//!   neomoon-wayland serve <socket> [<app-id>]   listen on <socket> until the compositor goes away
//!   neomoon-wayland probe                       exit 0 when the compositor can do that, 3 when not
//!
//! Both talk to the compositor of $WAYLAND_DISPLAY. `serve` hands it a listening socket through
//! `wp_security_context_v1` (sandbox engine "podman"): a client that connects there is restricted,
//! and a compositor that has the protocol hides its privileged globals from it (virtual pointer and
//! keyboard, screen copy, input method, session lock ...). The compositor accepts on the socket for
//! as long as this process lives: it holds the write end of the pipe whose read end the compositor
//! watches. Clients that are connected stay connected after that.
//!
//! Exit codes: 3 the compositor has no `wp_security_context_manager_v1` (nothing is created: the
//! caller gives the containers no socket), 2 usage, 1 anything else, the compositor's exit included.

use std::fs;
use std::io;
use std::os::fd::AsFd;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::path::PathBuf;
use std::process::ExitCode;

use wayland_client::Connection;
use wayland_client::Dispatch;
use wayland_client::EventQueue;
use wayland_client::QueueHandle;
use wayland_client::delegate_noop;
use wayland_client::globals::GlobalList;
use wayland_client::globals::GlobalListContents;
use wayland_client::globals::registry_queue_init;
use wayland_client::protocol::wl_registry::WlRegistry;
use wayland_protocols::wp::security_context::v1::client::wp_security_context_manager_v1::WpSecurityContextManagerV1;
use wayland_protocols::wp::security_context::v1::client::wp_security_context_v1::WpSecurityContextV1;

const USAGE: &str = "usage: neomoon-wayland serve <socket> [<app-id>] | probe";
const ENGINE: &str = "podman";
const APP_ID: &str = "neomoon";
const NO_PROTOCOL: u8 = 3;

/// Why there is no socket: each is one exit code.
enum Failure {
    /// The compositor does not offer `wp_security_context_manager_v1`.
    NoProtocol,
    Other(String),
}

impl<E: std::error::Error> From<E> for Failure {
    fn from(err: E) -> Self {
        Failure::Other(err.to_string())
    }
}

struct State;

delegate_noop!(State: WpSecurityContextManagerV1);
delegate_noop!(State: WpSecurityContextV1);

impl Dispatch<WlRegistry, GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &WlRegistry,
        _: <WlRegistry as wayland_client::Proxy>::Event,
        _: &GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

/// The compositor's globals, and its security context manager when it has one.
fn connect() -> Result<(GlobalList, EventQueue<State>, WpSecurityContextManagerV1), Failure> {
    let connection = Connection::connect_to_env()?;
    let (globals, queue) = registry_queue_init::<State>(&connection)?;
    let manager = globals
        .bind(&queue.handle(), 1..=1, ())
        .map_err(|_| Failure::NoProtocol)?;
    Ok((globals, queue, manager))
}

/// Listens on `socket` as a restricted entrance to the compositor, until the compositor is gone.
fn serve(
    socket: &Path,
    app_id: &str,
) -> Result<(), Failure> {
    let (_globals, mut queue, manager) = connect()?;

    // Bound beside the final name and renamed into place only once the compositor has taken it: a
    // socket a client can see is one that answers.
    let partial = PathBuf::from(format!("{}.{}", socket.display(), std::process::id()));
    let _ = fs::remove_file(&partial);
    let listener = UnixListener::bind(&partial)?;
    let (closed, open) = io::pipe()?;

    let context = manager.create_listener(listener.as_fd(), closed.as_fd(), &queue.handle(), ());
    context.set_sandbox_engine(ENGINE.into());
    context.set_app_id(app_id.into());
    context.commit();
    context.destroy();
    let taken = queue.roundtrip(&mut State);
    drop(closed);
    if let Err(err) = taken {
        let _ = fs::remove_file(&partial);
        return Err(err.into());
    }
    let inode = fs::metadata(&partial)?.ino();
    drop(listener);
    fs::rename(&partial, socket)?;
    eprintln!(
        "neomoon-wayland: {} is a {ENGINE} security context ({app_id})",
        socket.display()
    );

    let gone = loop {
        if let Err(err) = queue.blocking_dispatch(&mut State) {
            break err;
        }
    };
    // Nobody accepts on it any more; leave a socket that a later run put there alone
    if fs::metadata(socket).is_ok_and(|m| m.ino() == inode) {
        let _ = fs::remove_file(socket);
    }
    drop(open);
    Err(Failure::Other(format!("the compositor went away: {gone}")))
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args[..] {
        ["serve", socket] => serve(Path::new(socket), APP_ID),
        ["serve", socket, app_id] => serve(Path::new(socket), app_id),
        ["probe"] => connect().map(|_| ()),
        _ => {
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(Failure::NoProtocol) => {
            eprintln!(
                "neomoon-wayland: the compositor has no wp_security_context_manager_v1: no filtered socket"
            );
            ExitCode::from(NO_PROTOCOL)
        }
        Err(Failure::Other(why)) => {
            eprintln!("neomoon-wayland: {why}");
            ExitCode::FAILURE
        }
    }
}
