//! The `task` verb (`start|update|end|claim|next|sweep|get|list|snapshot`): the durable list of running work
//! (agents, builds, commands, services), one record per task in
//! `~/claude/.services/tasks/records/<id>.json`, replaced atomically under the store's lock.
//! Every change is also a `task.<verb>` event on Neomoon's event log (src `task`, key the id,
//! data the record), and the record keeps that event's `seq`: a client draws from `snapshot`
//! (`{v, seq, tasks}`) and then follows `events read since <seq>`.
//!
//! A record names where it runs (`where`: the role, else the host name) and that place's
//! `epoch`, which changes whenever the container is recreated or restarted (the kernel's boot id
//! and the start time of pid 1). `sweep` marks as `lost` every running task of this place that
//! is from another epoch, whose `pid` is gone, or (in any place) whose heartbeat is older than
//! three times its `beat`. A lost task keeps its `resume` field; `start` on it runs it again
//! and counts the resume.
//!
//! The directory is under `~/claude`, which every container and the host see, so it is also
//! the queue: a `queued` or `lost` task with a `resume` field is open to any worker in any
//! container. `claim` (one id) and `next` (the oldest open one) give it to exactly one worker,
//! under the store's lock, and move it to the claimer's place and epoch.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::path::PathBuf;
use std::process::ExitCode;

use anyhow::Context;
use anyhow::Result;
use anyhow::bail;
use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;

use crate::env2::env2;
use crate::events::Events;
use crate::session::write_atomic;

/// The record format. A reader ignores fields it does not know and refuses a higher `v`.
pub const VERSION: u32 = 1;

const HELP: &str = "\
task <verb>: the durable list of running work
  start <id> <kind> <title> [<field> <value>]...   a task runs (again): kind is agent, build,
                                                   cmd, heavy or service
  update <id> [<field> <value>]...                 change fields; with none, the heartbeat
  end <id> done|failed [<result json>]             it ended
  claim <id> <worker> | next <worker> [<kind>]     take an open task (queued or lost, with a
                                                   resume field) for a worker here; exit 1
                                                   when another has it or none is open
  sweep                                           mark the tasks a restart killed as lost and
                                                   print them, one JSON line each
  archive                                         move tasks that ended over 7 days ago, with their
                                                   briefs, to archive/YYYY-MM; print the ids
  set <id> train|plan|item <value>                 file a task in a train, set its plan or its
                                                   tracker item (a number), in
                                                   any state, leaving state and heartbeat alone;
                                                   an empty value clears it
  get <id> | list [<state>] | snapshot             read: a record, records, {v, seq, tasks}
fields: title owner train log note (text), pid beat item (numbers), state (queued or running),
        resume progress plan (JSON)";

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Agent,
    Build,
    Cmd,
    Heavy,
    Service,
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "lowercase")]
pub enum State {
    Queued,
    Running,
    Done,
    Failed,
    Lost,
}

/// Why `sweep` gave a task up.
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug)]
#[serde(rename_all = "lowercase")]
pub enum Lost {
    /// Its container was recreated or restarted.
    Restart,
    /// Its process is gone.
    Exited,
    /// Its heartbeat stopped.
    Silent,
}

/// How to continue a lost task.
#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Resume {
    Agent {
        agent: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worktree: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        brief: Option<String>,
        /// the worktree's branch, where the run's commits are
        #[serde(default, skip_serializing_if = "Option::is_none")]
        branch: Option<String>,
        /// the run's own transcript, which also holds the brief
        #[serde(default, skip_serializing_if = "Option::is_none")]
        transcript: Option<String>,
    },
    Cmd {
        argv: Vec<String>,
        cwd: String,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        env: BTreeMap<String, String>,
    },
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
pub struct Progress {
    pub done: u64,
    pub total: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub eta_s: Option<u64>,
}

#[derive(Serialize, Deserialize, Clone, PartialEq, Debug)]
pub struct Record {
    pub v: u32,
    pub id: String,
    pub kind: Kind,
    pub title: String,
    pub state: State,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub train: Option<String>,
    /// The tracker item (its id) this run works on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item: Option<u32>,
    /// The curated fields the user or the manager keeps (must, order, notes).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<Resume>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<Progress>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log: Option<String>,
    /// The last checkpoint in the writer's words: what is done and what comes next.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// Who claimed it from the queue.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    /// Epoch seconds.
    pub started: i64,
    pub updated: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended: Option<i64>,
    #[serde(rename = "where")]
    pub place: String,
    pub epoch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    /// Seconds between heartbeats the writer promises; without it only `epoch` and `pid` count.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub beat: Option<u64>,
    /// How often it was started again after being lost.
    #[serde(default)]
    pub resumes: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lost: Option<Lost>,
    /// The seq of the event that announced this version of the record.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<u64>,
}

impl Record {
    /// Set one field from its command-line text.
    fn set(
        &mut self,
        field: &str,
        value: &str,
    ) -> Result<()> {
        match field {
            "title" => self.title = value.into(),
            "owner" => self.owner = Some(value.into()),
            "train" => self.train = Some(value.into()),
            "item" => self.item = Some(value.parse().context("item is a tracker id")?),
            "log" => self.log = Some(value.into()),
            "note" => self.note = Some(value.into()),
            "pid" => self.pid = Some(value.parse().context("pid is a number")?),
            "beat" => self.beat = Some(value.parse().context("beat is seconds")?),
            "state" => match value {
                "queued" => self.state = State::Queued,
                "running" => self.state = State::Running,
                _ => bail!("state is queued or running here; `end` and `sweep` set the others"),
            },
            "resume" => self.resume = Some(serde_json::from_str(value).context("resume")?),
            "progress" => self.progress = Some(serde_json::from_str(value).context("progress")?),
            "plan" => self.plan = Some(serde_json::from_str(value).context("plan")?),
            _ => bail!("unknown field `{field}`"),
        }

        Ok(())
    }
}

/// `{v, seq, tasks}`: every record, and the seq of the newest task event among them.
#[derive(Serialize, Deserialize, Debug)]
pub struct Snapshot {
    pub v: u32,
    pub seq: u64,
    pub tasks: Vec<Record>,
}

pub use crate::clock::secs as now;

fn first_line(path: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let line = text.lines().next()?.trim();
    (!line.is_empty()).then(|| line.to_owned())
}

/// This place's run: the boot id and the start time of pid 1, so a recreated or restarted
/// container (and a rebooted host) has a new one, with nothing to write or lose.
fn epoch() -> String {
    let boot = first_line("/proc/sys/kernel/random/boot_id").unwrap_or_default();
    let init = fs::read_to_string("/proc/1/stat")
        .ok()
        .and_then(|stat| {
            // the fields after the command name, which may hold spaces: the 20th is starttime
            let rest = stat.rsplit_once(')')?.1;
            rest.split_whitespace().nth(19).map(String::from)
        })
        .unwrap_or_default();

    format!("{}-{init}", boot.get(..8).unwrap_or(&boot))
}

fn valid_id(id: &str) -> bool {
    let ok = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit() || "._-".contains(c);
    !id.is_empty() && id.len() <= 120 && !id.starts_with(['.', '-']) && id.chars().all(ok)
}

pub struct Store {
    pub dir: PathBuf,
    pub place: String,
    pub epoch: String,
    /// The tracker item a new task is filed under (`NEOMOON_TASK_ITEM`).
    pub item: Option<u32>,
    /// The event log the changes are announced on; without one the records are still written.
    pub events: Option<Events>,
}

impl Store {
    pub fn from_env() -> Store {
        let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
        let var = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
        let dir = var("NEOMOON_TASKS_DIR")
            .map_or_else(|| home.join("claude/.services/tasks/records"), PathBuf::from);
        let place = var("NEOMOON_TASK_WHERE")
            .or_else(|| env2("NEOMOON_ROLE", "CLAUDE_ROLE"))
            .or_else(|| first_line("/etc/hostname"))
            .unwrap_or_else(|| "host".into());

        Store {
            dir,
            place,
            epoch: var("NEOMOON_TASK_EPOCH").unwrap_or_else(epoch),
            item: var("NEOMOON_TASK_ITEM").and_then(|v| v.parse().ok()),
            events: Events::open(crate::events::dir()).ok(),
        }
    }

    fn path(
        &self,
        id: &str,
    ) -> Result<PathBuf> {
        if !valid_id(id) {
            bail!("a task id is lowercase letters, digits, . _ - (got `{id}`)");
        }

        Ok(self.dir.join(format!("{id}.json")))
    }

    fn locked<T>(
        &self,
        f: impl FnOnce() -> Result<T>,
    ) -> Result<T> {
        fs::create_dir_all(&self.dir)?;
        let _lock = crate::journal::lock_bounded(&self.dir.join(".lock"))?;
        f()
    }

    fn read(path: &Path) -> Result<Option<Record>> {
        let text = match fs::read_to_string(path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            other => other?,
        };
        let record: Record =
            serde_json::from_str(&text).with_context(|| format!("{}", path.display()))?;
        if record.v > VERSION {
            bail!("{} is format {}, newer than this daemon reads ({VERSION})", path.display(), record.v);
        }

        Ok(Some(record))
    }

    pub fn get(
        &self,
        id: &str,
    ) -> Result<Option<Record>> {
        Self::read(&self.path(id)?)
    }

    /// Every readable record, by id. A file that does not parse is skipped, never fatal.
    pub fn list(&self) -> Vec<Record> {
        let mut records: Vec<Record> = fs::read_dir(&self.dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|x| x == "json"))
            .filter_map(|p| Self::read(&p).ok().flatten())
            .collect();
        records.sort_by(|a, b| a.id.cmp(&b.id));

        records
    }

    pub fn snapshot(&self) -> Result<Snapshot> {
        self.locked(|| {
            let tasks = self.list();
            let seq = tasks.iter().filter_map(|t| t.seq).max().unwrap_or(0);

            Ok(Snapshot { v: VERSION, seq, tasks })
        })
    }

    /// Announce the record as `task.<verb>`, then replace its file. Call it under the lock.
    fn put(
        &self,
        verb: &str,
        mut record: Record,
    ) -> Result<Record> {
        record.seq = None;
        let data = serde_json::to_value(&record)?;
        record.seq = self
            .events
            .as_ref()
            .and_then(|e| e.emit("task", &format!("task.{verb}"), &record.id, data).ok());
        write_atomic(&self.path(&record.id)?, &serde_json::to_string(&record)?)?;

        Ok(record)
    }

    /// The task runs: a new record, or an old one started again. Starting a lost task (or one a
    /// restart killed before any sweep saw it) counts as a resume; starting a running one of
    /// this epoch only changes its fields.
    pub fn start(
        &self,
        id: &str,
        kind: Kind,
        title: &str,
        fields: &[(&str, &str)],
        now: i64,
    ) -> Result<Record> {
        self.locked(|| {
            let old = self.get(id)?;
            let mut record = old.clone().unwrap_or(Record {
                v: VERSION,
                id: id.into(),
                kind,
                title: title.into(),
                state: State::Running,
                owner: None,
                train: None,
                item: self.item,
                plan: None,
                resume: None,
                progress: None,
                log: None,
                note: None,
                worker: None,
                result: None,
                started: now,
                updated: now,
                ended: None,
                place: self.place.clone(),
                epoch: self.epoch.clone(),
                pid: None,
                beat: None,
                resumes: 0,
                lost: None,
                seq: None,
            });
            if let Some(old) = &old {
                let here = old.place == self.place && old.epoch == self.epoch;
                match old.state {
                    State::Lost => record.resumes += 1,
                    State::Running if !here => record.resumes += 1,
                    State::Running | State::Queued => {}
                    State::Done | State::Failed => {
                        record.started = now;
                        record.progress = None;
                    }
                }
                if !(old.state == State::Running && here) {
                    // the old process is gone with whatever it promised
                    record.pid = None;
                    record.beat = None;
                }
            }
            record.v = VERSION;
            record.kind = kind;
            record.title = title.into();
            record.state = State::Running;
            record.updated = now;
            record.ended = None;
            record.result = None;
            record.lost = None;
            record.place = self.place.clone();
            record.epoch = self.epoch.clone();
            for (field, value) in fields {
                record.set(field, value)?;
            }

            self.put("start", record)
        })
    }

    /// Change fields of a task that has not ended; with no fields it is the heartbeat. A lost
    /// task that reports again is running after all.
    pub fn update(
        &self,
        id: &str,
        fields: &[(&str, &str)],
        now: i64,
    ) -> Result<Record> {
        self.locked(|| {
            let Some(mut record) = self.get(id)? else {
                bail!("no task `{id}`");
            };
            match record.state {
                State::Done | State::Failed => bail!("task `{id}` has ended; start it again"),
                State::Lost => {
                    record.state = State::Running;
                    record.lost = None;
                }
                State::Queued | State::Running => {}
            }
            record.updated = now;
            for (field, value) in fields {
                record.set(field, value)?;
            }

            self.put("update", record)
        })
    }

    /// File the task in a train, or set its plan: the curated fields, in any state, so an ended
    /// task can be filed too. State, `updated` and the heartbeat stay as they are. An empty
    /// value clears the field.
    pub fn set(
        &self,
        id: &str,
        field: &str,
        value: &str,
    ) -> Result<Record> {
        self.locked(|| {
            let Some(mut record) = self.get(id)? else {
                bail!("no task `{id}`");
            };
            match (field, value) {
                ("train", "") => record.train = None,
                ("plan", "") => record.plan = None,
                ("item", "") => record.item = None,
                ("train" | "plan" | "item", _) => record.set(field, value)?,
                _ => bail!("set takes train, plan or item; `update` changes the others"),
            }

            self.put("set", record)
        })
    }

    /// The task ended. Ending an ended task changes nothing, so a writer may repeat it.
    pub fn end(
        &self,
        id: &str,
        failed: bool,
        result: Option<Value>,
        now: i64,
    ) -> Result<Record> {
        self.locked(|| {
            let Some(mut record) = self.get(id)? else {
                bail!("no task `{id}`");
            };
            if matches!(record.state, State::Done | State::Failed) {
                return Ok(record);
            }
            record.state = if failed { State::Failed } else { State::Done };
            record.updated = now;
            record.ended = Some(now);
            record.result = result;
            record.lost = None;

            self.put("end", record)
        })
    }

    /// Whether a worker may take it: nobody runs it and it says how to continue.
    fn open(record: &Record) -> bool {
        matches!(record.state, State::Queued | State::Lost) && record.resume.is_some()
    }

    /// Give an open record to `worker` here. Call it under the lock.
    fn take(
        &self,
        mut record: Record,
        worker: &str,
        now: i64,
    ) -> Result<Record> {
        if record.state == State::Lost {
            record.resumes += 1;
        }
        record.state = State::Running;
        record.lost = None;
        record.worker = Some(worker.into());
        record.place = self.place.clone();
        record.epoch = self.epoch.clone();
        record.pid = None;
        record.beat = None;
        record.updated = now;

        self.put("claim", record)
    }

    /// Claim one open task for `worker`; `None` when it is not open (another worker has it, it
    /// ended, or it has no resume field). Of any number of racing claimers exactly one wins.
    pub fn claim(
        &self,
        id: &str,
        worker: &str,
        now: i64,
    ) -> Result<Option<Record>> {
        self.locked(|| {
            let Some(record) = self.get(id)? else {
                bail!("no task `{id}`");
            };
            if !Self::open(&record) {
                return Ok(None);
            }

            self.take(record, worker, now).map(Some)
        })
    }

    /// Claim the open task that waited longest, of `kind` when given.
    pub fn next(
        &self,
        worker: &str,
        kind: Option<Kind>,
        now: i64,
    ) -> Result<Option<Record>> {
        self.locked(|| {
            let oldest = self
                .list()
                .into_iter()
                .filter(|record| Self::open(record) && kind.is_none_or(|k| record.kind == k))
                .min_by_key(|record| record.updated);
            match oldest {
                Some(record) => self.take(record, worker, now).map(Some),
                None => Ok(None),
            }
        })
    }

    /// Mark as lost the running tasks nothing runs any more, and return them. `alive` tells
    /// whether a pid of this place still exists.
    pub fn sweep(
        &self,
        now: i64,
        alive: impl Fn(u32) -> bool,
    ) -> Result<Vec<Record>> {
        self.locked(|| {
            let mut lost = Vec::new();
            for mut record in self.list() {
                if record.state != State::Running {
                    continue;
                }
                let here = record.place == self.place;
                let silent = record
                    .beat
                    .is_some_and(|beat| now - record.updated > 3 * beat as i64);
                let why = if here && record.epoch != self.epoch {
                    Lost::Restart
                } else if here && record.pid.is_some_and(|pid| !alive(pid)) {
                    Lost::Exited
                } else if silent {
                    Lost::Silent
                } else {
                    continue;
                };
                record.state = State::Lost;
                record.lost = Some(why);
                record.updated = now;
                lost.push(self.put("lost", record)?);
            }

            Ok(lost)
        })
    }
}

/// Ended tasks stay this long in the live list.
const ARCHIVE_AFTER: i64 = 7 * 24 * 3600;

impl Store {
    /// Move the records that ended more than 7 days before `now` (done or failed, never running,
    /// queued or lost) and their briefs to `archive/<yyyy-mm>/` (the month it ended, UTC) under
    /// the records directory, which the readers of the list do not descend into. Return the ids.
    pub fn archive(
        &self,
        now: i64,
    ) -> Result<Vec<String>> {
        self.locked(|| {
            let briefs = self.dir.parent().map(|p| p.join("briefs"));
            let mut moved = Vec::new();
            for record in self.list() {
                let Some(ended) = record.ended else { continue };
                if !matches!(record.state, State::Done | State::Failed) || now - ended <= ARCHIVE_AFTER {
                    continue;
                }
                let month = chrono::DateTime::from_timestamp(ended, 0)
                    .map_or_else(|| "unknown".into(), |t| t.format("%Y-%m").to_string());
                let to = self.dir.join("archive").join(month);
                fs::create_dir_all(&to)?;
                fs::rename(self.path(&record.id)?, to.join(format!("{}.json", record.id)))?;
                if let Some(brief) = briefs.as_ref().map(|b| b.join(format!("{}.md", record.id)))
                    && brief.exists()
                {
                    fs::rename(&brief, to.join(format!("{}.md", record.id)))?;
                }
                moved.push(record.id);
            }

            Ok(moved)
        })
    }
}

fn pairs<'a>(args: &[&'a str]) -> Result<Vec<(&'a str, &'a str)>> {
    if !args.len().is_multiple_of(2) {
        bail!("fields come as `<field> <value>` pairs");
    }

    Ok(args.chunks(2).map(|pair| (pair[0], pair[1])).collect())
}

fn state(name: &str) -> Result<State> {
    serde_json::from_value(json!(name)).context("a state is queued, running, done, failed or lost")
}

fn go(
    store: &Store,
    args: &[&str],
) -> Result<()> {
    let print = |record: &Record| -> Result<()> {
        println!("{}", serde_json::to_string(record)?);
        Ok(())
    };
    let kind = |name: &str| -> Result<Kind> {
        serde_json::from_value(json!(name)).context("a kind is agent, build, cmd, heavy or service")
    };
    let taken = |record: Option<Record>| match record {
        Some(record) => print(&record),
        None => bail!("nothing to claim"),
    };
    match args {
        ["start", id, name, title, rest @ ..] => {
            print(&store.start(id, kind(name)?, title, &pairs(rest)?, now())?)
        }
        ["claim", id, worker] => taken(store.claim(id, worker, now())?),
        ["next", worker] => taken(store.next(worker, None, now())?),
        ["next", worker, name] => taken(store.next(worker, Some(kind(name)?), now())?),
        ["update", id, rest @ ..] => print(&store.update(id, &pairs(rest)?, now())?),
        ["set", id, field, value] => print(&store.set(id, field, value)?),
        ["end", id, how @ ("done" | "failed"), rest @ ..] => {
            let result = match rest {
                [] => None,
                [json] => Some(serde_json::from_str(json).context("result")?),
                _ => bail!("end takes one result"),
            };
            print(&store.end(id, *how == "failed", result, now())?)
        }
        ["sweep"] => store
            .sweep(now(), |pid| Path::new(&format!("/proc/{pid}")).exists())?
            .iter()
            .try_for_each(print),
        ["archive"] => {
            store.archive(now())?.iter().for_each(|id| println!("{id}"));
            Ok(())
        }
        ["get", id] => match store.get(id)? {
            Some(record) => print(&record),
            None => bail!("no task `{id}`"),
        },
        ["list"] => store.list().iter().try_for_each(print),
        ["list", name] => {
            let state = state(name)?;
            store
                .list()
                .iter()
                .filter(|record| record.state == state)
                .try_for_each(print)
        }
        ["snapshot"] => {
            println!("{}", serde_json::to_string(&store.snapshot()?)?);
            Ok(())
        }
        ["help"] => {
            println!("{HELP}");
            Ok(())
        }
        _ => bail!("{HELP}"),
    }
}

pub fn run(args: &[String]) -> ExitCode {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match go(&Store::from_env(), &args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("task: {err:#}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RESUME: &str =
        r#"{"kind":"agent","agent":"a1","worktree":"/w/fix","brief":"/w/brief.md","branch":"feature/fix"}"#;

    fn root(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("task-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir
    }

    /// A store of `place` in its run `epoch`, as one container sees the shared directory.
    fn store(
        root: &Path,
        place: &str,
        epoch: &str,
    ) -> Store {
        Store {
            dir: root.join("records"),
            place: place.into(),
            epoch: epoch.into(),
            item: None,
            events: Some(Events::open(root.join("events")).unwrap()),
        }
    }

    #[test]
    fn test_a_held_records_lock_gives_a_bounded_error() {
        let root = root("lockheld");
        let tasks = store(&root, "manager", "e1");
        fs::create_dir_all(&tasks.dir).unwrap();
        let held = fs::File::create(tasks.dir.join(".lock")).unwrap();
        held.lock().unwrap();
        let path = tasks.dir.join(".lock");
        let err = crate::journal::lock_within(&path, std::time::Duration::from_millis(200)).unwrap_err();
        assert!(err.to_string().contains("still held"), "{err}");
        assert!(err.to_string().contains(".lock"), "{err}");
    }

    #[test]
    fn test_start_writes_a_versioned_record_and_its_event() {
        let root = root("start");
        let tasks = store(&root, "manager", "e1");
        let fields = [("pid", "7"), ("train", "Now")];
        let made = tasks.start("build-x-1", Kind::Build, "cargo build", &fields, 100).unwrap();
        assert_eq!((made.v, made.state, made.pid), (VERSION, State::Running, Some(7)));

        assert_eq!(tasks.get("build-x-1").unwrap().unwrap(), made);
        let events = tasks.events.as_ref().unwrap().read(0, 10).unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["kind"], "task.start");
        assert_eq!(events[0]["key"], "build-x-1");
        assert_eq!(events[0]["seq"].as_u64(), made.seq);
        assert_eq!(events[0]["data"]["where"], "manager");
    }

    #[test]
    fn test_archive_moves_old_ended_tasks_and_their_briefs() {
        let root = root("archive");
        let tasks = store(&root, "manager", "e1");
        let day = 86_400;
        // 2026-11-01 00:00 UTC
        let t0 = 1_793_491_200;
        for id in ["old", "fresh", "bad", "lostone"] {
            tasks.start(id, Kind::Cmd, "t", &[], t0).unwrap();
        }
        store(&root, "elsewhere", "e1").start("run", Kind::Cmd, "t", &[], t0).unwrap();
        tasks.end("old", false, None, t0).unwrap();
        tasks.end("bad", true, None, t0).unwrap();
        tasks.end("fresh", false, None, t0 + 5 * day).unwrap();
        store(&root, "manager", "e2").sweep(t0 + 1, |_| true).unwrap();
        assert_eq!(tasks.get("lostone").unwrap().unwrap().state, State::Lost);
        fs::create_dir_all(root.join("briefs")).unwrap();
        fs::write(root.join("briefs/old.md"), "brief").unwrap();

        let now = t0 + 10 * day;
        let mut moved = tasks.archive(now).unwrap();
        moved.sort();
        assert_eq!(moved, ["bad", "old"]);
        assert!(tasks.get("old").unwrap().is_none());
        assert!(root.join("records/archive/2026-11/old.json").exists());
        assert_eq!(fs::read_to_string(root.join("records/archive/2026-11/old.md")).unwrap(), "brief");
        assert!(!root.join("briefs/old.md").exists());
        let left: Vec<_> = tasks.list().into_iter().map(|r| r.id).collect();
        assert_eq!(left, ["fresh", "lostone", "run"]);
        assert!(tasks.archive(now).unwrap().is_empty());
    }

    #[test]
    fn test_a_bad_id_or_field_is_refused() {
        let root = root("bad");
        let tasks = store(&root, "manager", "e1");
        assert!(tasks.start("../x", Kind::Cmd, "t", &[], 1).is_err());
        assert!(tasks.start("x", Kind::Cmd, "t", &[("state", "done")], 1).is_err());
        assert!(tasks.start("x", Kind::Cmd, "t", &[("resume", r#"{"kind":"cmd"}"#)], 1).is_err());
        assert!(tasks.list().is_empty());
    }

    #[test]
    fn test_a_recreate_loses_running_tasks_and_a_start_resumes_them() {
        let root = root("recreate");
        let before = store(&root, "manager", "e1");
        let fields = [("resume", RESUME), ("note", "step 2 of 4")];
        before.start("agent-a1", Kind::Agent, "fix login", &fields, 100).unwrap();
        before.start("cmd-done", Kind::Cmd, "ls", &[], 100).unwrap();
        before.end("cmd-done", false, None, 101).unwrap();
        assert!(before.sweep(110, |_| true).unwrap().is_empty());

        let after = store(&root, "manager", "e2");
        let lost = after.sweep(200, |_| true).unwrap();
        assert_eq!(lost.len(), 1);
        assert_eq!((lost[0].state, lost[0].lost), (State::Lost, Some(Lost::Restart)));
        assert_eq!(lost[0].note.as_deref(), Some("step 2 of 4"));
        assert!(serde_json::to_string(&lost[0].resume).unwrap().contains(r#""branch":"feature/fix""#));
        // a second sweep reports nothing twice
        assert!(after.sweep(201, |_| true).unwrap().is_empty());

        let again = after.start("agent-a1", Kind::Agent, "fix login", &[], 300).unwrap();
        assert_eq!((again.state, again.resumes, again.lost), (State::Running, 1, None));
        assert_eq!((again.epoch.as_str(), again.started), ("e2", 100));
    }

    #[test]
    fn test_sweep_judges_pid_and_heartbeat() {
        let root = root("sweep");
        let tasks = store(&root, "manager", "e1");
        tasks.start("dead", Kind::Cmd, "t", &[("pid", "5")], 100).unwrap();
        tasks.start("live", Kind::Cmd, "t", &[("pid", "6")], 100).unwrap();
        tasks.start("quiet", Kind::Cmd, "t", &[("beat", "30")], 100).unwrap();
        tasks.start("beating", Kind::Cmd, "t", &[("beat", "30")], 100).unwrap();
        tasks.update("beating", &[], 190).unwrap();
        // another container's task is not ours to judge without a heartbeat
        let theirs = store(&root, "mechanic", "m1");
        theirs.start("theirs", Kind::Cmd, "t", &[("pid", "5")], 100).unwrap();

        let lost = tasks.sweep(200, |pid| pid == 6).unwrap();
        let why: Vec<_> = lost.iter().map(|r| (r.id.as_str(), r.lost.unwrap())).collect();
        assert_eq!(why, [("dead", Lost::Exited), ("quiet", Lost::Silent)]);
        assert_eq!(tasks.get("theirs").unwrap().unwrap().state, State::Running);

        // a lost task that reports again runs after all
        let back = tasks.update("quiet", &[], 210).unwrap();
        assert_eq!((back.state, back.lost, back.resumes), (State::Running, None, 0));
    }

    #[test]
    fn test_end_is_idempotent_and_an_ended_task_takes_no_update() {
        let root = root("end");
        let tasks = store(&root, "manager", "e1");
        tasks.start("cmd-a", Kind::Cmd, "t", &[], 100).unwrap();
        let ended = tasks.end("cmd-a", true, Some(json!({"exit": 2})), 120).unwrap();
        assert_eq!((ended.state, ended.ended), (State::Failed, Some(120)));
        assert_eq!(tasks.end("cmd-a", false, None, 130).unwrap(), ended);
        assert!(tasks.update("cmd-a", &[], 140).is_err());
        assert!(tasks.end("nobody", false, None, 140).is_err());
    }

    #[test]
    fn test_item_is_set_cleared_kept_on_rewrite_and_defaulted_from_the_store() {
        let root = root("item");
        let mut tasks = store(&root, "manager", "e1");
        tasks.start("cmd-a", Kind::Cmd, "t", &[], 100).unwrap();
        assert_eq!(tasks.set("cmd-a", "item", "369").unwrap().item, Some(369));
        assert_eq!(tasks.update("cmd-a", &[("note", "n")], 110).unwrap().item, Some(369));
        assert_eq!(tasks.get("cmd-a").unwrap().unwrap().item, Some(369));
        assert_eq!(tasks.set("cmd-a", "item", "").unwrap().item, None);
        assert!(tasks.set("cmd-a", "item", "x").is_err());
        tasks.item = Some(7);
        assert_eq!(tasks.start("build-a", Kind::Build, "b", &[], 120).unwrap().item, Some(7));
        let fields = [("item", "8")];
        assert_eq!(tasks.start("build-b", Kind::Build, "b", &fields, 120).unwrap().item, Some(8));
    }

    #[test]
    fn test_set_files_any_task_in_a_train_and_leaves_its_state() {
        let root = root("set");
        let tasks = store(&root, "manager", "e1");
        tasks.start("cmd-a", Kind::Cmd, "t", &[], 100).unwrap();
        let ended = tasks.end("cmd-a", false, None, 120).unwrap();
        let filed = tasks.set("cmd-a", "train", "R4").unwrap();
        assert_eq!((filed.train.as_deref(), filed.state, filed.updated), (Some("R4"), State::Done, ended.updated));
        let planned = tasks.set("cmd-a", "plan", r#"{"must":true}"#).unwrap();
        assert_eq!(planned.plan, Some(json!({"must": true})));
        assert_eq!(tasks.set("cmd-a", "train", "").unwrap().train, None);
        assert!(tasks.set("cmd-a", "note", "x").is_err());
        assert!(tasks.set("cmd-a", "plan", "{").is_err());
        assert!(tasks.set("nobody", "train", "R4").is_err());
    }

    #[test]
    fn test_one_worker_claims_an_open_task_and_it_moves_to_its_container() {
        let root = root("claim");
        let manager = store(&root, "manager", "e1");
        let queued = [("state", "queued"), ("resume", RESUME)];
        manager.start("agent-q", Kind::Agent, "queued", &queued, 100).unwrap();
        manager.start("agent-plain", Kind::Agent, "no resume", &queued[..1], 90).unwrap();
        manager.start("agent-r", Kind::Agent, "running", &queued[1..], 100).unwrap();

        let mechanic = store(&root, "mechanic", "m1");
        assert!(mechanic.claim("agent-r", "w1", 110).unwrap().is_none());
        assert!(mechanic.claim("agent-plain", "w1", 110).unwrap().is_none());
        let got = mechanic.claim("agent-q", "w1", 110).unwrap().unwrap();
        assert_eq!((got.state, got.place.as_str(), got.epoch.as_str()), (State::Running, "mechanic", "m1"));
        assert_eq!((got.worker.as_deref(), got.resumes), (Some("w1"), 0));
        assert!(manager.claim("agent-q", "w2", 111).unwrap().is_none());

        // the manager's container is recreated: its task is lost, the mechanic's keeps running
        let manager = store(&root, "manager", "e2");
        let lost = manager.sweep(200, |_| true).unwrap();
        assert_eq!(lost.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), ["agent-r"]);
        let next = mechanic.next("w2", Some(Kind::Agent), 210).unwrap().unwrap();
        assert_eq!((next.id.as_str(), next.resumes, next.place.as_str()), ("agent-r", 1, "mechanic"));
        assert!(mechanic.next("w3", None, 220).unwrap().is_none());
    }

    #[test]
    fn test_racing_claims_have_one_winner() {
        let root = root("race");
        let queued = [("state", "queued"), ("resume", RESUME)];
        store(&root, "manager", "e1").start("agent-q", Kind::Agent, "t", &queued, 100).unwrap();
        let wins: usize = std::thread::scope(|scope| {
            let claimers: Vec<_> = (0..8)
                .map(|n| {
                    let root = &root;
                    scope.spawn(move || {
                        let tasks = store(root, &format!("c{n}"), "e1");
                        tasks.claim("agent-q", &format!("w{n}"), 110).unwrap().is_some()
                    })
                })
                .collect();
            claimers.into_iter().map(|c| c.join().unwrap() as usize).sum()
        });
        assert_eq!(wins, 1);
    }

    #[test]
    fn test_a_snapshot_and_the_events_after_its_seq_are_the_whole_state() {
        let root = root("snapshot");
        let tasks = store(&root, "manager", "e1");
        tasks.start("a", Kind::Cmd, "t", &[], 100).unwrap();
        tasks.start("b", Kind::Cmd, "t", &[], 100).unwrap();
        let snap = tasks.snapshot().unwrap();
        assert_eq!((snap.v, snap.tasks.len()), (VERSION, 2));
        assert_eq!(Some(snap.seq), tasks.get("b").unwrap().unwrap().seq);

        tasks.end("a", false, None, 110).unwrap();
        let deltas = tasks.events.as_ref().unwrap().read(snap.seq, 10).unwrap();
        assert_eq!(deltas.len(), 1);
        assert_eq!(deltas[0]["kind"], "task.end");
        assert_eq!(deltas[0]["data"]["state"], "done");
    }

    #[test]
    fn test_the_command_line_across_a_recreate() {
        let root = root("cli");
        let before = store(&root, "manager", "e1");
        go(&before, &["start", "agent-a1", "agent", "fix login", "resume", RESUME]).unwrap();
        go(&before, &["update", "agent-a1", "progress", r#"{"done":1,"total":4}"#]).unwrap();
        assert!(go(&before, &["start", "agent-a2", "robot", "t"]).is_err());
        assert!(go(&before, &["update", "agent-a1", "pid"]).is_err());
        assert!(go(&before, &["frobnicate"]).is_err());

        let after = store(&root, "manager", "e2");
        go(&after, &["sweep"]).unwrap();
        let lost = after.get("agent-a1").unwrap().unwrap();
        assert_eq!((lost.state, lost.lost), (State::Lost, Some(Lost::Restart)));
        assert_eq!(lost.progress.map(|p| p.done), Some(1));

        go(&after, &["next", "w1"]).unwrap();
        assert!(go(&after, &["next", "w2"]).is_err());
        go(&after, &["end", "agent-a1", "done", r#"{"commits":["abc"]}"#]).unwrap();
        let done = after.get("agent-a1").unwrap().unwrap();
        assert_eq!((done.state, done.resumes, done.worker.as_deref()), (State::Done, 1, Some("w1")));
        go(&after, &["snapshot"]).unwrap();
    }
}
