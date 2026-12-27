//! Reads usage from Claude Code and Antigravity.
#![allow(clippy::redundant_pub_crate)] // `unreachable_pub` asks for `pub(crate)`.

use rexkit_block::process::find_program;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    env,
    io::Read,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

/// What the last refresh found.
#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Report {
    /// Unix time of the refresh.
    pub(crate) updated_at: u64,
    pub(crate) groups: Vec<Group>,
}

/// Models that share limits.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Group {
    pub(crate) name: String,
    pub(crate) limits: Vec<Limit>,
    /// Why there are no limits.
    pub(crate) error: Option<String>,
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Limit {
    pub(crate) name: String,
    /// `None` if the limit isn't in effect.
    pub(crate) used_percent: Option<u8>,
    /// Unix time when the limit resets, if the tool says.
    pub(crate) resets_at: Option<u64>,
}

const TIMEOUT: Duration = Duration::from_secs(40);

/// Asks both tools at once.
pub(crate) fn collect(now: u64) -> Vec<Group> {
    let claude = thread::spawn(move || {
        let args = [
            "-p",
            "/usage",
            "--output-format",
            "json",
            "--no-session-persistence",
        ];
        output("claude", &args).and_then(|text| claude(&text, now))
    });
    let antigravity = output("agy", &["usage", "--json"]).and_then(|text| antigravity(&text));
    let claude = claude
        .join()
        .unwrap_or_else(|_| Err("couldn't read usage".to_owned()));

    let mut groups = or_error("Claude Code", claude);
    groups.extend(or_error("Antigravity", antigravity));
    groups
}

fn or_error(name: &str, groups: Result<Vec<Group>, String>) -> Vec<Group> {
    groups.unwrap_or_else(|error| {
        vec![Group {
            name: name.to_owned(),
            limits: Vec::new(),
            error: Some(error),
        }]
    })
}

fn output(program: &str, args: &[&str]) -> Result<String, String> {
    let file = find_program(program).ok_or_else(|| format!("{program} isn't installed"))?;
    let failed = |err| format!("can't run {program}: {err}");
    let mut child = Command::new(file)
        .args(args)
        // Not a project, so that no project's settings apply.
        .current_dir(env::temp_dir())
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(failed)?;
    let Some(mut stdout) = child.stdout.take() else {
        return Err(format!("{program} has no output"));
    };
    let reader = thread::spawn(move || {
        let mut text = String::new();
        stdout.read_to_string(&mut text).map(|_| text)
    });
    let deadline = Instant::now() + TIMEOUT;
    let status = loop {
        if let Some(status) = child.try_wait().map_err(failed)? {
            break status;
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("{program} took too long"));
        }
        thread::sleep(Duration::from_millis(50));
    };
    if !status.success() {
        return Err(format!("{program} failed. Is it signed in?"));
    }
    match reader.join() {
        Ok(Ok(text)) => Ok(text),
        _ => Err(format!("can't read {program}'s output")),
    }
}

/// Parses `claude -p /usage --output-format json`. Its limits are lines of text, such as
/// `Current session: 7% used · 33m of 5h · resets Dec 27 at 5:40pm (America/New_York)`.
fn claude(text: &str, now: u64) -> Result<Vec<Group>, String> {
    let reply: Value = serde_json::from_str(text).map_err(|_| "unexpected output from claude")?;
    let limits: Vec<Limit> = reply["result"]
        .as_str()
        .unwrap_or_default()
        .lines()
        .filter_map(|line| claude_limit(line, now))
        .collect();
    if limits.is_empty() {
        return Err("no plan limits. They need a Claude subscription".to_owned());
    }
    Ok(vec![Group {
        name: "Claude Code".to_owned(),
        limits,
        error: None,
    }])
}

fn claude_limit(line: &str, now: u64) -> Option<Limit> {
    let (name, rest) = line.strip_prefix("Current ")?.split_once(": ")?;
    let mut parts = rest.split(" · ");
    let used = parts.next()?.strip_suffix("% used")?.parse().ok()?;
    let name = match name {
        "session" => "5 hours",
        "week (all models)" => "week",
        other => other
            .strip_prefix("week (")
            .and_then(|model| model.strip_suffix(')'))
            .unwrap_or(other),
    };
    // The reset time has no year or offset, but the session's window gives the time left.
    let resets_at = parts
        .next()
        .and_then(|window| window.split_once(" of "))
        .and_then(|(spent, total)| Some(now + duration(total)?.checked_sub(duration(spent)?)?));
    Some(Limit {
        name: name.to_owned(),
        used_percent: Some(used),
        resets_at,
    })
}

/// Parses a duration such as `33m`, `5h` or `1h 20m` into seconds.
fn duration(text: &str) -> Option<u64> {
    text.split_whitespace()
        .map(|part| {
            let (number, unit) = part.split_at_checked(part.len().checked_sub(1)?)?;
            let seconds = match unit {
                "s" => 1,
                "m" => 60,
                "h" => 3600,
                "d" => 86_400,
                _ => return None,
            };
            Some(number.parse::<u64>().ok()? * seconds)
        })
        .sum()
}

/// Parses `agy usage --json`.
fn antigravity(text: &str) -> Result<Vec<Group>, String> {
    let reply: Value = serde_json::from_str(text).map_err(|_| "unexpected output from agy")?;
    let groups = reply["command"]["data"]["groups"].as_array();
    let groups: Vec<Group> = groups
        .into_iter()
        .flatten()
        .map(|group| Group {
            name: format!(
                "Antigravity · {}",
                group["name"].as_str().unwrap_or("models")
            ),
            limits: group["buckets"]
                .as_array()
                .into_iter()
                .flatten()
                .map(antigravity_limit)
                .collect(),
            error: None,
        })
        .collect();
    if groups.is_empty() {
        return Err("no limits reported".to_owned());
    }
    Ok(groups)
}

fn antigravity_limit(bucket: &Value) -> Limit {
    let name = match bucket["window"].as_str() {
        Some("5h") => "5 hours",
        Some("weekly") => "week",
        other => other.unwrap_or("limit"),
    };
    let used = if bucket["disabled"] == true {
        None
    } else {
        bucket["remaining_fraction"]
            .as_f64()
            .map(|remaining| percent(1.0 - remaining))
    };
    Limit {
        name: name.to_owned(),
        used_percent: used,
        resets_at: bucket["reset_time"].as_str().and_then(unix_time),
    }
}

/// Rounds down, so that only a used-up limit reads 100%.
#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn percent(fraction: f64) -> u8 {
    fraction.clamp(0.0, 1.0).mul_add(100.0, 1e-9) as u8
}

/// Parses a UTC time such as `2026-12-28T16:35:17Z`.
fn unix_time(text: &str) -> Option<u64> {
    let (date, time) = text.strip_suffix('Z')?.split_once('T')?;
    let numbers = |text: &str, separator| -> Option<[u64; 3]> {
        let parts: Option<Vec<u64>> = text.split(separator).map(|n| n.parse().ok()).collect();
        parts?.try_into().ok()
    };
    let [year, month, day] = numbers(date, '-')?;
    let [hour, minute, second] = numbers(time.split('.').next()?, ':')?;
    if year < 1970 || !(1..=12).contains(&month) || day == 0 {
        return None;
    }
    // Counting years from March puts the leap day last.
    let (y, m) = if month > 2 {
        (year, month - 3)
    } else {
        (year - 1, month + 9)
    };
    let days = y * 365 + y / 4 - y / 100 + y / 400 + (m * 153 + 2) / 5 + day - 1 - 719_468;
    Some(days * 86_400 + hour * 3600 + minute * 60 + second)
}

#[cfg(test)]
#[allow(clippy::expect_used)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_claude_limits() {
        let text = "You are using your subscription\n\n\
            Current session: 7% used · 33m of 5h · resets Dec 27 at 5:40pm (America/New_York)\n\
            Current week (all models): 1% used · day 1 of 7 · resets Jan 3, 2027 at 1am (UTC)\n\
            Current week (Fable): 40% used\n\nLast 24h · 54 requests";
        let groups = claude(&json!({ "result": text }).to_string(), 1000).expect("groups");
        let limits: Vec<_> = groups[0]
            .limits
            .iter()
            .map(|l| (l.name.as_str(), l.used_percent, l.resets_at))
            .collect();
        assert_eq!(
            limits,
            [
                ("5 hours", Some(7), Some(1000 + 267 * 60)),
                ("week", Some(1), None),
                ("Fable", Some(40), None),
            ]
        );
        assert!(claude(r#"{"result":"API key"}"#, 0).is_err());
    }

    #[test]
    fn reads_antigravity_limits() {
        let text = json!({ "command": { "data": { "groups": [{ "name": "Gemini Models", "buckets": [
            { "window": "weekly", "remaining_fraction": 0.0603, "reset_time": "2026-12-28T16:35:17Z" },
            { "window": "5h", "remaining_fraction": 1, "disabled": true },
        ]}]}}});
        let groups = antigravity(&text.to_string()).expect("groups");
        assert_eq!(groups[0].name, "Antigravity · Gemini Models");
        assert_eq!(groups[0].limits[0].used_percent, Some(93));
        assert_eq!(groups[0].limits[0].resets_at, Some(1_798_475_717));
        assert_eq!(groups[0].limits[1].used_percent, None);
    }

    #[test]
    fn parses_times() {
        assert_eq!(unix_time("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(unix_time("2024-02-29T12:00:00.5Z"), Some(1_709_208_000));
        assert_eq!(unix_time("yesterday"), None);
        assert_eq!(duration("1h 20m"), Some(4800));
    }

    #[test]
    fn only_a_used_up_limit_reads_full() {
        assert_eq!(percent(0.999), 99);
        assert_eq!(percent(1.0), 100);
    }
}
