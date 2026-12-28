//! The rows of a conversation: messages, what the agent did, and what it wants to be allowed.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use crate::{
    store::{now_ms, Chat, Live},
    text::{code, markdown, visible},
    AMBER, BLUE, RED,
};
use rexkit_agents::{Step, StepState};
use rexkit_block::{
    widgets::{truncate, width, wrap},
    Span, Style,
};
use std::{fmt::Write as _, ops::Range};

const GREEN: &str = "#8fc97a";
/// The most rows of a step's changes, and of its output, when its answer is open.
const DETAIL_ROWS: usize = 12;
const OUTPUT_ROWS: usize = 6;
/// The most steps to show under an answer that isn't finished.
const LIVE_STEPS: usize = 6;

/// What a click on a part of a row does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Hit {
    /// Shows or hides the steps of a message.
    Steps(usize),
    /// Allows the step that waits, or doesn't.
    Decide(bool),
}

#[derive(Debug, Default)]
pub(crate) struct Row {
    pub(crate) indent: usize,
    pub(crate) spans: Vec<Span>,
    hits: Vec<(Range<usize>, Hit)>,
}

impl Row {
    fn new(spans: Vec<Span>) -> Self {
        Self {
            spans,
            ..Self::default()
        }
    }

    fn text(text: impl Into<String>, style: Style) -> Self {
        Self::new(vec![Span::styled(text, style)])
    }

    /// What a click in column `x` does, counted from 0.
    pub(crate) fn hit(&self, x: usize) -> Option<Hit> {
        let mut hits = self.hits.iter();
        hits.find(|(range, _)| range.contains(&x))
            .map(|(_, hit)| *hit)
    }
}

const fn dim() -> Style {
    Style::plain().dim()
}

/// Every row of the conversation. `open` has the places of the messages whose steps show.
pub(crate) fn rows(chat: &Chat, live: Option<&Live>, open: &[usize], cells: usize) -> Vec<Row> {
    let mut rows = Vec::new();
    for (at, message) in chat.messages.iter().enumerate() {
        if message.user {
            bubble(&mut rows, &message.text, cells);
            continue;
        }
        let is_open = open.contains(&at);
        let mut label = format!("Worked for {}", duration(message.seconds));
        let steps = message.steps.len();
        if steps > 0 {
            let s = if steps == 1 { "" } else { "s" };
            let arrow = if is_open { "▾" } else { "▸" };
            let _ = write!(label, " · {steps} step{s} {arrow}");
        }
        let label = truncate(&label, cells);
        let mut row = Row::text(&label, dim());
        if steps > 0 {
            row.hits.push((0..width(&label), Hit::Steps(at)));
        }
        rows.push(row);
        if is_open {
            for step in &message.steps {
                rows.push(step_row(step, cells));
                rows.extend(step_details(step, cells));
            }
        }
        rows.push(Row::default());
        for mut row in markdown(&message.text, cells) {
            if message.failed {
                for span in &mut row {
                    span.style = Some(Style::plain().fg(RED));
                }
            }
            rows.push(Row::new(row));
        }
        rows.push(Row::default());
    }
    if let Some(live) = live {
        let is_open = open.contains(&chat.messages.len());
        live_rows(&mut rows, chat, live, is_open, cells);
    }
    rows
}

fn live_rows(rows: &mut Vec<Row>, chat: &Chat, live: &Live, is_open: bool, cells: usize) {
    let waiting = live.waiting();
    let seconds = now_ms().saturating_sub(live.started) / 1000;
    let state = if live.stalled() {
        "The agent stopped answering. Press esc, then try again".to_owned()
    } else if waiting.is_some() {
        format!("Waits for you · {}", duration(seconds))
    } else {
        let spinner = ["◐", "◓", "◑", "◒"][usize::try_from(seconds % 4).unwrap_or(0)];
        let doing = match visible(&live.activity).replace('\n', " ") {
            doing if doing.is_empty() => "Working".to_owned(),
            doing => doing,
        };
        // The time stays when the rest doesn't fit.
        let time = format!(" · {}", duration(seconds));
        let room = cells.saturating_sub(width(&time) + 2);
        format!("{spinner} {}{time}", truncate(&doing, room))
    };
    rows.push(Row::text(truncate(&state, cells), dim()));
    // The card below shows the one that waits.
    let steps = live.steps.iter();
    let steps: Vec<&Step> = steps.filter(|step| Some(*step) != waiting).collect();
    let hidden = if is_open {
        0
    } else {
        steps.len().saturating_sub(LIVE_STEPS)
    };
    if hidden > 0 {
        rows.push(Row::text(
            truncate(&format!("  … {hidden} more"), cells),
            dim(),
        ));
    }
    for step in &steps[hidden..] {
        rows.push(step_row(step, cells));
        if is_open {
            rows.extend(step_details(step, cells));
        }
    }
    rows.push(Row::default());
    let text = markdown(&live.text, cells);
    if !text.is_empty() {
        rows.extend(text.into_iter().map(Row::new));
        rows.push(Row::default());
    }
    if let Some(step) = waiting {
        card(rows, chat.agent.name(), step, cells);
    }
}

/// One line about a step, such as `✓ Edit main.rs +3 −1`.
fn step_row(step: &Step, cells: usize) -> Row {
    let (mark, style) = match step.state {
        StepState::Done => ("✓", Style::plain().fg(GREEN)),
        StepState::Failed => ("✗", Style::plain().fg(RED)),
        StepState::Waiting => ("?", Style::plain().fg(AMBER)),
        _ => ("•", Style::plain().fg(BLUE)),
    };
    let count = |mark| {
        step.detail
            .lines()
            .filter(|line| line.starts_with(mark))
            .count()
    };
    let (more, less) = if step.language == "diff" {
        (format!(" +{}", count('+')), format!(" −{}", count('-')))
    } else {
        (String::new(), String::new())
    };
    let used = 4 + width(&more) + width(&less);
    if used + 4 > cells {
        return Row::text(truncate(&format!("{mark} {}", step.tool), cells), style);
    }
    let title = visible(&step.title).replace('\n', " ");
    Row::new(vec![
        Span::styled(format!("  {mark} "), style),
        Span::styled(truncate(&title, cells - used), dim()),
        Span::styled(more, Style::plain().fg(GREEN)),
        Span::styled(less, Style::plain().fg(RED)),
    ])
}

/// The start of a step's changes or command, and of what came out of it.
fn step_details(step: &Step, cells: usize) -> Vec<Row> {
    const INDENT: usize = 4;
    if cells < INDENT + 8 {
        return Vec::new();
    }
    let room = cells - INDENT;
    let mut rows = Vec::new();
    // A path is in the step's title already.
    if !step.language.is_empty() {
        let mut detail = code(&step.detail, &step.language, room);
        cut(&mut detail, DETAIL_ROWS);
        rows.append(&mut detail);
    }
    if step.language != "diff" || step.state == StepState::Failed {
        let output = visible(&step.output);
        let ranges = wrap(&output, room).into_iter();
        let mut output: Vec<Vec<Span>> = ranges
            .take_while(|_| !output.is_empty())
            .map(|range| vec![Span::styled(&output[range], dim())])
            .collect();
        cut(&mut output, OUTPUT_ROWS);
        rows.append(&mut output);
    }
    let rows = rows.into_iter().map(|spans| Row {
        indent: INDENT,
        ..Row::new(spans)
    });
    rows.collect()
}

fn cut(rows: &mut Vec<Vec<Span>>, most: usize) {
    if rows.len() > most + 1 {
        let more = rows.len() - most;
        rows.truncate(most);
        rows.push(vec![Span::styled(format!("… {more} more"), dim())]);
    }
}

/// Asks the user to allow a step. It shows all of what the step does, however long that is.
fn card(rows: &mut Vec<Row>, agent: &str, step: &Step, cells: usize) {
    let border = Style::plain().fg(AMBER);
    let wants = match step.tool.as_str() {
        "Bash" | "PowerShell" => "run a command".to_owned(),
        "Edit" => "edit a file".to_owned(),
        "Write" => "write a file".to_owned(),
        "Read" => "read a file".to_owned(),
        tool => format!("use {}", visible(tool).replace('\n', " ")),
    };
    let wants = format!("{agent} wants to {wants}");
    let inner = cells.saturating_sub(4).max(1);
    let detail = code(&step.detail, &step.language, inner);
    let edge = |left: &str, right: &str, title: &str| {
        let title = truncate(title, cells.saturating_sub(4));
        let line = "─".repeat(cells.saturating_sub(3 + width(&title)));
        Row::text(
            truncate(&format!("{left}─{title}{line}{right}"), cells),
            border.clone(),
        )
    };
    let boxed = |spans: Vec<Span>| {
        let used: usize = spans.iter().map(|span| width(&span.text)).sum();
        let mut row = vec![Span::styled("│ ", border.clone())];
        row.extend(spans);
        let pad = " ".repeat(inner.saturating_sub(used));
        row.push(Span::styled(format!("{pad} │"), border.clone()));
        Row::new(row)
    };
    rows.push(edge("╭", "╮", &format!(" {wants} ")));
    let long = detail.len();
    rows.extend(detail.into_iter().map(boxed));
    if long > 10 {
        let note = truncate(&format!("{long} rows. Scroll up to read them all"), inner);
        rows.push(boxed(vec![Span::styled(note, Style::plain().fg(AMBER))]));
    }
    rows.push(boxed(Vec::new()));
    let button = |color: &str| Style::plain().fg("#101216").bg(color).bold();
    // The keys go first when there is little room, and then the buttons go below each other.
    let (allow, deny) = if inner >= 34 {
        (" Allow  ctrl+y ", " Deny  ctrl+x ")
    } else {
        (" Allow ", " Deny ")
    };
    let (allow_cells, deny_cells) = (width(allow), width(deny));
    let allow = Span::styled(truncate(allow, inner), button(GREEN));
    let deny = Span::styled(truncate(deny, inner), button(RED));
    if inner >= allow_cells + 2 + deny_cells {
        let mut row = boxed(vec![allow, Span::raw("  "), deny]);
        let second = 2 + allow_cells + 2;
        row.hits.push((2..2 + allow_cells, Hit::Decide(true)));
        row.hits
            .push((second..second + deny_cells, Hit::Decide(false)));
        rows.push(row);
    } else {
        for (span, choice) in [(allow, true), (deny, false)] {
            let mut row = boxed(vec![span]);
            row.hits.push((2..2 + inner, Hit::Decide(choice)));
            rows.push(row);
        }
    }
    rows.push(edge("╰", "╯", ""));
}

/// Adds the user's message, in a box on the right.
fn bubble(rows: &mut Vec<Row>, message: &str, cells: usize) {
    let message = visible(message);
    let most = (cells * 7 / 10).saturating_sub(4).max(1);
    let lines: Vec<&str> = wrap(&message, most)
        .into_iter()
        .map(|range| &message[range])
        .collect();
    let inner = lines.iter().map(|line| width(line)).max().unwrap_or(0);
    let indent = cells.saturating_sub(inner + 4);
    let edge = "─".repeat(inner + 2);
    let row = |spans| Row {
        indent,
        ..Row::new(spans)
    };
    rows.push(row(vec![Span::styled(format!("╭{edge}╮"), dim())]));
    for line in lines {
        let pad = " ".repeat(inner - width(line));
        rows.push(row(vec![
            Span::styled("│ ", dim()),
            Span::raw(line),
            Span::styled(format!("{pad} │"), dim()),
        ]));
    }
    rows.push(row(vec![Span::styled(format!("╰{edge}╯"), dim())]));
    rows.push(Row::default());
}

fn duration(seconds: u64) -> String {
    match seconds {
        0..=59 => format!("{seconds}s"),
        _ => format!("{}m {:02}s", seconds / 60, seconds % 60),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Message;

    fn step(tool: &str, detail: &str, language: &str, state: StepState) -> Step {
        let mut step = Step::default();
        step.id = tool.to_owned();
        step.tool = tool.to_owned();
        step.title = format!("{tool} something\nlong");
        step.detail = detail.to_owned();
        step.language = language.to_owned();
        step.output = "some output that is long\n\u{1b}[31mred".to_owned();
        step.state = state;
        step
    }

    fn message(user: bool, text: &str) -> Message {
        Message {
            user,
            text: text.to_owned(),
            seconds: 64,
            failed: false,
            steps: vec![step("Edit", "/a/b.rs\n-old\n+new", "diff", StepState::Done)],
        }
    }

    fn sample() -> (Chat, Live) {
        let chat = Chat {
            messages: vec![
                message(true, "日本語 a_long_word_without_spaces and more\nsecond"),
                message(
                    false,
                    "# Title\n- **bold** text that wraps `code here`\n> q\n---",
                ),
            ],
            ..Chat::default()
        };
        let live = Live {
            activity: "Bash a very long command\nwith lines".to_owned(),
            started: now_ms(),
            updated: now_ms(),
            steps: vec![
                step("Read", "/a/b.rs", "", StepState::Done),
                step(
                    "Bash",
                    "rm -rf ./a_very_long_path/日本語",
                    "bash",
                    StepState::Waiting,
                ),
            ],
            ..Live::default()
        };
        (chat, live)
    }

    fn text(row: &Row) -> String {
        row.spans.iter().map(|span| span.text.as_str()).collect()
    }

    #[test]
    fn nothing_is_wider_than_the_block() {
        let (chat, live) = sample();
        for cells in 12..60 {
            for row in rows(&chat, Some(&live), &[1, 2], cells) {
                let size = width(&text(&row));
                assert!(row.indent + size <= cells, "{row:?} in {cells}");
            }
        }
    }

    #[test]
    fn a_card_shows_everything_and_has_two_buttons() {
        let (chat, mut live) = sample();
        let command: Vec<String> = (0..50).map(|i| format!("echo {i}")).collect();
        live.steps[1].detail = command.join("\n");
        for cells in [14, 24, 80] {
            let rows = rows(&chat, Some(&live), &[], cells);
            let all: Vec<String> = rows.iter().map(text).collect();
            assert!(command
                .iter()
                .all(|line| all.iter().any(|row| row.contains(line))));
            for (label, allow) in [("Allow", true), ("Deny", false)] {
                let hit = rows.iter().find_map(|row| {
                    let text = text(row);
                    let at = text.find(label).filter(|_| !row.hits.is_empty())?;
                    row.hit(width(&text[..at]))
                });
                assert_eq!(hit, Some(Hit::Decide(allow)), "{label} in {cells}");
            }
        }
        live.steps[1].state = StepState::Done;
        let rows = rows(&chat, Some(&live), &[], 80);
        assert!(rows
            .iter()
            .all(|row| !row.hits.iter().any(|h| matches!(h.1, Hit::Decide(_)))));
    }

    #[test]
    fn steps_open_and_close() {
        let (chat, _) = sample();
        let closed = rows(&chat, None, &[], 60);
        let label = closed
            .iter()
            .find(|row| text(row).contains("1 step ▸"))
            .unwrap();
        assert_eq!(label.hit(3), Some(Hit::Steps(1)));
        let open = rows(&chat, None, &[1], 60);
        assert!(open
            .iter()
            .any(|row| text(row) == "  ✓ Edit something long +1 −1"));
        assert!(open.iter().any(|row| text(row) == "+new"));
    }
}
