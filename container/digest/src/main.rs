//! Print a short live digest of the Manager's work for a SessionStart(compact) hook.

use std::env::var_os;
use std::ffi::OsStr;
use std::fs::read_dir;
use std::fs::read_to_string;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;
use std::process::Stdio;

use anyhow::Result;
use anyhow::anyhow;

type Section = fn() -> Result<Vec<String>>;

const MAX_LINES: usize = 60;
const SKIP: [&str; 3] = ["_tools", ".services", ".bare"];

fn home() -> Result<PathBuf> {
    var_os("HOME")
        .map(PathBuf::from)
        .ok_or(anyhow!("HOME is not set"))
}

/// Stdout lines of a command, failing on a nonzero exit.
fn lines(cmd: &mut Command) -> Result<Vec<String>> {
    let out = cmd.output()?;
    if !out.status.success() {
        return Err(anyhow!("command failed"));
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(str::to_owned)
        .collect())
}

/// `gh` with the dsktd token when its file exists, like bin/ghd; the token is never printed.
fn gh(args: &[&str]) -> Result<Vec<String>> {
    let mut cmd = Command::new("gh");
    cmd.args(args);
    let file = match var_os("GHD_TOKEN_FILE") {
        Some(file) => PathBuf::from(file),
        None => home()?.join(".config/gh/dsktd.token"),
    };
    if let Ok(token) = read_to_string(file) {
        cmd.env("GH_TOKEN", token.trim());
    }
    lines(&mut cmd)
}

/// The NEXT and DOING items as "#id STATE title" (title cut at 80 characters), then one line
/// counting every open item by state.
const ISSUES: &str = r##"(.[] | select(.state == "NEXT" or .state == "DOING") | "#\(.id) \(.state) \(.title[:80])"),
"\(length) open: " + (group_by(.state) | map("\(length) \(.[0].state | ascii_downcase)") | join(", "))"##;

/// Where the rest of the open items are.
const ISSUES_POINTER: &str = "Full list: tracker list state open";

/// The work in hand from the org tracker CLI (`DIGEST_TRACKER` overrides the command).
fn issues() -> Result<Vec<String>> {
    issues_from(&var_os("DIGEST_TRACKER").unwrap_or_else(|| "tracker".into()))
}

fn issues_from(tracker: &OsStr) -> Result<Vec<String>> {
    let list = Command::new(tracker)
        .args(["list", "state", "open"])
        .output()?;
    if !list.status.success() {
        return Err(anyhow!("tracker failed"));
    }
    let mut jq = Command::new("jq")
        .args(["-r", ISSUES])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    jq.stdin
        .take()
        .ok_or(anyhow!("no jq stdin"))?
        .write_all(&list.stdout)?;
    let out = jq.wait_with_output()?;
    if !out.status.success() {
        return Err(anyhow!("jq failed"));
    }
    Ok(String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(str::to_owned)
        .chain([ISSUES_POINTER.to_owned()])
        .collect())
}

fn prs() -> Result<Vec<String>> {
    gh(&[
        "pr",
        "list",
        "-R",
        "dsktd/homun",
        "--json",
        "number,title,headRefName",
        "--jq",
        r##".[] | "#\(.number) \(.title) (\(.headRefName))""##,
    ])
}

fn branches() -> Result<Vec<String>> {
    let mut found = Vec::new();
    let mut repos: Vec<PathBuf> = read_dir(home()?.join("claude/.bare"))?
        .flatten()
        .map(|entry| entry.path())
        .collect();
    repos.sort();
    for repo in repos {
        let git = |args: &[&str]| lines(Command::new("git").arg("-C").arg(&repo).args(args));
        let Ok(head) = git(&["symbolic-ref", "--short", "HEAD"]) else {
            continue;
        };
        let Some(default) = head.first() else {
            continue;
        };
        let no_merged = format!("--no-merged={default}");
        let Ok(names) = git(&[
            "for-each-ref",
            &no_merged,
            "--format=%(refname:short)",
            "refs/heads",
        ]) else {
            continue;
        };
        let repo_name = repo.file_name().unwrap().to_string_lossy();
        let repo_name = repo_name.trim_end_matches(".git");
        found.extend(names.iter().map(|name| format!("{repo_name}: {name}")));
    }
    Ok(found)
}

fn subdirs(path: &Path) -> Result<Vec<PathBuf>> {
    let mut dirs: Vec<PathBuf> = read_dir(path)?
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .collect();
    dirs.sort();
    Ok(dirs)
}

fn worktrees() -> Result<Vec<String>> {
    let mut found = Vec::new();
    for workspace in subdirs(&home()?.join("claude"))? {
        let name = workspace
            .file_name()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        if SKIP.contains(&name.as_str()) {
            continue;
        }
        for repo in subdirs(&workspace)? {
            let repo_name = repo.file_name().unwrap().to_string_lossy();
            found.push(format!("{name}/{repo_name}"));
        }
    }
    Ok(found)
}

fn main() {
    let sections: [(&str, Section); 4] = [
        ("Work in hand", issues),
        ("Open PRs dsktd/homun", prs),
        ("Unmerged local branches", branches),
        ("Worktrees", worktrees),
    ];
    let mut out = Vec::new();
    for (title, section) in sections {
        out.push(format!("## {title}"));
        match section() {
            Ok(body) if body.is_empty() => out.push("none".into()),
            Ok(body) => out.extend(body),
            Err(_) => out.push(format!("unavailable: {title}")),
        }
    }
    if out.len() > MAX_LINES {
        out.truncate(MAX_LINES - 1);
        out.push("... truncated".into());
    }
    println!("{}", out.join("\n"));
}

#[cfg(test)]
mod tests {
    use std::fs::Permissions;
    use std::fs::set_permissions;
    use std::fs::write;
    use std::os::unix::fs::PermissionsExt;

    use super::*;

    /// A fake tracker that prints `json` whatever its arguments.
    fn fake_tracker(
        name: &str,
        json: &str,
    ) -> PathBuf {
        let path = std::env::temp_dir().join(format!("digest-{}-{name}", std::process::id()));
        write(&path, format!("#!/bin/sh\ncat <<'EOF'\n{json}\nEOF\n")).unwrap();
        set_permissions(&path, Permissions::from_mode(0o755)).unwrap();
        path
    }

    #[test]
    fn issues_lists_only_next_and_doing_then_counts_and_pointer() {
        let long = "x".repeat(200);
        let tracker = fake_tracker(
            "mixed",
            &format!(
                r#"[{{"id":1,"state":"TODO","title":"later thing","tags":["later"]}},
                    {{"id":2,"state":"NEXT","title":"{long}","tags":[]}},
                    {{"id":3,"state":"WAIT","title":"blocked","tags":[]}},
                    {{"id":4,"state":"DOING","title":"in hand","tags":["next"]}}]"#
            ),
        );
        let got = issues_from(tracker.as_os_str()).unwrap();
        std::fs::remove_file(tracker).unwrap();
        assert_eq!(
            got,
            [
                format!("#2 NEXT {}", "x".repeat(80)),
                "#4 DOING in hand".to_owned(),
                "4 open: 1 doing, 1 next, 1 todo, 1 wait".to_owned(),
                ISSUES_POINTER.to_owned(),
            ]
        );
    }

    #[test]
    fn issues_with_nothing_open_is_the_count_and_pointer() {
        let tracker = fake_tracker("empty", "[]");
        let got = issues_from(tracker.as_os_str()).unwrap();
        std::fs::remove_file(tracker).unwrap();
        assert_eq!(got, ["0 open: ".to_owned(), ISSUES_POINTER.to_owned()]);
    }
}
