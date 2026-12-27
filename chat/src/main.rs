#![cfg_attr(test, allow(clippy::unwrap_used))]

//! A chat window for Claude Code and Antigravity in a Rex pane.
//!
//! It runs their own commands, with the user's own sign-in, and never with permission to do
//! everything: a chat can read files, or also edit them.

mod answer;
mod models;
mod store;
mod text;

use rexkit_agents::{Access, Agent, Model};
use rexkit_block::{
    process::{home_dir, run_in_background},
    widgets::{rounded_box, truncate, width, List, TextInput},
    BlockLuaOptions, BlockMethodSpec, BlockSpec, Frame, KeyEvent, Message as BlockMessage,
    MouseEvent, MouseKind, RexBlock, Span, Style,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    env,
    error::Error,
    fmt::Write as _,
    fs, io,
    path::{Path, PathBuf},
    time::Duration,
};
use store::{ids, now_ms, read, write, Chat, Choices, Files, Live, Message};

const BLUE: &str = "#7aa2f7";
const RED: &str = "#e0605a";
/// Width of the chat list, which only shows in blocks at least `WIDE` cells wide.
const SIDEBAR: u16 = 28;
const WIDE: u16 = 76;
/// The most rows of the input to show.
const INPUT_ROWS: usize = 6;
/// The widest that the input gets on the start screen, and the most models to show at once.
const START_WIDTH: u16 = 72;
const PICKER_ROWS: usize = 10;

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Window {
    /// The chat on screen. Without one, the next message starts a new chat.
    id: Option<String>,
    /// Settings for a new chat.
    draft: Chat,
    input: TextInput,
    /// Rows scrolled up from the newest message.
    scroll: usize,
    notice: String,
    /// The open list of models.
    picker: Option<List>,
    /// Whether nothing has been saved yet, so that the options still apply.
    #[serde(skip)]
    fresh: bool,
    #[serde(skip)]
    size: (u16, u16),
}

/// Where things are drawn, for a block of a certain size.
struct Layout {
    left: u16,
    width: u16,
    /// Rows for messages.
    page: usize,
    /// The input box, without its line of settings below.
    input: Area,
}

#[derive(Clone, Copy)]
struct Area {
    x: u16,
    y: u16,
    width: u16,
    height: u16,
}

impl Area {
    const fn holds(self, x: u16, y: u16) -> bool {
        x >= self.x && x < self.x + self.width && y >= self.y && y < self.y + self.height
    }

    /// Cells for text: the width without borders and padding.
    fn cells(self) -> usize {
        usize::from(self.width.saturating_sub(5)).max(1)
    }
}

impl Window {
    fn files(&self) -> Option<Files> {
        self.id.as_deref().map(Files::of)
    }

    fn chat(&self) -> Chat {
        let saved = self.files().and_then(|files| read(&files.chat()));
        saved.unwrap_or_else(|| self.draft.clone())
    }

    fn live(&self) -> Option<Live> {
        read(&self.files()?.live())
    }

    fn layout(&self) -> Layout {
        let (width, height) = self.size;
        let left = if width >= WIDE { SIDEBAR } else { 0 };
        let width = width - left;
        let start = self.id.is_none();
        let mut input = Area {
            x: left + 2,
            y: 1,
            width: width.saturating_sub(3),
            height: 3,
        };
        if start && input.width > START_WIDTH {
            input.width = START_WIDTH;
            input.x = left + 1 + (width - START_WIDTH) / 2;
        }
        let (rows, _) = self.input.rows(input.cells());
        input.height = u16::try_from(rows.len().min(INPUT_ROWS)).unwrap_or(1) + 2;
        // A line of settings goes below the box.
        let bottom = height.saturating_sub(input.height).max(1);
        // A new chat starts in the middle, and moves down with its first message.
        let middle = (height / 2).saturating_sub(input.height / 2).max(1);
        input.y = if start { middle.min(bottom) } else { bottom };
        Layout {
            left,
            width,
            page: usize::from(input.y.saturating_sub(3)),
            input,
        }
    }

    fn send(&mut self) -> io::Result<()> {
        let text = self.input.text().trim().to_owned();
        if text.is_empty() {
            return Ok(());
        }
        if self.live().is_some_and(|live| !live.stalled()) {
            "Wait for the answer, or press esc to stop it".clone_into(&mut self.notice);
            return Ok(());
        }
        let mut chat = self.chat();
        if chat.dir.as_os_str().is_empty() {
            chat.dir = home_dir().unwrap_or_else(env::temp_dir);
        }
        chat.messages.push(Message {
            user: true,
            text,
            seconds: 0,
            failed: false,
        });
        let id = self.id.get_or_insert_with(|| now_ms().to_string());
        let files = Files::of(id);
        write(&files.chat(), &chat)?;
        let _ = fs::remove_file(files.stop());
        let live = Live {
            started: now_ms(),
            updated: now_ms(),
            ..Live::default()
        };
        write(&files.live(), &live)?;
        run_in_background(&["answer", id])?;
        self.input.take();
        self.scroll = 0;
        Ok(())
    }

    fn stop(&self) -> io::Result<()> {
        let Some(files) = self.files() else {
            return Ok(());
        };
        match self.live() {
            Some(live) if live.stalled() => fs::remove_file(files.live()),
            Some(_) => fs::write(files.stop(), ""),
            None => Ok(()),
        }
    }

    fn open(&mut self, id: Option<String>) {
        if id.is_none() {
            // A new chat starts with the current one's settings.
            let chat = self.chat();
            self.draft = Chat {
                agent: chat.agent,
                model: chat.model,
                access: chat.access,
                dir: chat.dir,
                ..Chat::default()
            };
        }
        self.id = id;
        self.scroll = 0;
        self.picker = None;
    }

    /// Opens the chat `step` places down the list. The new chat is above the first one.
    fn go(&mut self, step: isize) {
        let ids = ids();
        let at = self
            .id
            .as_ref()
            .and_then(|id| ids.iter().position(|i| i == id));
        let place = at.map_or(0, |at| at + 1).saturating_add_signed(step);
        let id = place
            .checked_sub(1)
            .map(|at| at.min(ids.len().saturating_sub(1)));
        self.open(id.and_then(|at| ids.get(at).cloned()));
    }

    /// Changes the chat's settings, unless the agent is using them.
    fn change(&mut self, change: impl FnOnce(&mut Chat)) -> io::Result<()> {
        if self.live().is_some() {
            "Not during an answer".clone_into(&mut self.notice);
            return Ok(());
        }
        let mut chat = self.chat();
        change(&mut chat);
        if let Some(files) = self.files() {
            return write(&files.chat(), &chat);
        }
        self.draft = chat;
        Ok(())
    }

    fn change_agent(&mut self) -> io::Result<()> {
        if self.id.is_some() {
            "Start a new chat (ctrl+n) to change the agent".clone_into(&mut self.notice);
            return Ok(());
        }
        let mut choices = Choices::load();
        choices.agent = match self.draft.agent {
            Agent::Claude => Agent::Antigravity,
            _ => Agent::Claude,
        };
        self.draft.agent = choices.agent;
        self.draft.model.clone_from(choices.model(choices.agent));
        choices.save()
    }

    /// The names in the list of models. The first stands for the agent's own default.
    fn picks(&self) -> Vec<Option<Model>> {
        let models = models::list(self.chat().agent);
        std::iter::once(None)
            .chain(models.into_iter().map(Some))
            .collect()
    }

    fn open_picker(&mut self) {
        let chat = self.chat();
        models::refresh_if_old(chat.agent);
        let at = self.picks().iter().position(|pick| *pick == chat.model);
        let mut list = List::default();
        list.selected = at.unwrap_or(0);
        self.picker = Some(list);
    }

    fn pick(&mut self, at: usize) -> io::Result<()> {
        self.picker = None;
        let Some(model) = self.picks().into_iter().nth(at) else {
            return Ok(());
        };
        let agent = self.chat().agent;
        self.change(|chat| chat.model.clone_from(&model))?;
        let mut choices = Choices::load();
        *choices.model(agent) = model;
        choices.save()
    }

    /// Handles a key while the list of models is open.
    fn on_picker_key(&mut self, event: &KeyEvent) -> io::Result<()> {
        let count = self.picks().len();
        let Some(list) = &mut self.picker else {
            return Ok(());
        };
        match (event.key.as_str(), event.ctrl) {
            ("Enter", _) => {
                let at = list.selected;
                return self.pick(at);
            }
            ("Esc", _) | ("o", true) => self.picker = None,
            _ => {
                list.on_key(event, count, PICKER_ROWS);
            }
        }
        Ok(())
    }

    /// Where the list of models goes: below the input if it fits, and otherwise above.
    fn picker_area(&self, layout: &Layout) -> Area {
        let rows = self.picks().len().min(PICKER_ROWS);
        let height = u16::try_from(rows).unwrap_or(1) + 2;
        let width = layout.input.width.min(38);
        let below = layout.input.y + layout.input.height + 1;
        Area {
            x: layout.input.x + layout.input.width - width,
            y: if below + height <= self.size.1 + 1 {
                below
            } else {
                layout.input.y.saturating_sub(height).max(1)
            },
            width,
            height,
        }
    }

    fn draw_picker(&self, frame: &mut Frame, layout: &Layout) {
        let Some(list) = &self.picker else {
            return;
        };
        let area = self.picker_area(layout);
        let picks = self.picks();
        let current = self.chat().model;
        let cells = usize::from(area.width.saturating_sub(4));
        let border = Style::plain().fg(BLUE);
        rounded_box(frame, area.x, area.y, area.width, area.height, &border);
        let title = " Model · enter to choose ";
        if area.width > 30 {
            frame.print_styled(area.x + 2, area.y, title, border);
        }
        let rows = list.visible(picks.len(), PICKER_ROWS);
        for (y, at) in (area.y + 1..).zip(rows) {
            let name = picks[at].as_ref().map_or("Default", |model| &model.name);
            let mark = if picks[at] == current { "✓ " } else { "  " };
            let name = truncate(&format!("{mark}{name}"), cells);
            let pad = " ".repeat(cells - width(&name).min(cells));
            let style = if at == list.selected {
                Style::plain().bg("#3a4256").fg("#ffffff")
            } else {
                Style::plain()
            };
            frame.print_styled(area.x + 1, y, format!(" {name}{pad} "), style);
        }
    }

    fn report(&mut self, result: io::Result<()>) {
        if let Err(err) = result {
            self.notice = err.to_string();
        }
    }

    /// Every row of the conversation, with its indent.
    fn rows(chat: &Chat, live: Option<&Live>, cells: usize) -> Vec<(usize, Vec<Span>)> {
        let dim = Style::plain().dim();
        let mut rows = Vec::new();
        for message in &chat.messages {
            if message.user {
                bubble(&mut rows, &message.text, cells);
                continue;
            }
            let label = truncate(&format!("Worked for {}", duration(message.seconds)), cells);
            rows.push((0, vec![Span::styled(label, dim.clone())]));
            rows.push((0, Vec::new()));
            for mut row in text::markdown(&message.text, cells) {
                if message.failed {
                    for span in &mut row {
                        span.style = Some(Style::plain().fg(RED));
                    }
                }
                rows.push((0, row));
            }
            rows.push((0, Vec::new()));
        }
        if let Some(live) = live {
            let seconds = now_ms().saturating_sub(live.started) / 1000;
            let state = if live.stalled() {
                "The agent stopped answering. Press esc, then try again".to_owned()
            } else {
                let spinner = ["◐", "◓", "◑", "◒"][usize::try_from(seconds % 4).unwrap_or(0)];
                let doing = if live.activity.is_empty() {
                    "Working"
                } else {
                    &live.activity
                };
                format!("{spinner} {doing} · {}", duration(seconds))
            };
            let state = truncate(&state.replace('\n', " "), cells);
            rows.push((0, vec![Span::styled(state, dim)]));
            rows.push((0, Vec::new()));
            rows.extend(
                text::markdown(&live.text, cells)
                    .into_iter()
                    .map(|row| (0, row)),
            );
        }
        rows
    }

    fn draw_sidebar(&self, frame: &mut Frame) {
        let dim = Style::plain().dim();
        let cells = usize::from(SIDEBAR) - 5;
        let selected = Style::plain().bg("#3a4256").fg("#ffffff");
        let new = if self.id.is_none() {
            selected.clone()
        } else {
            Style::plain()
        };
        frame.print_styled(2, 2, format!(" {:<cells$}", "+ New chat"), new);
        for (y, id) in (4..frame.height).zip(ids()) {
            let files = Files::of(&id);
            let Some(chat) = read::<Chat>(&files.chat()) else {
                continue;
            };
            let busy = files.live().exists();
            let title = truncate(chat.title(), cells - 2);
            let pad = " ".repeat(cells - 2 - width(&title));
            let style = if self.id.as_ref() == Some(&id) {
                selected.clone()
            } else {
                Style::plain()
            };
            let mut dot = style.clone();
            dot.fg = Some(BLUE.to_owned());
            frame.print(
                2,
                y,
                vec![
                    Span::styled(format!(" {title}{pad}"), style),
                    Span::styled(if busy { "● " } else { "  " }, dot),
                ],
            );
        }
        for y in 1..=frame.height {
            frame.print_styled(SIDEBAR, y, "│", dim.clone());
        }
    }

    fn draw_input(&self, frame: &mut Frame, layout: &Layout, chat: &Chat) {
        let dim = Style::plain().dim();
        let area = layout.input;
        let (x, top) = (area.x, area.y);
        let (rows, cursor) = self.input.rows(area.cells());
        let first = (cursor + 1).saturating_sub(INPUT_ROWS);
        let shown = rows.len().min(INPUT_ROWS);
        rounded_box(frame, x, top, area.width, area.height, &dim);
        for (y, row) in (top + 1..).zip(rows.into_iter().skip(first).take(shown)) {
            frame.print(x + 2, y, row);
        }
        if self.input.is_empty() {
            let hint = format!("Message {}", chat.agent.name());
            frame.print_styled(x + 3, top + 1, hint, dim.clone());
        }
        if !self.notice.is_empty() {
            let notice = truncate(&self.notice, area.cells().saturating_sub(2));
            frame.print_styled(x + 2, top, format!(" {notice} "), Style::plain().fg(RED));
        }
    }

    /// Draws the line below the input: access and folder on the left, and the model on the right.
    fn draw_settings(frame: &mut Frame, layout: &Layout, chat: &Chat) {
        let dim = Style::plain().dim();
        let area = layout.input;
        let y = area.y + area.height;
        let model = model_label(chat, area.cells() * 3 / 5);
        let left = format!("{} · {}", access_name(chat.access), folder(chat));
        let room = area.cells().saturating_sub(width(&model) + 2);
        let left = truncate(&left, room);
        frame.print_styled(area.x + 1, y, &left, dim.clone());
        let keys = "ctrl+o model · ctrl+r access · ctrl+t agent";
        if chat.messages.is_empty() {
            let keys = truncate(keys, area.cells());
            let indent = usize::from(area.width).saturating_sub(width(&keys)) / 2;
            let x = area.x + u16::try_from(indent).unwrap_or(0);
            frame.print_styled(x, y + 2, keys, dim);
        }
        frame.print_styled(model_x(area, &model), y, model, Style::plain().bold());
    }
}

/// The agent and model, such as `Claude · Opus`, or only the model if both don't fit.
fn model_label(chat: &Chat, cells: usize) -> String {
    let agent = chat.agent.name();
    let Some(model) = &chat.model else {
        return truncate(agent, cells);
    };
    let both = format!("{agent} · {}", model.name);
    let label = if width(&both) <= cells {
        &both
    } else {
        &model.name
    };
    truncate(label, cells)
}

fn model_x(area: Area, label: &str) -> u16 {
    (area.x + area.width).saturating_sub(1 + u16::try_from(width(label)).unwrap_or(0))
}

const fn access_name(access: Access) -> &'static str {
    match access {
        Access::Edit => "Can edit files",
        _ => "Read only",
    }
}

/// Text for the input about a line that the user picked in another block.
fn quote(selection: &Value, chat: &Chat) -> String {
    let text = |key: &str| selection[key].as_str().unwrap_or_default();
    // From the chat's folder, where the agent works. The two may name one folder in different ways.
    let real = |dir: &Path| dir.canonicalize().unwrap_or_else(|_| dir.to_owned());
    let full = Path::new(text("directory")).join(text("path"));
    let place = real(Path::new(text("directory")))
        .join(text("path"))
        .strip_prefix(real(&chat.dir))
        .map_or(full, Path::to_owned);
    let mut quote = place.display().to_string();
    if let Some(line) = selection["line"].as_u64() {
        let _ = write!(quote, ":{line}");
    }
    for line in text("text").lines() {
        let _ = write!(quote, "\n> {line}");
    }
    format!("{}\n{}", quote.trim_start(), text("note"))
}

fn folder(chat: &Chat) -> String {
    let home = home_dir().unwrap_or_default();
    if chat.dir.as_os_str().is_empty() || chat.dir == home {
        return "~".to_owned();
    }
    chat.dir.strip_prefix(&home).map_or_else(
        |_| chat.dir.display().to_string(),
        |rest| format!("~/{}", rest.display()),
    )
}

/// Adds the user's message, in a box on the right.
fn bubble(rows: &mut Vec<(usize, Vec<Span>)>, message: &str, cells: usize) {
    let border = Style::plain().dim();
    let most = (cells * 7 / 10).saturating_sub(4).max(1);
    let lines: Vec<&str> = rexkit_block::widgets::wrap(message, most)
        .into_iter()
        .map(|range| &message[range])
        .collect();
    let inner = lines.iter().map(|line| width(line)).max().unwrap_or(0);
    let indent = cells.saturating_sub(inner + 4);
    let edge = "─".repeat(inner + 2);
    rows.push((
        indent,
        vec![Span::styled(format!("╭{edge}╮"), border.clone())],
    ));
    for line in lines {
        let pad = " ".repeat(inner - width(line));
        rows.push((
            indent,
            vec![
                Span::styled("│ ", border.clone()),
                Span::raw(line),
                Span::styled(format!("{pad} │"), border.clone()),
            ],
        ));
    }
    rows.push((indent, vec![Span::styled(format!("╰{edge}╯"), border)]));
    rows.push((0, Vec::new()));
}

fn duration(seconds: u64) -> String {
    match seconds {
        0..=59 => format!("{seconds}s"),
        _ => format!("{}m {:02}s", seconds / 60, seconds % 60),
    }
}

impl RexBlock for Window {
    fn spec(&self) -> BlockSpec {
        let text = BTreeMap::from([("text".to_owned(), "string".to_owned())]);
        BlockSpec {
            flavor: "dev.rexkit.chat.window".to_owned(),
            plugin_name: "rexkit_chat".to_owned(),
            action_name: "rexkit_chat_open".to_owned(),
            title: "Chat".to_owned(),
            category: "Agents".to_owned(),
            keywords: "chat claude antigravity gemini ask".to_owned(),
            description: "Chat with Claude Code or Antigravity.".to_owned(),
            binary_name: "rexkit-chat".to_owned(),
            daemon_args: Vec::new(),
            methods: vec![BlockMethodSpec {
                name: "ask".to_owned(),
                description: "Send a message in the open chat.".to_owned(),
                args: text,
                keys: None,
            }],
        }
    }

    fn on_init(&mut self, state: Option<Value>) {
        let saved = state.and_then(|state| serde_json::from_value(state).ok());
        *self = saved.unwrap_or_else(|| {
            let mut choices = Choices::load();
            let mut window = Self {
                fresh: true,
                ..Self::default()
            };
            window.draft.agent = choices.agent;
            window.draft.model.clone_from(choices.model(choices.agent));
            window
        });
    }

    fn on_options(&mut self, options: Value) {
        if self.draft.dir.as_os_str().is_empty() {
            if let Some(dir) = options["dir"].as_str() {
                let home = dir
                    .strip_prefix("~/")
                    .and_then(|rest| Some(home_dir()?.join(rest)));
                self.draft.dir = home.unwrap_or_else(|| PathBuf::from(dir));
            }
        }
        if self.fresh && options["selection"].is_object() {
            let quote = quote(&options["selection"], &self.draft);
            self.input.set(quote);
        }
    }

    /// Puts a line from another block in the input. The user decides whether to send it.
    fn on_message(&mut self, message: &BlockMessage) {
        if message.topic != "selection" {
            return;
        }
        if !self.input.is_empty() {
            self.input.insert("\n");
        }
        let quote = quote(&message.data, &self.chat());
        self.input.insert(&quote);
    }

    fn on_resize(&mut self, width: u16, height: u16) {
        self.size = (width, height);
    }

    fn save_state(&self) -> Option<Value> {
        serde_json::to_value(self).ok()
    }

    fn on_key(&mut self, event: KeyEvent) {
        self.notice.clear();
        if self.picker.is_some() {
            let result = self.on_picker_key(&event);
            self.report(result);
            return;
        }
        let page = self.layout().page.max(2);
        let result = match (event.key.as_str(), event.ctrl) {
            ("Enter", false) if !event.shift && !event.alt => self.send(),
            ("Esc", _) => self.stop(),
            ("n", true) => {
                self.open(None);
                Ok(())
            }
            ("t", true) => self.change_agent(),
            ("o", true) => {
                self.open_picker();
                Ok(())
            }
            ("r", true) => self.change(|chat| {
                chat.access = match chat.access {
                    Access::Read => Access::Edit,
                    _ => Access::Read,
                };
            }),
            ("Up", true) => {
                self.go(-1);
                Ok(())
            }
            ("Down", true) => {
                self.go(1);
                Ok(())
            }
            ("Pageup", _) => {
                self.scroll += page / 2;
                Ok(())
            }
            ("Pagedown", _) => {
                self.scroll = self.scroll.saturating_sub(page / 2);
                Ok(())
            }
            _ => {
                self.input.on_key(&event);
                Ok(())
            }
        };
        self.report(result);
    }

    fn on_paste(&mut self, text: &str) {
        self.input.insert(text);
    }

    fn on_mouse(&mut self, event: MouseEvent) {
        let layout = self.layout();
        if let Some(list) = &self.picker {
            let area = self.picker_area(&layout);
            let mut list = list.clone();
            let count = self.picks().len();
            let inside = area.holds(event.x, event.y);
            if inside && list.on_mouse(&event, area.y + 1, count, PICKER_ROWS) {
                let at = list.selected;
                self.picker = Some(list);
                if event.kind == MouseKind::Down {
                    let result = self.pick(at);
                    self.report(result);
                }
            } else if event.kind == MouseKind::Down && !inside {
                self.picker = None;
            }
            return;
        }
        let area = layout.input;
        let label = model_label(&self.chat(), area.cells() * 3 / 5);
        if event.kind == MouseKind::Down
            && event.y == area.y + area.height
            && event.x >= model_x(area, &label)
            && event.x < area.x + area.width
        {
            self.open_picker();
            return;
        }
        match event.kind {
            MouseKind::ScrollUp => self.scroll += 3,
            MouseKind::ScrollDown => self.scroll = self.scroll.saturating_sub(3),
            MouseKind::Down if event.x < layout.left => match event.y {
                2 => self.open(None),
                4.. => {
                    if let Some(id) = ids().into_iter().nth(usize::from(event.y - 4)) {
                        self.open(Some(id));
                    }
                }
                _ => {}
            },
            _ => {}
        }
    }

    fn on_tick(&mut self, _elapsed_ms: u64) {
        // Scrolling can't go past the first message.
        let layout = self.layout();
        let cells = usize::from(layout.width.saturating_sub(5));
        let rows = Self::rows(&self.chat(), self.live().as_ref(), cells).len();
        self.scroll = self.scroll.min(rows.saturating_sub(layout.page));
    }

    fn on_method(&mut self, name: &str, args: Value) -> Result<Value, String> {
        if name != "ask" {
            return Err(format!("unknown method: {name}"));
        }
        self.input.set(args["text"].as_str().ok_or("missing text")?);
        self.notice.clear();
        self.send().map_err(|err| err.to_string())?;
        if self.notice.is_empty() {
            Ok(json!({ "chat": self.id }))
        } else {
            Err(self.notice.clone())
        }
    }

    fn render(&self, frame: &mut Frame) {
        let layout = self.layout();
        let chat = self.chat();
        if layout.left > 0 {
            self.draw_sidebar(frame);
        }
        let x = layout.left + 3;
        let cells = usize::from(layout.width.saturating_sub(5));
        if chat.messages.is_empty() {
            let title = "What should we work on?";
            let middle = layout.input.x + layout.input.width.saturating_sub(23) / 2;
            if layout.input.y > 2 {
                frame.print_styled(middle, layout.input.y - 2, title, Style::plain().bold());
            }
        } else {
            let title = truncate(chat.title(), cells);
            frame.print_styled(x, 1, title, Style::plain().bold());
        }
        let rows = Self::rows(&chat, self.live().as_ref(), cells);
        let last = rows
            .len()
            .saturating_sub(self.scroll)
            .max(layout.page.min(rows.len()));
        let first = last.saturating_sub(layout.page);
        for (y, (indent, row)) in (3..).zip(&rows[first..last]) {
            frame.print(x + u16::try_from(*indent).unwrap_or(0), y, row.clone());
        }
        self.draw_input(frame, &layout, &chat);
        Self::draw_settings(frame, &layout, &chat);
        self.draw_picker(frame, &layout);
    }
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = env::args().skip(1).collect();
    if args == ["models"] {
        return models::refresh();
    }
    if let [command, id] = &args[..] {
        if command == "answer" {
            return answer::run(id);
        }
    }
    let options = BlockLuaOptions::default()
        .tick_interval(Duration::from_millis(500))
        .receive_messages();
    Ok(rexkit_block::run(Window::default(), &options)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(user: bool, text: &str) -> Message {
        Message {
            user,
            text: text.to_owned(),
            seconds: 64,
            failed: false,
        }
    }

    #[test]
    fn nothing_is_wider_than_the_block() {
        let chat = Chat {
            messages: vec![
                message(true, "日本語 a_long_word_without_spaces and more\nsecond"),
                message(false, "# Title\n- **bold** text that wraps `code here`"),
            ],
            ..Chat::default()
        };
        let live = Live {
            activity: "Bash a very long command\nwith lines".to_owned(),
            started: now_ms(),
            updated: now_ms(),
            ..Live::default()
        };
        for cells in 12..60 {
            for (indent, row) in Window::rows(&chat, Some(&live), cells) {
                let size: usize = row.iter().map(|span| width(&span.text)).sum();
                assert!(indent + size <= cells, "{row:?} in {cells}");
            }
        }
    }

    #[test]
    fn a_line_from_another_block_waits_in_the_input() {
        let line = json!({ "directory": "/src/app", "path": "a.rs", "line": 3, "text": "two", "note": "why?" });
        let mut window = Window::default();
        window.draft.dir = "/src/app".into();
        let message = json!({ "topic": "selection", "data": line });
        window.on_message(&serde_json::from_value(message).unwrap());
        assert_eq!(window.input.text(), "a.rs:3\n> two\nwhy?");
        assert!(window.id.is_none(), "nothing was sent");

        // The agent can't find a file outside its folder without the whole path.
        let chat = Chat {
            dir: "/src/other".into(),
            ..Chat::default()
        };
        let place = Path::new("/src/app").join("a.rs");
        assert!(quote(&line, &chat).starts_with(&place.display().to_string()));

        let mut opened = Window {
            fresh: true,
            ..Window::default()
        };
        opened.on_options(json!({ "dir": "/src/app", "selection": line }));
        assert_eq!(opened.input.text(), "a.rs:3\n> two\nwhy?");
    }

    #[test]
    fn draws_at_any_size() {
        let mut window = Window::default();
        window.input.set("some text\nto type");
        for (width, height) in [(1, 1), (10, 3), (40, 12), (120, 40)] {
            window.on_resize(width, height);
            for picker in [None, Some(List::default())] {
                window.picker = picker;
                window.render(&mut Frame::new(width, height));
            }
        }
    }
}
