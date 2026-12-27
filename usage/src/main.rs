//! Usage bars for Claude Code and Antigravity in a Rex pane.
//!
//! The numbers come from each tool's own command, `claude -p /usage` and `agy usage --json`.
//! Neither one calls a model or uses tokens.

mod report;

use report::{collect, Report};
use rexkit_agents::Limit;
use rexkit_block::{
    process::{home_dir, run_in_background},
    widgets::bar,
    BlockLuaOptions, BlockMethodSpec, BlockSpec, Frame, MouseEvent, MouseKind, RexBlock, Span,
    Style,
};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    env,
    error::Error,
    fs,
    path::PathBuf,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// Seconds between refreshes, and before giving up on one.
const REFRESH: u64 = 300;
const STALLED: u64 = 60;

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |time| time.as_secs())
}

/// All panes share one report, so more panes don't mean more refreshes.
fn cache(name: &str) -> PathBuf {
    let home = home_dir();
    env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| home.map(|home| home.join(".cache")))
        .unwrap_or_else(env::temp_dir)
        .join("rexkit-usage")
        .join(name)
}

struct Usage {
    report: Report,
}

impl Usage {
    fn load() -> Self {
        let report = fs::read(cache("report.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        Self { report }
    }

    fn refreshing() -> bool {
        fs::read_to_string(cache("started"))
            .ok()
            .and_then(|text| text.parse().ok())
            .is_some_and(|started: u64| now() < started + STALLED)
    }

    /// Starts a refresh in the background. Rex waits for this process, and the tools take
    /// seconds to answer.
    fn refresh() -> std::io::Result<()> {
        if Self::refreshing() {
            return Ok(());
        }
        let started = cache("started");
        if let Some(dir) = started.parent() {
            fs::create_dir_all(dir)?;
        }
        fs::write(started, now().to_string())?;
        run_in_background(&["refresh"])?;
        Ok(())
    }
}

/// Green, amber from 70% used, and red from 90%.
const fn color(percent: u8) -> &'static str {
    match percent {
        0..=69 => "#6fc28b",
        70..=89 => "#e0a050",
        _ => "#e0605a",
    }
}

fn time_left(seconds: u64) -> String {
    let (days, hours, minutes) = (seconds / 86_400, seconds / 3600 % 24, seconds / 60 % 60);
    match (days, hours) {
        (0, 0) => format!("{minutes}m"),
        (0, _) => format!("{hours}h {minutes:02}m"),
        _ => format!("{days}d {hours}h"),
    }
}

fn limit_spans(limit: &Limit, width: u16, now: u64) -> Vec<Span> {
    let dim = Style::plain().dim();
    let name = Span::raw(format!("  {:<8}", limit.name));
    let Some(percent) = limit.used_percent else {
        return vec![name, Span::styled("not in effect", dim)];
    };
    // A limit that has reset since the last refresh is empty again.
    let reset = limit.resets_at.is_some_and(|at| at <= now);
    let percent = if reset { 0 } else { percent };
    let cells = usize::from(width.saturating_sub(30).clamp(5, 40));
    let filled = Style::plain().fg(color(percent));
    let left = match limit.resets_at {
        Some(at) if at > now => time_left(at - now),
        _ => String::new(),
    };
    let mut spans = vec![name];
    spans.extend(bar(f64::from(percent) / 100.0, cells, filled));
    spans.push(Span::raw(format!(" {percent:>3}%")));
    spans.push(Span::styled(format!("  {left}"), dim));
    spans
}

impl RexBlock for Usage {
    fn spec(&self) -> BlockSpec {
        BlockSpec {
            flavor: "dev.rexkit.usage".to_owned(),
            plugin_name: "rexkit_usage".to_owned(),
            action_name: "rexkit_usage_open".to_owned(),
            title: "Usage".to_owned(),
            category: "Agents".to_owned(),
            keywords: "claude antigravity gemini quota limit".to_owned(),
            description: "Usage bars for Claude Code and Antigravity.".to_owned(),
            binary_name: "rexkit-usage".to_owned(),
            daemon_args: Vec::new(),
            methods: vec![BlockMethodSpec {
                name: "refresh".to_owned(),
                description: "Get the latest usage.".to_owned(),
                args: BTreeMap::new(),
                keys: Some("r".to_owned()),
            }],
        }
    }

    fn render(&self, frame: &mut Frame) {
        let now = now();
        let title = Style::plain().bold();
        let dim = Style::plain().dim();
        let mut y = 1;
        for group in &self.report.groups {
            frame.print(2, y, vec![Span::styled(&group.name, title.clone())]);
            y += 1;
            if let Some(error) = &group.error {
                frame.print(2, y, vec![Span::styled(format!("  {error}"), dim.clone())]);
                y += 1;
            }
            for limit in &group.limits {
                frame.print(2, y, limit_spans(limit, frame.width, now));
                y += 1;
            }
            y += 1;
        }
        let status = if Self::refreshing() {
            "refreshing…".to_owned()
        } else {
            let age = time_left(now.saturating_sub(self.report.updated_at));
            format!("updated {age} ago · r or click to refresh")
        };
        frame.print(2, y, vec![Span::styled(status, dim)]);
    }

    fn on_tick(&mut self, _elapsed_ms: u64) {
        if now() >= self.report.updated_at + REFRESH {
            // The pane shows the age of the last report, so a failure is visible there.
            let _ = Self::refresh();
        }
    }

    fn on_mouse(&mut self, event: MouseEvent) {
        if event.kind == MouseKind::Down {
            let _ = Self::refresh();
        }
    }

    fn on_method(&mut self, name: &str, _args: Value) -> Result<Value, String> {
        match name {
            "refresh" => Self::refresh()
                .map(|()| json!({ "refreshing": true }))
                .map_err(|err| err.to_string()),
            _ => Err(format!("unknown method: {name}")),
        }
    }
}

fn main() -> Result<(), Box<dyn Error>> {
    if env::args().nth(1).as_deref() == Some("refresh") {
        let report = Report {
            updated_at: now(),
            groups: collect(),
        };
        let partial = cache("report.json.new");
        fs::create_dir_all(cache(""))?;
        fs::write(&partial, serde_json::to_vec(&report)?)?;
        fs::rename(partial, cache("report.json"))?;
        let _ = fs::remove_file(cache("started"));
        return Ok(());
    }
    let options = BlockLuaOptions::default().tick_interval(Duration::from_secs(2));
    Ok(rexkit_block::run(Usage::load(), &options)?)
}

#[cfg(test)]
#[allow(clippy::expect_used)]
mod tests {
    use super::*;

    #[test]
    fn a_limit_that_has_reset_is_empty() {
        let limit = json!({ "name": "week", "used_percent": 94, "resets_at": 100 });
        let limit: Limit = serde_json::from_value(limit).expect("a limit");
        assert_eq!(limit_spans(&limit, 60, 50)[3].text, "  94%");
        assert_eq!(limit_spans(&limit, 60, 100)[3].text, "   0%");
    }

    #[test]
    fn time_left_uses_two_units() {
        assert_eq!(time_left(59), "0m");
        assert_eq!(time_left(3 * 3600 + 5 * 60), "3h 05m");
        assert_eq!(time_left(2 * 86_400 + 3600), "2d 1h");
    }
}
