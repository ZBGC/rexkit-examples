#![cfg_attr(test, allow(clippy::unwrap_used))]

//! A chat window for Claude Code, Codex and Antigravity in a Rex pane.
//!
//! It runs their own commands, with the user's own sign-in, and never with permission to do
//! everything. What a chat may not do by itself, Claude Code asks the user to allow.

mod answer;
mod models;
mod store;
mod text;
mod transcript;

use rexkit_agents::{Access, Agent, Model};
use rexkit_block::{
    process::{home_dir, run_in_background},
    widgets::{rounded_box, truncate, width, List, TextInput},
    BlockLuaOptions, BlockMethodSpec, BlockSpec, Frame, KeyEvent, Message as BlockMessage,
    MouseEvent, MouseKind, RexBlock, RexCall, Span, Style,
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
use store::{ids, now_ms, read, write, Chat, Choices, Decision, Files, Live, Message};
use transcript::{Hit, Row};

const BLUE: &str = "#7aa2f7";
const RED: &str = "#e0605a";
const AMBER: &str = "#e0a050";
/// Width of the chat list, which only shows in blocks at least `WIDE` cells wide.
const SIDEBAR: u16 = 28;
const WIDE: u16 = 76;
/// The most rows of the input to show.
const INPUT_ROWS: usize = 6;
/// The widest that the input gets on the start screen, and the most models to show at once.
const START_WIDTH: u16 = 72;
const PICKER_ROWS: usize = 10;
/// How long a question has to be on the screen before a key or click answers it, in milliseconds.
/// So nobody allows what appeared under their fingers.
const TOO_SOON: u64 = 700;

/// The open search over all chats.
#[derive(Default, Serialize, Deserialize)]
struct Search {
    input: TextInput,
    list: List,
}

/// A chat that the search found.
struct Found {
    id: String,
    title: String,
    /// The part of a message with the words.
    part: String,
}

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
    search: Option<Search>,
    /// The answers whose steps show, by their place in the chat.
    open: Vec<usize>,
    #[serde(skip)]
    calls: Vec<RexCall>,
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
            steps: Vec::new(),
        });
        let id = self.id.get_or_insert_with(|| now_ms().to_string());
        let files = Files::of(id);
        write(&files.chat(), &chat)?;
        let _ = fs::remove_file(files.stop());
        let _ = fs::remove_file(files.decision());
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

    /// Allows or denies the step that waits.
    fn decide(&mut self, allow: bool) -> io::Result<()> {
        let live = self.live();
        let waiting = live
            .as_ref()
            .and_then(|live| Some((live.asked, live.waiting()?)));
        let (Some((asked, step)), Some(files)) = (waiting, self.files()) else {
            "Nothing waits for you".clone_into(&mut self.notice);
            return Ok(());
        };
        if now_ms().saturating_sub(asked) < TOO_SOON {
            return Ok(());
        }
        let step = step.id.clone();
        self.scroll = 0;
        write(&files.decision(), &Decision { step, allow })
    }

    /// Shows or hides the steps of every answer.
    fn toggle_steps(&mut self) {
        if self.open.is_empty() {
            let messages = self.chat().messages;
            let mut with_steps = (0..=messages.len()).collect::<Vec<_>>();
            with_steps.retain(|&at| messages.get(at).is_none_or(|m| !m.steps.is_empty()));
            self.open = with_steps;
        } else {
            self.open.clear();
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
        self.search = None;
        self.open.clear();
    }

    /// The chats with all the words in the search, newest first.
    fn found(search: &Search) -> Vec<Found> {
        let words = search.input.text().to_lowercase();
        let words: Vec<&str> = words.split_whitespace().collect();
        let has = |text: &str| {
            let text = text.to_lowercase();
            words.iter().all(|word| text.contains(word))
        };
        let chats = ids().into_iter().filter_map(|id| {
            let chat: Chat = read(&Files::of(&id).chat())?;
            let title = text::visible(chat.title());
            let mut lines = chat
                .messages
                .iter()
                .flat_map(|message| message.text.lines());
            let part = lines.find(|line| has(line)).unwrap_or_default().trim();
            let part = text::visible(part);
            (has(&title) || !part.is_empty()).then_some(Found { id, title, part })
        });
        chats.collect()
    }

    fn on_search_key(&mut self, event: &KeyEvent) {
        let Some(search) = &mut self.search else {
            return;
        };
        let count = Self::found(search).len();
        match (event.key.as_str(), event.ctrl) {
            ("Esc", _) | ("f", true) => self.search = None,
            ("Enter", _) => self.open_found(),
            ("Up" | "Down" | "Pageup" | "Pagedown", _) => {
                search.list.on_key(event, count, PICKER_ROWS);
            }
            _ => {
                if search.input.on_key(event) {
                    search.list = List::default();
                }
            }
        }
    }

    fn open_found(&mut self) {
        let Some(search) = &self.search else {
            return;
        };
        let at = search.list.selected;
        if let Some(found) = Self::found(search).into_iter().nth(at) {
            self.open(Some(found.id));
        }
    }

    fn search_area(&self, layout: &Layout, found: usize) -> Area {
        let width = layout.width.saturating_sub(4).min(START_WIDTH);
        let rows = u16::try_from(found.clamp(1, PICKER_ROWS)).unwrap_or(1);
        Area {
            x: layout.left + 1 + (layout.width.saturating_sub(width)) / 2,
            y: 2.min(self.size.1).max(1),
            width,
            height: rows + 4,
        }
    }

    fn draw_search(&self, frame: &mut Frame, layout: &Layout) {
        let Some(search) = &self.search else {
            return;
        };
        let found = Self::found(search);
        let area = self.search_area(layout, found.len());
        let cells = usize::from(area.width.saturating_sub(4));
        if cells < 4 {
            return;
        }
        let border = Style::plain().fg(BLUE);
        rounded_box(frame, area.x, area.y, area.width, area.height, &border);
        if area.width > 34 {
            let title = " Search chats · enter to open ";
            frame.print_styled(area.x + 2, area.y, title, border.clone());
        }
        let blank = " ".repeat(cells + 2);
        for y in area.y + 1..area.y + area.height - 1 {
            frame.print_text(area.x + 1, y, &blank);
        }
        let (rows, at) = search.input.rows(cells);
        frame.print(area.x + 2, area.y + 1, rows[at].clone());
        frame.print_styled(
            area.x + 1,
            area.y + 2,
            "─".repeat(cells + 2),
            Style::plain().dim(),
        );
        if found.is_empty() {
            frame.print_styled(area.x + 2, area.y + 3, "No chats", Style::plain().dim());
        }
        let rows = search.list.visible(found.len(), PICKER_ROWS);
        for (y, at) in (area.y + 3..).zip(rows) {
            let title = truncate(&found[at].title, cells / 2);
            let part = truncate(&found[at].part, cells.saturating_sub(width(&title) + 2));
            let pad = cells.saturating_sub(width(&title) + 2 + width(&part));
            let mut style = Style::plain();
            if at == search.list.selected {
                style = style.bg("#3a4256").fg("#ffffff");
            }
            let dim = style.clone().dim();
            frame.print(
                area.x + 1,
                y,
                vec![
                    Span::styled(format!(" {title}  "), style),
                    Span::styled(format!("{part}{} ", " ".repeat(pad)), dim),
                ],
            );
        }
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
        let at = Agent::KNOWN
            .iter()
            .position(|&agent| agent == self.draft.agent);
        let mut others = Agent::KNOWN.iter().cycle().skip(at.map_or(0, |at| at + 1));
        let others = others.by_ref().take(Agent::KNOWN.len() - 1);
        let Some(&agent) = others.into_iter().find(|agent| agent.find().is_some()) else {
            "No other agent is installed".clone_into(&mut self.notice);
            return Ok(());
        };
        choices.agent = agent;
        self.draft.agent = agent;
        if agent != Agent::Claude && self.draft.access == Access::Ask {
            self.draft.access = Access::Read;
        }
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

    /// The rows of the conversation that fit on the screen.
    fn visible_rows(&self, layout: &Layout, chat: &Chat) -> Vec<Row> {
        let cells = usize::from(layout.width.saturating_sub(5));
        let mut rows = transcript::rows(chat, self.live().as_ref(), &self.open, cells);
        let last = rows
            .len()
            .saturating_sub(self.scroll)
            .max(layout.page.min(rows.len()));
        rows.truncate(last);
        rows.split_off(last.saturating_sub(layout.page))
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
            let live: Option<Live> = read(&files.live());
            let waits = live.as_ref().is_some_and(|live| live.waiting().is_some());
            let title = truncate(&text::visible(chat.title()), cells - 2);
            let pad = " ".repeat(cells - 2 - width(&title));
            let style = if self.id.as_ref() == Some(&id) {
                selected.clone()
            } else {
                Style::plain()
            };
            let mut dot = style.clone();
            dot.fg = Some(if waits { AMBER } else { BLUE }.to_owned());
            let mark = match (waits, live) {
                (true, _) => "? ",
                (_, Some(_)) => "● ",
                _ => "  ",
            };
            frame.print(
                2,
                y,
                vec![
                    Span::styled(format!(" {title}{pad}"), style),
                    Span::styled(mark, dot),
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
            let hint = if self.live().is_some_and(|live| live.waiting().is_some()) {
                "ctrl+y allows it, ctrl+x doesn't".to_owned()
            } else {
                format!("Message {}", chat.agent.name())
            };
            let hint = truncate(&hint, area.cells().saturating_sub(1));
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
        let keys = "ctrl+o model · ctrl+r access · ctrl+t agent · ctrl+f search";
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
        Access::Ask => "Asks first",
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

impl RexBlock for Window {
    fn spec(&self) -> BlockSpec {
        let text = BTreeMap::from([("text".to_owned(), "string".to_owned())]);
        BlockSpec {
            flavor: "dev.rexkit.chat.window".to_owned(),
            plugin_name: "rexkit_chat".to_owned(),
            action_name: "rexkit_chat_open".to_owned(),
            title: "Chat".to_owned(),
            category: "Agents".to_owned(),
            keywords: "chat claude codex antigravity gemini ask".to_owned(),
            description: "Chat with Claude Code, Codex, or Antigravity.".to_owned(),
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

    fn take_calls(&mut self) -> Vec<RexCall> {
        std::mem::take(&mut self.calls)
    }

    /// Puts what is selected in another block in the input, which `ctrl+g` asked for.
    fn on_answer(&mut self, answer: &BlockMessage) {
        let mut selection = answer.clone();
        "selection".clone_into(&mut selection.topic);
        self.on_message(&selection);
    }

    fn on_call_failed(&mut self, _method: &str, _error: &str) {
        "No other block here has a selection".clone_into(&mut self.notice);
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
        if self.search.is_some() {
            self.on_search_key(&event);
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
                chat.access = match (chat.access, chat.agent) {
                    (Access::Read, Agent::Claude) => Access::Ask,
                    (Access::Read | Access::Ask, _) => Access::Edit,
                    _ => Access::Read,
                };
            }),
            ("y", true) => self.decide(true),
            ("x", true) => self.decide(false),
            ("s", true) => {
                self.toggle_steps();
                Ok(())
            }
            ("f", true) => {
                self.search = Some(Search::default());
                Ok(())
            }
            ("g", true) => {
                let ask = RexCall::ask(None, "selection.get", &Value::Null);
                self.calls.push(ask);
                Ok(())
            }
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
        if let Some(search) = &mut self.search {
            search.input.insert(&text.replace('\n', " "));
            return;
        }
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
        if let Some(search) = &mut self.search {
            let count = Self::found(search).len();
            let mut list = search.list.clone();
            let area = self.search_area(&layout, count);
            if area.holds(event.x, event.y) {
                let clicked = list.on_mouse(&event, area.y + 3, count, PICKER_ROWS);
                if let Some(search) = &mut self.search {
                    search.list = list;
                }
                if clicked {
                    self.open_found();
                }
            } else if event.kind == MouseKind::Down {
                self.search = None;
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
            MouseKind::Down if event.y >= 3 => {
                let rows = self.visible_rows(&layout, &self.chat());
                let row = rows.get(usize::from(event.y - 3));
                let x = usize::from(event.x.saturating_sub(layout.left + 3));
                match row.and_then(|row| row.hit(x)) {
                    Some(Hit::Steps(at)) => {
                        if self.open.contains(&at) {
                            self.open.retain(|&open| open != at);
                        } else {
                            self.open.push(at);
                        }
                    }
                    Some(Hit::Decide(allow)) => {
                        let result = self.decide(allow);
                        self.report(result);
                    }
                    None => {}
                }
            }
            _ => {}
        }
    }

    fn on_tick(&mut self, _elapsed_ms: u64) {
        // Scrolling can't go past the first message.
        let layout = self.layout();
        let cells = usize::from(layout.width.saturating_sub(5));
        let live = self.live();
        let rows = transcript::rows(&self.chat(), live.as_ref(), &self.open, cells).len();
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
            let title = truncate(&text::visible(chat.title()), cells);
            frame.print_styled(x, 1, title, Style::plain().bold());
        }
        for (y, row) in (3..).zip(self.visible_rows(&layout, &chat)) {
            frame.print(x + u16::try_from(row.indent).unwrap_or(0), y, row.spans);
        }
        self.draw_input(frame, &layout, &chat);
        Self::draw_settings(frame, &layout, &chat);
        self.draw_picker(frame, &layout);
        self.draw_search(frame, &layout);
    }
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = env::args().skip(1).collect();
    if let [command, id] = &args[..] {
        if command == "answer" {
            return answer::run(id);
        }
        if let ("models", Some(agent)) = (command.as_str(), Agent::from_name(id)) {
            return models::refresh(agent);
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
            window.picker = None;
            window.search = Some(Search::default());
            window.render(&mut Frame::new(width, height));
            window.search = None;
        }
    }
}
