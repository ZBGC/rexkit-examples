//! Checkpoints of a repository's files, kept as Git trees under hidden refs.
//!
//! Nothing here touches the user's branch, index, or stash.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use serde::{Deserialize, Serialize};
use std::{
    ffi::OsStr,
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// Where checkpoints are kept: `refs/rexkit/turns/ID/before` and `.../after`.
const REFS: &str = "refs/rexkit/turns";
const KEEP: usize = 50;

pub(crate) type Result<T> = std::result::Result<T, String>;

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| {
            u64::try_from(time.as_millis()).unwrap_or(u64::MAX)
        })
}

/// One turn of an agent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Turn {
    /// When it started, in Unix milliseconds.
    pub(crate) id: u64,
    /// The agent's name.
    pub(crate) app: String,
    pub(crate) before: String,
    /// Missing while the turn is running.
    pub(crate) after: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Repo {
    /// The top directory of the working tree.
    root: PathBuf,
    git_dir: PathBuf,
}

impl Repo {
    /// Finds the repository that contains `dir`.
    pub(crate) fn find(dir: &Path) -> Option<Self> {
        let out = run(Command::new("git").arg("-C").arg(dir).args([
            "rev-parse",
            "--path-format=absolute",
            "--show-toplevel",
            "--git-dir",
        ]))
        .ok()?;
        let mut lines = out.lines();
        Some(Self {
            root: lines.next()?.into(),
            git_dir: lines.next()?.into(),
        })
    }

    pub(crate) fn name(&self) -> String {
        let name = self.root.file_name().unwrap_or(self.root.as_os_str());
        name.to_string_lossy().into_owned()
    }

    pub(crate) fn root(&self) -> &Path {
        &self.root
    }

    fn git<S: AsRef<OsStr>>(&self, args: impl IntoIterator<Item = S>) -> Command {
        let mut git = Command::new("git");
        git.arg("-C")
            .arg(&self.root)
            .args(["-c", "core.quotepath=off", "-c", "core.fsmonitor=false"])
            .args(args)
            // Checkpoints shouldn't need the user to have set a name and email.
            .envs([
                ("GIT_AUTHOR_NAME", "rexkit-review"),
                ("GIT_AUTHOR_EMAIL", "rexkit-review@localhost"),
                ("GIT_COMMITTER_NAME", "rexkit-review"),
                ("GIT_COMMITTER_EMAIL", "rexkit-review@localhost"),
                ("GIT_OPTIONAL_LOCKS", "0"),
            ]);
        git
    }

    /// Saves every file that Git doesn't ignore, and returns the commit that holds them.
    fn snapshot(&self, message: &str) -> Result<String> {
        // Its own index, so that the user's staged changes stay as they are. Keeping it between
        // checkpoints lets Git skip files that didn't change.
        let index = self.git_dir.join("rexkit-review-index");
        if !index.exists() {
            let _ = fs::copy(self.git_dir.join("index"), &index);
        }
        run(self
            .git(["add", "--all", "--", "."])
            .env("GIT_INDEX_FILE", &index))?;
        let tree = run(self.git(["write-tree"]).env("GIT_INDEX_FILE", &index))?;
        run(&mut self.git(["commit-tree", "--no-gpg-sign", "-m", message, &tree]))
    }

    /// Saves the files as they are when a turn starts.
    pub(crate) fn begin(&self, id: u64, app: &str) -> Result<()> {
        let commit = self.snapshot(app)?;
        run(&mut self.git(["update-ref", &format!("{REFS}/{id}/before"), &commit]))?;
        self.prune()
    }

    /// Saves the files as they are when a turn ends. A turn that changed nothing is forgotten.
    pub(crate) fn end(&self, id: u64) -> Result<()> {
        let turn = self.started(id)?;
        let commit = self.snapshot(&turn.app)?;
        if self.changes(&turn.before, &commit)?.is_empty() {
            return self.forget(id);
        }
        run(&mut self.git(["update-ref", &format!("{REFS}/{id}/after"), &commit])).map(drop)
    }

    /// Finds a turn whose start may still be being saved by another process.
    fn started(&self, id: u64) -> Result<Turn> {
        for _ in 0..300 {
            if let Some(turn) = self.turns()?.into_iter().find(|turn| turn.id == id) {
                return Ok(turn);
            }
            thread::sleep(Duration::from_millis(100));
        }
        Err("the turn's start wasn't saved".to_owned())
    }

    fn forget(&self, id: u64) -> Result<()> {
        for end in ["before", "after"] {
            run(&mut self.git(["update-ref", "-d", &format!("{REFS}/{id}/{end}")]))?;
        }
        Ok(())
    }

    fn prune(&self) -> Result<()> {
        let turns = self.turns()?;
        for turn in turns.iter().rev().skip(KEEP) {
            self.forget(turn.id)?;
        }
        Ok(())
    }

    /// Every saved turn, oldest first.
    pub(crate) fn turns(&self) -> Result<Vec<Turn>> {
        let format = "--format=%(refname) %(objectname) %(contents:subject)";
        let out = run(&mut self.git(["for-each-ref", format, REFS]))?;
        let mut turns: Vec<Turn> = Vec::new();
        let mut afters = Vec::new();
        for line in out.lines() {
            let mut parts = line.splitn(3, ' ');
            let (Some(name), Some(commit)) = (parts.next(), parts.next()) else {
                continue;
            };
            let mut path = name.rsplit('/');
            let (end, id) = (path.next(), path.next().and_then(|id| id.parse().ok()));
            match (end, id) {
                (Some("before"), Some(id)) => turns.push(Turn {
                    id,
                    app: parts.next().unwrap_or("agent").to_owned(),
                    before: commit.to_owned(),
                    after: None,
                }),
                (Some("after"), Some(id)) => afters.push((id, commit.to_owned())),
                _ => {}
            }
        }
        for (id, commit) in afters {
            if let Some(turn) = turns.iter_mut().find(|turn| turn.id == id) {
                turn.after = Some(commit);
            }
        }
        turns.sort_by_key(|turn| turn.id);
        Ok(turns)
    }

    /// Changed paths between two commits, each with whether it exists in `to`.
    fn changes(&self, from: &str, to: &str) -> Result<Vec<(String, bool)>> {
        let args = [
            "diff-tree",
            "-r",
            "-z",
            "--no-renames",
            "--name-status",
            from,
            to,
        ];
        let out = run(&mut self.git(args))?;
        let mut fields = out.split('\0');
        let mut changes = Vec::new();
        while let (Some(status), Some(path)) = (fields.next(), fields.next()) {
            changes.push((path.to_owned(), status.trim() != "D"));
        }
        Ok(changes)
    }

    pub(crate) fn diff(&self, from: &str, to: &str) -> Result<String> {
        run(&mut self.git([
            "diff",
            "--no-color",
            "--no-ext-diff",
            "--no-renames",
            "--src-prefix=a/",
            "--dst-prefix=b/",
            from,
            to,
        ]))
    }

    /// Puts the files that a turn changed back to how they were before it. The undo is saved as a
    /// turn too, so it can be undone. Changes nothing if any of those files changed since.
    pub(crate) fn undo(&self, turn: &Turn) -> Result<usize> {
        let after = turn.after.as_ref().ok_or("the turn is still running")?;
        let current = self.snapshot("undo")?;
        let changed = self.changes(&turn.before, after)?;
        let since = self.changes(after, &current)?;
        let newer: Vec<&str> = changed
            .iter()
            .filter(|(path, _)| since.iter().any(|(other, _)| other == path))
            .map(|(path, _)| path.as_str())
            .collect();
        if !newer.is_empty() {
            return Err(format!("changed since that turn: {}", newer.join(", ")));
        }

        let id = now_ms();
        run(&mut self.git(["update-ref", &format!("{REFS}/{id}/before"), &current]))?;
        let index = self.git_dir.join("rexkit-review-undo-index");
        run(self
            .git(["read-tree", &turn.before])
            .env("GIT_INDEX_FILE", &index))?;
        let before = self.changes(after, &turn.before)?;
        let mut restore = Vec::new();
        for (path, existed) in &before {
            if *existed {
                restore.extend_from_slice(path.as_bytes());
                restore.push(0);
            } else {
                fs::remove_file(self.root.join(path)).map_err(|err| format!("{path}: {err}"))?;
            }
        }
        let result = feed(
            self.git(["checkout-index", "--force", "-z", "--stdin"])
                .env("GIT_INDEX_FILE", &index),
            &restore,
        );
        let _ = fs::remove_file(index);
        result?;
        self.end(id)?;
        Ok(before.len())
    }
}

fn run(command: &mut Command) -> Result<String> {
    feed(command, &[])
}

/// Runs a command with `input` on its standard input, and returns its trimmed output.
fn feed(command: &mut Command, input: &[u8]) -> Result<String> {
    let failed = |err| format!("can't run git: {err}");
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(failed)?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input).map_err(failed)?;
    }
    let output = child.wait_with_output().map_err(failed)?;
    if !output.status.success() {
        let error = String::from_utf8_lossy(&output.stderr);
        return Err(error.lines().next().unwrap_or("git failed").to_owned());
    }
    Ok(String::from_utf8_lossy(&output.stdout)
        .trim_end_matches('\n')
        .to_owned())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    /// A new repository in a temporary directory, removed when dropped.
    pub(crate) struct TempRepo(pub Repo);

    impl TempRepo {
        pub(crate) fn new() -> Self {
            static COUNT: AtomicU32 = AtomicU32::new(0);
            let n = COUNT.fetch_add(1, Ordering::Relaxed);
            let dir =
                std::env::temp_dir().join(format!("rexkit-review-{}-{n}", std::process::id()));
            fs::create_dir_all(&dir).unwrap();
            run(Command::new("git").arg("-C").arg(&dir).args(["init", "-q"])).unwrap();
            run(Command::new("git")
                .arg("-C")
                .arg(&dir)
                .args(["config", "core.autocrlf", "false"]))
            .unwrap();
            Self(Repo::find(&dir).unwrap())
        }

        pub(crate) fn write(&self, path: &str, text: &str) {
            let path = self.0.root.join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, text).unwrap();
        }

        pub(crate) fn read(&self, path: &str) -> Option<String> {
            fs::read_to_string(self.0.root.join(path)).ok()
        }

        pub(crate) fn turn(&self, id: u64, change: impl FnOnce()) -> Turn {
            self.0.begin(id, "claude-code").unwrap();
            change();
            self.0.end(id).unwrap();
            self.0.turns().unwrap().pop().unwrap()
        }
    }

    impl Drop for TempRepo {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0.root);
        }
    }

    #[test]
    fn undo_restores_edits_deletions_and_new_files_and_can_be_undone() {
        let repo = TempRepo::new();
        repo.write("edited.txt", "old\n");
        repo.write("deleted é.txt", "gone\n");
        repo.write("mine.txt", "mine\n");
        run(&mut repo.0.git(["add", "mine.txt"])).unwrap();
        let turn = repo.turn(1, || {
            repo.write("edited.txt", "new\n");
            repo.write("dir/added.txt", "added\n");
            fs::remove_file(repo.0.root.join("deleted é.txt")).unwrap();
        });
        // Changes to other files don't get in the way, and stay.
        repo.write("mine.txt", "changed\n");

        assert_eq!(repo.0.undo(&turn), Ok(3));
        assert_eq!(repo.read("edited.txt").unwrap(), "old\n");
        assert_eq!(repo.read("deleted é.txt").unwrap(), "gone\n");
        assert_eq!(repo.read("dir/added.txt"), None);
        assert_eq!(repo.read("mine.txt").unwrap(), "changed\n");
        let staged = run(&mut repo.0.git(["diff", "--cached", "--name-only"])).unwrap();
        assert_eq!(staged, "mine.txt", "the user's index is untouched");

        let undo = repo.0.turns().unwrap().pop().unwrap();
        assert_eq!(undo.app, "undo");
        assert_eq!(repo.0.undo(&undo), Ok(3));
        assert_eq!(repo.read("edited.txt").unwrap(), "new\n");
        assert_eq!(repo.read("dir/added.txt").unwrap(), "added\n");
    }

    #[test]
    fn undo_refuses_to_lose_newer_changes() {
        let repo = TempRepo::new();
        repo.write("a.txt", "1\n");
        repo.write("b.txt", "1\n");
        let turn = repo.turn(1, || {
            repo.write("a.txt", "2\n");
            repo.write("b.txt", "2\n");
        });
        repo.write("b.txt", "3\n");
        assert!(repo.0.undo(&turn).unwrap_err().contains("b.txt"));
        assert_eq!(repo.read("a.txt").unwrap(), "2\n");
        assert_eq!(repo.read("b.txt").unwrap(), "3\n");
        assert_eq!(repo.0.turns().unwrap().len(), 1);
    }

    #[test]
    fn a_turn_without_changes_is_forgotten_and_ignored_files_stay_out() {
        let repo = TempRepo::new();
        repo.write(".gitignore", "secret\n");
        repo.0.begin(1, "claude-code").unwrap();
        repo.write("secret", "x");
        repo.0.end(1).unwrap();
        assert_eq!(repo.0.turns().unwrap(), []);
    }

    #[test]
    fn old_turns_are_pruned() {
        let repo = TempRepo::new();
        for id in 1..=KEEP as u64 + 2 {
            repo.0.begin(id, "x").unwrap();
        }
        let turns = repo.0.turns().unwrap();
        assert_eq!((turns.len(), turns[0].id), (KEEP, 3));
    }
}
