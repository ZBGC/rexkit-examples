#![cfg_attr(test, allow(clippy::unwrap_used))]

//! Shows what a coding agent changed in each turn, beside the agent. A turn can be undone, and
//! comments on its lines can be sent to the agent together.

mod diff;

use diff::Row;
use rexkit_agents::{work, Follower, Repo, Turn};
use rexkit_block::{
    process::home_dir,
    task,
    widgets::{truncate, width, List, TextInput},
    AgentStatus, BlockLuaOptions, BlockMethodSpec, BlockSpec, Frame, KeyEvent, MouseEvent,
    MouseKind, RexBlock, RexCall, Span, Style,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    error::Error,
    fmt::Write as _,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// The diff starts on this row, below the title and a blank line.
const TOP: u16 = 3;
const GREEN: &str = "#6fc28b";
const RED: &str = "#e0605a";
const AMBER: &str = "#e0a050";
const BLUE: &str = "#7aa2f7";
/// The chat block, which takes questions about a line.
const CHAT: &str = "dev.rexkit.chat.window";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Comment {
    turn: u64,
    path: String,
    /// Row of the diff, and what it says.
    row: usize,
    line: usize,
    code: String,
    text: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
enum Mode {
    #[default]
    Browse,
    Comment(TextInput),
    ConfirmUndo,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Review {
    /// Saves the agent's turns.
    follower: Follower,
    /// The turn on screen. Without one, the latest is.
    shown: Option<u64>,
    list: List,
    comments: Vec<Comment>,
    mode: Mode,
    notice: String,
    /// Send the comments once the agent can take them.
    sending: bool,
    /// What was last sent to the chat, in case no chat is open.
    asked: Value,
    page: usize,
    #[serde(skip)]
    calls: Vec<RexCall>,
}

/// Everything read from Git for one event.
struct View {
    turns: Vec<Turn>,
    at: usize,
    rows: Vec<Row>,
}

impl View {
    fn turn(&self) -> Option<&Turn> {
        self.turns.get(self.at)
    }
}

impl Review {
    fn view(&self) -> View {
        let repo = self.follower.repo();
        let turns = repo.and_then(|repo| repo.turns().ok()).unwrap_or_default();
        let at = self
            .shown
            .and_then(|id| turns.iter().position(|turn| turn.id == id))
            .unwrap_or_else(|| turns.len().saturating_sub(1));
        let rows = turns
            .get(at)
            .and_then(|turn| repo?.diff(turn).ok())
            .map(|text| diff::parse(&text))
            .unwrap_or_default();
        View { turns, at, rows }
    }

    fn message(&self) -> String {
        let mut text = "Review comments on your last changes:\n".to_owned();
        for comment in &self.comments {
            let code = comment.code.trim();
            let _ = write!(
                text,
                "\n{}:{} `{code}`\n{}\n",
                comment.path, comment.line, comment.text
            );
        }
        text
    }

    /// Sends the comments if the agent is at its prompt. Enter could approve something for an
    /// agent that is asking, and one that is working may start to ask at any moment.
    fn send(&mut self) {
        if !self.sending {
            return;
        }
        if self.comments.is_empty() {
            self.sending = false;
            return;
        }
        let Some(agent) = self.follower.agent() else {
            "No agent to send to".clone_into(&mut self.notice);
            self.sending = false;
            return;
        };
        let app = agent.app.as_deref().unwrap_or("agent");
        if !matches!(agent.state.as_str(), "idle" | "done") {
            self.notice = format!("Sending when {app} is done");
            return;
        }
        let text = self.message();
        self.calls
            .push(RexCall::submit(&agent.session_id, &agent.block_id, &text));
        self.notice = format!("Sent {} to {app}", count(self.comments.len(), "comment"));
        self.comments.clear();
        self.sending = false;
    }

    /// Where a comment on the selected row would go.
    fn target(&self, view: &View) -> Option<Comment> {
        let row = self.list.selected;
        let (line, code) = match view.rows.get(row)? {
            Row::Same(line, code) | Row::Added(line, code) | Row::Removed(line, code) => {
                (*line, code.clone())
            }
            _ => return None,
        };
        Some(Comment {
            turn: view.turn()?.id,
            path: diff::path_at(&view.rows, row)?.to_owned(),
            row,
            line,
            code,
            text: String::new(),
        })
    }

    /// Puts the selected line, and its comment, in the input of the open chat.
    fn ask(&mut self, view: &View) {
        let (Some(repo), Some(line)) = (self.follower.repo(), self.target(view)) else {
            "Select a line to ask about".clone_into(&mut self.notice);
            return;
        };
        let note = self
            .comment_at(line.turn, line.row)
            .map_or("", |at| &self.comments[at].text);
        self.asked = json!({
            "directory": repo.root(),
            "path": line.path,
            "line": line.line,
            "text": line.code,
            "note": note,
        });
        self.calls
            .push(RexCall::message(Some(CHAT), "selection", &self.asked));
        "Added to the chat".clone_into(&mut self.notice);
    }

    /// Opens a chat beside this block, with the line that no chat was there to take.
    fn open_chat(&mut self) {
        let Some(agent) = self.follower.agent() else {
            "Open a chat first".clone_into(&mut self.notice);
            return;
        };
        let options = json!({ "dir": self.asked["directory"], "selection": self.asked });
        self.calls.push(RexCall::new(
            "session.new_split",
            json!({
                "session_id": agent.session_id,
                "direction": "horizontal",
                "side": "after",
                "focus": true,
                "layout": { "block": { "flavor": CHAT, "label": "chat", "options": options } },
            }),
        ));
        "Opened a chat".clone_into(&mut self.notice);
    }

    fn go(&mut self, view: &View, step: isize) {
        let at = view.at.saturating_add_signed(step);
        if let Some(turn) = view.turns.get(at) {
            // On the latest turn, keep showing the latest as new ones arrive.
            self.shown = (at + 1 < view.turns.len()).then_some(turn.id);
            self.list = List::default();
        }
    }

    fn jump_file(&mut self, view: &View, forward: bool) {
        let mut files = view
            .rows
            .iter()
            .enumerate()
            .filter(|(_, row)| matches!(row, Row::File { .. }))
            .map(|(at, _)| at);
        let selected = self.list.selected;
        let next = if forward {
            files.find(|&at| at > selected)
        } else {
            files.rfind(|&at| at < selected)
        };
        self.list.selected = next.unwrap_or(selected);
    }

    fn browse(&mut self, event: &KeyEvent) {
        let view = self.view();
        let len = view.rows.len();
        if self.list.on_key(event, len, self.page) {
            self.list.settle(len, self.page);
            return;
        }
        if event.ctrl || event.alt {
            return;
        }
        self.notice.clear();
        match event.key.as_str() {
            "[" | "Left" => self.go(&view, -1),
            "]" | "Right" => self.go(&view, 1),
            "n" => self.jump_file(&view, true),
            "p" => self.jump_file(&view, false),
            "c" | "Enter" => match self.target(&view) {
                Some(target) => {
                    let mut input = TextInput::default();
                    if let Some(at) = self.comment_at(target.turn, target.row) {
                        input.set(self.comments[at].text.clone());
                    }
                    self.mode = Mode::Comment(input);
                }
                None => "Select a line to comment on".clone_into(&mut self.notice),
            },
            "x" => {
                let turn = view.turn().map_or(0, |turn| turn.id);
                if let Some(at) = self.comment_at(turn, self.list.selected) {
                    self.comments.remove(at);
                }
            }
            "a" => self.ask(&view),
            "s" if self.comments.is_empty() => "No comments yet".clone_into(&mut self.notice),
            "s" => {
                self.sending = true;
                self.send();
            }
            "u" => match view.turn() {
                Some(turn) if turn.after.is_some() => self.mode = Mode::ConfirmUndo,
                _ => "Nothing to undo".clone_into(&mut self.notice),
            },
            _ => {}
        }
        self.list.settle(len, self.page);
    }

    fn comment_at(&self, turn: u64, row: usize) -> Option<usize> {
        self.comments
            .iter()
            .position(|comment| comment.turn == turn && comment.row == row)
    }

    fn save_comment(&mut self, text: String) {
        let view = self.view();
        let Some(mut comment) = self.target(&view) else {
            return;
        };
        if let Some(at) = self.comment_at(comment.turn, comment.row) {
            self.comments.remove(at);
        }
        if !text.trim().is_empty() {
            comment.text = text;
            self.comments.push(comment);
        }
    }

    fn undo(&mut self) {
        let busy = self
            .follower
            .agent()
            .is_some_and(|agent| matches!(agent.state.as_str(), "working" | "blocked"));
        let view = self.view();
        self.notice = match (self.follower.repo(), view.turn()) {
            _ if busy => "Not while the agent is working".to_owned(),
            (Some(repo), Some(turn)) => match repo.undo(turn) {
                Ok(files) => {
                    self.shown = None;
                    self.list = List::default();
                    format!("Undid {}. Press u again to redo", count(files, "file"))
                }
                Err(err) => format!("Can't undo: {err}"),
            },
            _ => "Nothing to undo".to_owned(),
        };
    }

    fn header(&self, view: &View) -> Vec<Span> {
        let dim = Style::plain().dim();
        let Some(repo) = self.follower.repo() else {
            return vec![Span::styled("Review", Style::plain().bold())];
        };
        let mut spans = vec![Span::styled(repo.name(), Style::plain().bold())];
        if let Some(turn) = view.turn() {
            let place = format!("  turn {} of {}", view.at + 1, view.turns.len());
            spans.push(Span::raw(place));
            let ago = ago(now_ms().saturating_sub(turn.id) / 1000);
            spans.push(Span::styled(format!("  {} · {ago}  ", turn.app), dim));
            let (mut files, mut plus, mut minus) = (0, 0, 0);
            for row in &view.rows {
                if let Row::File { added, removed, .. } = row {
                    files += 1;
                    plus += added;
                    minus += removed;
                }
            }
            if turn.after.is_some() {
                spans.push(Span::raw(count(files, "file")));
                spans.push(Span::styled(format!(" +{plus}"), Style::plain().fg(GREEN)));
                spans.push(Span::styled(format!(" −{minus}"), Style::plain().fg(RED)));
            }
        }
        spans
    }

    fn row(&self, row: &Row, at: usize, cells: usize, turn: u64) -> Vec<Span> {
        let dim = Style::plain().dim();
        let selected = at == self.list.selected;
        let mark = Span::styled(if selected { "▌" } else { " " }, Style::plain().fg(BLUE));
        let line = |number: &usize, sign: &str, text: &str, style: Style| {
            let comment = self.comment_at(turn, at).map(|i| &self.comments[i].text);
            let note = comment.map_or_else(String::new, |text| {
                format!("  ◆ {}", truncate(&text.replace('\n', " "), cells / 2))
            });
            let room = cells.saturating_sub(7 + width(&note));
            let code = truncate(&text.replace('\t', "    "), room);
            let style = if selected { style.bold() } else { style };
            vec![
                mark.clone(),
                Span::styled(format!("{number:>4} "), dim.clone()),
                Span::styled(format!("{sign}{code}"), style),
                Span::styled(note, Style::plain().fg(AMBER)),
            ]
        };
        match row {
            Row::File {
                path,
                added,
                removed,
            } => vec![
                mark,
                Span::styled(
                    truncate(path, cells.saturating_sub(14)),
                    Style::plain().fg(BLUE).bold(),
                ),
                Span::styled(format!("  +{added} −{removed}"), dim),
            ],
            Row::Hunk(context) => vec![
                mark,
                Span::styled(
                    truncate(&format!("  ⋯ {context}"), cells.saturating_sub(2)),
                    dim,
                ),
            ],
            Row::Note(text) => vec![mark, Span::styled(format!("  {text}"), dim)],
            Row::Same(number, text) => line(number, " ", text, dim.clone()),
            Row::Added(number, text) => line(number, "+", text, Style::plain().fg(GREEN)),
            Row::Removed(number, text) => line(number, "-", text, Style::plain().fg(RED)),
        }
    }

    fn empty_text(&self, view: &View) -> &'static str {
        match (self.follower.repo(), self.follower.agent()) {
            (None, None) => "Waiting for a coding agent in a Git repository",
            (None, Some(_)) => "The agent isn't in a Git repository",
            _ if view.turn().is_some() => "Working…",
            _ => "Changes show up here after the agent's next turn",
        }
    }
}

fn now_ms() -> u64 {
    let time = SystemTime::now().duration_since(UNIX_EPOCH);
    time.map_or(0, |time| {
        u64::try_from(time.as_millis()).unwrap_or(u64::MAX)
    })
}

fn count(n: usize, noun: &str) -> String {
    format!("{n} {noun}{}", if n == 1 { "" } else { "s" })
}

fn ago(seconds: u64) -> String {
    match seconds {
        0..=59 => "just now".to_owned(),
        60..=3599 => format!("{}m ago", seconds / 60),
        3600..=86_399 => format!("{}h ago", seconds / 3600),
        _ => format!("{}d ago", seconds / 86_400),
    }
}

impl RexBlock for Review {
    fn spec(&self) -> BlockSpec {
        BlockSpec {
            flavor: "dev.rexkit.review.turns".to_owned(),
            plugin_name: "rexkit_review".to_owned(),
            action_name: "rexkit_review_open".to_owned(),
            title: "Review".to_owned(),
            category: "Agents".to_owned(),
            keywords: "diff turn undo comment claude antigravity checkpoint".to_owned(),
            description: "What your coding agent changed each turn, with undo and comments."
                .to_owned(),
            binary_name: "rexkit-review".to_owned(),
            daemon_args: Vec::new(),
            methods: vec![BlockMethodSpec {
                name: "turns".to_owned(),
                description: "List the saved turns.".to_owned(),
                args: BTreeMap::new(),
                keys: None,
            }],
        }
    }

    fn on_init(&mut self, state: Option<Value>) {
        *self = state
            .and_then(|state| serde_json::from_value(state).ok())
            .unwrap_or_default();
    }

    fn on_options(&mut self, options: Value) {
        let dir = options["dir"].as_str().map(|dir| {
            let home = dir
                .strip_prefix("~/")
                .and_then(|rest| Some(home_dir()?.join(rest)));
            let dir = home.unwrap_or_else(|| dir.into());
            Repo::find(&dir).map_or(dir, |repo| repo.root().to_owned())
        });
        self.follower.set_directory(dir);
    }

    fn save_state(&self) -> Option<Value> {
        serde_json::to_value(self).ok()
    }

    fn take_calls(&mut self) -> Vec<RexCall> {
        std::mem::take(&mut self.calls)
    }

    fn on_call_failed(&mut self, method: &str, error: &str) {
        match method {
            RexCall::MESSAGE => self.open_chat(),
            "session.new_split" => {
                "Couldn't open a chat. Is rexkit-chat installed?".clone_into(&mut self.notice);
            }
            _ => self.notice = format!("Couldn't send: {error}"),
        }
    }

    fn on_agents(&mut self, agents: &[AgentStatus]) {
        self.follower.update(agents);
        if let Some(error) = self.follower.take_error() {
            self.notice = error;
        }
        self.send();
    }

    fn on_key(&mut self, event: KeyEvent) {
        match &mut self.mode {
            Mode::Browse => self.browse(&event),
            Mode::ConfirmUndo => {
                self.mode = Mode::Browse;
                if event.key == "y" {
                    self.undo();
                }
            }
            Mode::Comment(input) => {
                if input.on_key(&event) {
                    return;
                }
                match event.key.as_str() {
                    "Enter" => {
                        let text = input.take();
                        self.save_comment(text);
                        self.mode = Mode::Browse;
                    }
                    "Esc" => self.mode = Mode::Browse,
                    _ => {}
                }
            }
        }
    }

    fn on_paste(&mut self, text: &str) {
        if let Mode::Comment(input) = &mut self.mode {
            input.insert(text);
        }
    }

    fn on_mouse(&mut self, event: MouseEvent) {
        if self.mode != Mode::Browse
            || !matches!(
                event.kind,
                MouseKind::Down | MouseKind::ScrollUp | MouseKind::ScrollDown
            )
        {
            return;
        }
        let len = self.view().rows.len();
        self.list.on_mouse(&event, TOP, len, self.page);
        self.list.settle(len, self.page);
    }

    fn on_method(&mut self, name: &str, _args: Value) -> Result<Value, String> {
        if name != "turns" {
            return Err(format!("unknown method: {name}"));
        }
        let repo = self.follower.repo().ok_or("no repository")?;
        let turns = repo.turns().map_err(|err| err.to_string())?;
        let turns = turns.iter().map(|turn| {
            json!({ "id": turn.id, "app": turn.app, "before": turn.before, "after": turn.after })
        });
        Ok(turns.collect())
    }

    fn on_resize(&mut self, _width: u16, height: u16) {
        self.page = usize::from(height.saturating_sub(TOP + 2)).max(1);
    }

    fn render(&self, frame: &mut Frame) {
        let view = self.view();
        let cells = usize::from(frame.width);
        frame.print(2, 1, self.header(&view));
        let dim = Style::plain().dim();
        if view.rows.is_empty() {
            frame.print_styled(2, TOP, self.empty_text(&view), dim.clone());
        }
        let turn = view.turn().map_or(0, |turn| turn.id);
        for (y, at) in (TOP..).zip(self.list.visible(view.rows.len(), self.page)) {
            frame.print(1, y, self.row(&view.rows[at], at, cells, turn));
        }

        let amber = Style::plain().fg(AMBER);
        let bottom = frame.height;
        match &self.mode {
            Mode::Comment(input) => {
                let (rows, at) = input.rows(cells.saturating_sub(13).max(1));
                let mut spans = vec![Span::styled("Comment: ", amber)];
                spans.extend(rows.into_iter().nth(at).unwrap_or_default());
                frame.print(2, bottom.saturating_sub(1), spans);
                frame.print_styled(2, bottom, "enter save · esc cancel", dim);
            }
            Mode::ConfirmUndo => {
                frame.print_styled(
                    2,
                    bottom,
                    "Put these files back to how they were before this turn? y/n",
                    amber,
                );
            }
            Mode::Browse => {
                let notice = truncate(&self.notice, cells.saturating_sub(3));
                frame.print_styled(2, bottom.saturating_sub(1), notice, amber);
                let send = match self.comments.len() {
                    0 => String::new(),
                    n => format!(" · s send {}", count(n, "comment")),
                };
                let keys = format!("[ ] turn · n p file · c comment{send} · a ask chat · u undo");
                frame.print_styled(2, bottom, truncate(&keys, cells.saturating_sub(3)), dim);
            }
        }
    }
}

fn main() -> Result<(), Box<dyn Error>> {
    // Turns are saved in the background.
    if task::serve(|name, input, _| {
        work(name, &input).unwrap_or_else(|| Err(format!("unknown work: {name}")))
    }) {
        return Ok(());
    }
    let options = BlockLuaOptions::default()
        .tick_interval(Duration::from_secs(1))
        .watch_agents();
    Ok(rexkit_block::run(Review::default(), &options)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        fs,
        path::PathBuf,
        process::Command,
        sync::atomic::{AtomicU32, Ordering},
    };

    /// A new repository in a temporary directory, removed when dropped.
    struct TempRepo(Repo);

    impl TempRepo {
        /// With a turn that changes `a.rs` from "one" to "two".
        fn with_turn() -> Self {
            static COUNT: AtomicU32 = AtomicU32::new(0);
            let n = COUNT.fetch_add(1, Ordering::Relaxed);
            let dir =
                std::env::temp_dir().join(format!("rexkit-review-{}-{n}", std::process::id()));
            fs::create_dir_all(&dir).unwrap();
            for args in [
                &["init", "-q"][..],
                &["config", "core.autocrlf", "false"][..],
            ] {
                let git = Command::new("git").arg("-C").arg(&dir).args(args).status();
                assert!(git.unwrap().success());
            }
            let repo = Self(Repo::find(&dir).unwrap());
            fs::write(repo.file(), "one\n").unwrap();
            repo.0.begin(1, "claude-code", "block:1").unwrap();
            fs::write(repo.file(), "two\n").unwrap();
            repo.0.end(1, "block:1", true).unwrap().unwrap();
            repo
        }

        fn file(&self) -> PathBuf {
            self.0.root().join("a.rs")
        }

        fn text(&self) -> String {
            fs::read_to_string(self.file()).unwrap()
        }
    }

    impl Drop for TempRepo {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(self.0.root());
        }
    }

    fn press(review: &mut Review, keys: &[&str]) {
        for key in keys {
            review.on_key(KeyEvent {
                key: (*key).to_owned(),
                ctrl: false,
                alt: false,
                shift: false,
            });
        }
    }

    fn agent(state: &str) -> AgentStatus {
        AgentStatus {
            session_id: "session:1".to_owned(),
            block_id: "block:1".to_owned(),
            app: Some("claude-code".to_owned()),
            state: state.to_owned(),
            ..AgentStatus::default()
        }
    }

    fn review(repo: &TempRepo) -> Review {
        let mut review = Review::default();
        review.on_options(json!({ "dir": repo.0.root() }));
        review.on_resize(80, 24);
        review.on_agents(&[agent("idle")]);
        review
    }

    #[test]
    fn comments_wait_until_the_agent_is_at_its_prompt() {
        let repo = TempRepo::with_turn();
        let mut review = review(&repo);
        review.on_agents(&[agent("blocked")]);
        // The file, its hunk, "-one", "+two".
        press(
            &mut review,
            &["Down", "Down", "Down", "c", "w", "h", "y", "Enter", "s"],
        );
        assert_eq!(review.take_calls(), []);
        review.on_agents(&[agent("done")]);
        let calls = review.take_calls();
        assert_eq!(calls.len(), 1);
        let text = calls[0].params["args"]["parts"][0]["paste"]
            .as_str()
            .unwrap();
        assert!(text.contains("a.rs:1 `two`\nwhy"), "{text}");
        assert_eq!(review.comments, []);
    }

    #[test]
    fn undo_needs_a_yes_and_an_agent_at_rest() {
        let repo = TempRepo::with_turn();
        let mut review = review(&repo);
        press(&mut review, &["u", "n"]);
        assert_eq!(repo.text(), "two\n");
        review.on_agents(&[agent("blocked")]);
        press(&mut review, &["u", "y"]);
        assert_eq!(repo.text(), "two\n");
        review.on_agents(&[agent("done")]);
        press(&mut review, &["u", "y"]);
        assert_eq!(repo.text(), "one\n");
    }

    #[test]
    fn a_line_goes_to_the_chat_or_opens_one() {
        let repo = TempRepo::with_turn();
        let mut review = review(&repo);
        press(&mut review, &["Down", "Down", "Down", "a"]);
        let calls = review.take_calls();
        assert_eq!(calls[0].method, RexCall::MESSAGE);
        assert_eq!(calls[0].params["to"], CHAT);
        review.on_call_failed(RexCall::MESSAGE, "no block took the message");
        let calls = review.take_calls();
        assert_eq!(calls[0].method, "session.new_split");
        let options = &calls[0].params["layout"]["block"]["options"];
        assert_eq!(options["selection"]["path"], "a.rs");
        assert_eq!(options["selection"]["text"], "two");
    }
}
