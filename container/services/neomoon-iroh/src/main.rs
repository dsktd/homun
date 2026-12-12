//! neomoon-iroh: the Neomoon gateway for remote clients that reach it over iroh, where the iroh
//! connection is the authentication (docs/iroh-tunnel.md). It speaks dumbpipe's protocol, so the
//! client side is a stock `dumbpipe connect-tcp <ticket>` run with a fixed IROH_SECRET.
//!
//! Run in the service directory, which holds:
//!
//!   secret    this node's key (0600, made on the first run), so its id and ticket never change
//!   ticket    what the client's dumbpipe takes: this node's id and relay, no secret
//!   node-id   this node's id
//!   allowed   the clients, one a line: `<node id> <device> [readonly] [secrets] [approve] [alarms]`
//!
//! A node whose id is not in `allowed` is refused when its handshake ends, before any stream. An
//! allowed one is that device: each of its streams goes to the gateway's tunnel socket behind a
//! line naming the device, which the gateway trusts instead of a key. `allowed` is read again for
//! every connection and every few seconds while a stream is open, so removing a line ends that
//! device's streams. Nothing else is reachable through this node.
//!
//!   neomoon-iroh        serve
//!   neomoon-iroh id     print this node's id (making the key when there is none)

use std::{
    env, fs,
    io::Write,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    str::FromStr,
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use iroh::{
    Endpoint, EndpointAddr, EndpointId, SecretKey,
    endpoint::{AfterHandshakeOutcome, Connection, EndpointHooks, VarInt, presets},
};
use iroh_tickets::endpoint::EndpointTicket;
use tokio::{
    io::{AsyncWriteExt, copy},
    net::UnixStream,
    time::{sleep, timeout},
};

/// dumbpipe's ALPN and the bytes its connecting side sends first.
const ALPN: &[u8] = b"DUMBPIPEV0";
const HANDSHAKE: [u8; 5] = *b"hello";
const FLAGS: [&str; 4] = ["readonly", "secrets", "approve", "alarms"];
const REFUSED: u32 = 403;

/// The allowlist file. It is read on every question, so an edit applies at once.
#[derive(Debug)]
struct Allowed(PathBuf);

/// The gateway's device name: `[a-z0-9][a-z0-9-]{0,31}`.
fn device_name(s: &str) -> bool {
    let ok = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit();
    (1..=32).contains(&s.len()) && s.starts_with(ok) && s.chars().all(|c| ok(c) || c == '-')
}

/// One line of the allowlist as (node id, "<device> <flags>"), the flags joined by commas or `-`.
fn parse_line(line: &str) -> Result<Option<(EndpointId, String)>> {
    let line = line.split('#').next().unwrap_or("");
    let mut words = line.split_whitespace();
    let Some(id) = words.next() else {
        return Ok(None);
    };
    let id = EndpointId::from_str(id).ok().context("bad node id")?;
    let name = words.next().context("no device name")?;
    ensure!(device_name(name), "bad device name {name:?}");
    let flags: Vec<&str> = words.collect();
    if let Some(bad) = flags.iter().find(|f| !FLAGS.contains(f)) {
        bail!("unknown flag {bad:?}");
    }
    let flags = if flags.is_empty() {
        "-".to_owned()
    } else {
        flags.join(",")
    };
    Ok(Some((id, format!("{name} {flags}"))))
}

impl Allowed {
    /// The "<device> <flags>" of the node ID, or None when no good line names it.
    fn device(&self, id: &EndpointId) -> Option<String> {
        let text = fs::read_to_string(&self.0).ok()?;
        for (n, line) in text.lines().enumerate() {
            match parse_line(line) {
                Ok(Some((allowed, device))) if allowed == *id => return Some(device),
                Ok(_) => {}
                Err(e) => eprintln!(
                    "neomoon-iroh: {}:{}: {e:#}, line ignored",
                    self.0.display(),
                    n + 1
                ),
            }
        }
        None
    }
}

/// Refuses a node that is not allowed as its handshake ends.
#[derive(Debug)]
struct Gate(Arc<Allowed>);

impl EndpointHooks for Gate {
    async fn after_handshake(&self, conn: &Connection) -> AfterHandshakeOutcome {
        let id = conn.remote_id();
        if self.0.device(&id).is_some() {
            return AfterHandshakeOutcome::Accept;
        }
        eprintln!("neomoon-iroh: refused {id}: not in {}", self.0.0.display());
        AfterHandshakeOutcome::Reject {
            error_code: VarInt::from_u32(REFUSED),
            reason: b"this node is not allowed".to_vec(),
        }
    }
}

/// Carry the one stream of CONN to the gateway's tunnel socket, as the device ALLOWED names.
async fn serve(conn: Connection, allowed: Arc<Allowed>, gateway: PathBuf) -> Result<()> {
    let id = conn.remote_id();
    let Some(device) = allowed.device(&id) else {
        conn.close(VarInt::from_u32(REFUSED), b"this node is not allowed");
        return Ok(());
    };
    let (mut send, mut recv) = conn.accept_bi().await?;
    let mut hello = [0u8; HANDSHAKE.len()];
    recv.read_exact(&mut hello).await?;
    ensure!(hello == HANDSHAKE, "not a dumbpipe stream");
    let mut sock = UnixStream::connect(&gateway)
        .await
        .with_context(|| format!("the gateway's tunnel socket {}", gateway.display()))?;
    // The gateway reads who this is from here, before any byte of the remote client
    sock.write_all(format!("neomoon-tunnel 1 {device}\n").as_bytes())
        .await?;
    let (mut from_gateway, mut to_gateway) = sock.into_split();
    let up = async {
        let _ = copy(&mut recv, &mut to_gateway).await;
        let _ = to_gateway.shutdown().await;
    };
    let down = async {
        let _ = copy(&mut from_gateway, &mut send).await;
        let _ = send.finish();
    };
    let revoked = async {
        while allowed.device(&id).as_deref() == Some(&device) {
            sleep(Duration::from_secs(5)).await;
        }
    };
    tokio::select! {
        _ = async { tokio::join!(up, down) } => {
            // let the last bytes reach the client before the connection goes
            let _ = timeout(Duration::from_secs(5), conn.closed()).await;
        }
        _ = revoked => {
            eprintln!("neomoon-iroh: closed {id}: no longer allowed as {device}");
            conn.close(VarInt::from_u32(REFUSED), b"this node is no longer allowed");
        }
    }
    Ok(())
}

/// The node's key from DIR/secret, made (0600) when there is none.
fn secret(dir: &Path) -> Result<SecretKey> {
    let file = dir.join("secret");
    if let Ok(text) = fs::read_to_string(&file) {
        return SecretKey::from_str(text.trim())
            .ok()
            .with_context(|| format!("{} is not a key", file.display()));
    }
    let key = SecretKey::generate();
    let hex: String = key.to_bytes().iter().map(|b| format!("{b:02x}")).collect();
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&file)
        .and_then(|mut f| f.write_all(hex.as_bytes()))
        .with_context(|| format!("writing {}", file.display()))?;
    Ok(key)
}

#[tokio::main]
async fn main() -> Result<()> {
    let dir = env::current_dir()?;
    let key = secret(&dir)?;
    match env::args().nth(1).as_deref() {
        Some("id") => {
            println!("{}", key.public());
            return Ok(());
        }
        Some(other) => bail!("usage: neomoon-iroh [id] (not {other:?})"),
        None => {}
    }
    let gateway = match env::var_os("NEOMOON_IROH_GATEWAY") {
        Some(path) => PathBuf::from(path),
        None => PathBuf::from(env::var_os("HOME").context("no HOME")?)
            .join("claude/.services/neomoon-gateway/tunnel"),
    };
    let allowed = Arc::new(Allowed(dir.join("allowed")));
    let endpoint = Endpoint::builder(presets::N0)
        .secret_key(key)
        .alpns(vec![ALPN.to_vec()])
        .hooks(Gate(allowed.clone()))
        .bind()
        .await?;
    if timeout(Duration::from_secs(10), endpoint.online())
        .await
        .is_err()
    {
        eprintln!("neomoon-iroh: no home relay yet: the ticket names no relay");
    }
    // id and relay only: the container's own addresses mean nothing to a client
    let mut addr = EndpointAddr::new(endpoint.id());
    for relay in endpoint.addr().relay_urls() {
        addr = addr.with_relay_url(relay.clone());
    }
    fs::write(
        dir.join("ticket"),
        format!("{}\n", EndpointTicket::new(addr)),
    )?;
    fs::write(dir.join("node-id"), format!("{}\n", endpoint.id()))?;
    eprintln!(
        "neomoon-iroh: node {}, clients from {}, to {}",
        endpoint.id(),
        allowed.0.display(),
        gateway.display()
    );
    loop {
        let incoming = tokio::select! {
            incoming = endpoint.accept() => incoming,
            _ = tokio::signal::ctrl_c() => None,
        };
        let Some(incoming) = incoming else { break };
        let (allowed, gateway) = (allowed.clone(), gateway.clone());
        tokio::spawn(async move {
            // a refused node ends here, with the Gate's line already logged
            let Ok(conn) = incoming.await else { return };
            let id = conn.remote_id();
            if let Err(e) = serve(conn, allowed, gateway).await {
                eprintln!("neomoon-iroh: {id}: {e:#}");
            }
        });
    }
    endpoint.close().await;
    Ok(())
}
