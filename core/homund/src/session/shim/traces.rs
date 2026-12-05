//! The traces of the Lean model (`spec/Shim/Vectors.lean` writes `tests/contract/shim-traces.json`),
//! replayed through the real `Hub`, `Out` and `Replica`: every line a client is sent and where its
//! replica ends must be what the model says. The model is what the theorems of `spec/` are about, so
//! this is the check that it describes this code.

use std::sync::mpsc::Receiver;

use super::*;

/// The stream lines of a named event of the vectors. `n` makes its ids new.
fn event(
    name: &str,
    n: usize,
) -> Vec<Value> {
    let stream = |inner: Value| json!({"type": "stream_event", "event": inner});
    match name {
        "turn" => vec![json!({"type": "shim_user", "text": "hi", "device": "host"})],
        "note" => vec![json!({"type": "shim_note", "text": "a note"})],
        "open" => vec![
            stream(json!({"type": "message_start", "message": {"id": format!("m{n}")}})),
            stream(json!({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}})),
        ],
        "text" => vec![stream(json!({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ab"}}))],
        "end" => vec![json!({"type": "result", "subtype": "success"})],
        other => panic!("the vectors name an event this test does not know: {other}"),
    }
}

struct Peer {
    out: Out,
    rx: Receiver<String>,
    sock: UnixStream,
    joined: bool,
    replica: Replica,
    gaps: u64,
}

impl Peer {
    fn new() -> Peer {
        let (tx, rx) = sync_channel(QUEUE);
        let (sock, _) = UnixStream::pair().unwrap();
        Peer { out: Out::new(tx), rx, sock, joined: false, replica: Replica::default(), gaps: 0 }
    }
}

/// A line as the vectors write it: its kind, and the cursor or the kind it is about.
fn seen(
    line: &Value,
    epochs: &[String],
) -> Value {
    let kind = match line["op"].as_str().filter(|_| line["type"] == "delta") {
        Some(op) => format!("delta.{op}"),
        None => line["type"].as_str().unwrap().to_owned(),
    };
    let epoch = |l: &Value| epochs.iter().position(|e| Some(e.as_str()) == l["epoch"].as_str());
    match kind.as_str() {
        "notice" => json!({"kind": kind, "about": line["kind"]}),
        "snapshot" | "delta.set" | "delta.append" | "delta.add" | "delta.remove" => {
            json!({"kind": kind, "epoch": epoch(line), "seq": line["seq"]})
        }
        _ => json!({"kind": kind}),
    }
}

fn fresh(hub: &Hub) -> Replica {
    let mut replica = Replica::default();
    replica.take(&serde_json::from_str(&hub.lock().snapshot().text).unwrap()).unwrap();
    replica
}

#[test]
fn the_traces_of_the_lean_model_replay_through_the_hub() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../tests/contract/shim-traces.json");
    let vectors: Value = serde_json::from_str(&fs::read_to_string(path).unwrap()).unwrap();
    let traces = vectors["traces"].as_array().unwrap();
    assert!(traces.len() >= 5, "the vectors are there");
    let mut events = 0;
    for trace in traces {
        let name = trace["name"].as_str().unwrap();
        let hub = Hub::with_ring("manager", trace["ring"].as_u64().unwrap() as usize);
        let epoch_of = |hub: &Hub| hub.lock().state.session.epoch.clone();
        let mut epochs = vec![epoch_of(&hub)];
        let mut peers: Vec<Peer> = (0..trace["clients"].as_u64().unwrap()).map(|_| Peer::new()).collect();
        // one more client, not of the vectors, that lists no kinds: it is sent every delta of an event
        let mut all = Peer::new();
        assert!(hub.request(r#"{"op":"hello","v":[1]}"#, &all.out, &all.sock, &mut all.joined));
        assert_eq!(all.rx.try_iter().count(), 1, "its snapshot");
        for (at, step) in trace["steps"].as_array().unwrap().iter().enumerate() {
            let client = step["client"].as_u64().unwrap_or(0) as usize;
            match step["do"].as_str().unwrap() {
                "feed" => {
                    let event_name = step["event"].as_str().unwrap();
                    event(event_name, at).iter().for_each(|e| hub.feed(e));
                    let ops: Vec<Value> = all.rx.try_iter().map(|l| serde_json::from_str::<Value>(&l).unwrap()["op"].take()).collect();
                    assert_eq!(json!(ops), vectors["events"][event_name], "{name} step {at}: the deltas of {event_name}");
                    events += 1;
                }
                "restart" => {
                    hub.feed(&json!({"type": "shim_restart"}));
                    epochs.push(epoch_of(&hub));
                    assert_eq!(all.rx.try_iter().count(), 1, "the snapshot");
                }
                "hello" => {
                    let mut op = json!({"op": "hello", "v": [VERSION]});
                    if !step["kinds"].is_null() {
                        op["kinds"] = step["kinds"].clone();
                    }
                    if let Some(since) = step["since"].as_array() {
                        let n = since[0].as_u64().unwrap() as usize;
                        let epoch = epochs.get(n).cloned().unwrap_or_else(|| format!("epoch{n}")); // one the hub never had
                        op["since"] = format!("{epoch}-{}", since[1]).into();
                    }
                    let p = &mut peers[client];
                    assert!(hub.request(&op.to_string(), &p.out, &p.sock, &mut p.joined));
                }
                "snapshot" => {
                    let p = &mut peers[client];
                    assert!(hub.request(r#"{"op":"snapshot"}"#, &p.out, &p.sock, &mut p.joined));
                }
                other => panic!("{name} step {at}: {other}"),
            }
            for (i, p) in peers.iter_mut().enumerate() {
                let mut sent = Vec::new();
                while let Ok(text) = p.rx.try_recv() {
                    let line: Value = serde_json::from_str(&text).unwrap();
                    sent.push(seen(&line, &epochs));
                    if p.replica.take(&line).is_err() {
                        p.gaps += 1;
                    }
                }
                assert_eq!(json!(sent), step["sent"][i], "{name} step {at}: what client {i} is sent");
            }
        }
        let now = fresh(&hub);
        for (i, p) in peers.iter().enumerate() {
            let end = json!({
                "epoch": epochs.iter().position(|e| *e == p.replica.epoch),
                "seq": p.replica.seq,
                "gaps": p.gaps,
                "synced": p.replica.epoch == now.epoch && p.replica.same_as(&now),
            });
            assert_eq!(end, trace["end"][i], "{name}: where client {i} ends");
        }
    }
    assert!(events > 0);
}
