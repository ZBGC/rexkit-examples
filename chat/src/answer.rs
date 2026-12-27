//! Runs an agent's command for one message, and follows its output.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use crate::store::{now_ms, read, write, Access, Agent, Chat, Files, Live, Message, HEARTBEAT};
use rexkit_block::process::find_program;
use serde_json::Value;
use std::{
    error::Error,
    fs,
    io::{BufRead, BufReader, Read, Write},
    path::Path,
    process::{Command, Stdio},
    sync::mpsc::{channel, RecvTimeoutError},
    thread,
    time::Duration,
};

/// What an agent's output has said so far.
#[derive(Debug, Default, PartialEq, Eq)]
struct Progress {
    text: String,
    activity: String,
    session: Option<String>,
    /// Set by the agent's last line: whether it failed.
    finished: Option<bool>,
}

impl Progress {
    /// Reads one line of `claude --output-format stream-json`.
    fn claude(&mut self, line: &Value) {
        if let Some(session) = line["session_id"].as_str() {
            self.session = Some(session.to_owned());
        }
        // Lines from subagents have a parent. Only the main agent talks to the user.
        if !line["parent_tool_use_id"].is_null() {
            return;
        }
        match line["type"].as_str() {
            Some("stream_event") => {
                let event = &line["event"];
                if event["type"] == "content_block_start"
                    && event["content_block"]["type"] == "text"
                {
                    self.paragraph();
                }
                if let Some(text) = event["delta"]["text"].as_str() {
                    self.activity.clear();
                    self.text += text;
                }
            }
            Some("assistant") => {
                for part in line["message"]["content"].as_array().into_iter().flatten() {
                    if part["type"] == "tool_use" {
                        self.activity = activity(&part["name"], &part["input"]);
                    }
                }
            }
            Some("result") => {
                let failed = line["is_error"] == true;
                if self.text.is_empty() || failed {
                    if let Some(result) = line["result"].as_str() {
                        result.clone_into(&mut self.text);
                    }
                }
                self.finished = Some(failed);
            }
            _ => {}
        }
    }

    /// Reads one line of `agy --output-format stream-json`.
    fn antigravity(&mut self, line: &Value) {
        if let Some(id) = line["conversation_id"].as_str() {
            self.session = Some(id.to_owned());
        }
        let step = &line["step_update"];
        if step["step_type"] == "agent_response" {
            if let Some(text) = step["text_delta"].as_str() {
                self.activity.clear();
                self.text += text;
            }
        } else if let Some(kind) = step["step_type"]
            .as_str()
            .filter(|kind| *kind != "user_input")
        {
            self.activity = kind.replace('_', " ");
        }
        let result = &line["result"];
        if let Some(status) = result["status"].as_str() {
            if self.text.is_empty() {
                if let Some(text) = result["response"].as_str() {
                    text.clone_into(&mut self.text);
                }
            }
            self.finished = Some(status != "SUCCESS");
        }
    }

    fn paragraph(&mut self) {
        if !self.text.is_empty() {
            self.text.truncate(self.text.trim_end().len());
            self.text += "\n\n";
        }
    }
}

/// Describes a tool call, such as `Read main.rs`.
fn activity(name: &Value, input: &Value) -> String {
    let name = name.as_str().unwrap_or("Working");
    let path = input["file_path"].as_str().map(|path| {
        let name = Path::new(path).file_name();
        name.map_or_else(|| path.into(), |name| name.to_string_lossy())
    });
    let detail = path.or_else(|| {
        ["pattern", "description", "query", "command"]
            .iter()
            .find_map(|key| input[key].as_str().map(Into::into))
    });
    detail.map_or_else(|| name.to_owned(), |detail| format!("{name} {detail}"))
}

/// The agent's command line for the chat's last message, and what to write to its input.
fn command(chat: &Chat) -> Result<(Command, &str), String> {
    let prompt = chat.messages.last().map_or("", |message| &message.text);
    let program = match chat.agent {
        Agent::Claude => "claude",
        Agent::Antigravity => "agy",
    };
    let path = find_program(program).ok_or_else(|| format!("{program} isn't installed"))?;
    let mut command = Command::new(path);
    command.args(["--output-format", "stream-json"]);
    if let Some(model) = &chat.model {
        command.args(["--model", &model.id]);
    }
    let input = match chat.agent {
        Agent::Claude => {
            command.args(["-p", "--verbose", "--include-partial-messages"]);
            match chat.access {
                Access::Read => command.args(["--tools", "Read,Glob,Grep", "--strict-mcp-config"]),
                Access::Edit => command.args(["--permission-mode", "acceptEdits"]),
            };
            if let Some(session) = &chat.session {
                command.args(["--resume", session]);
            }
            prompt
        }
        Agent::Antigravity => {
            let mode = match chat.access {
                Access::Read => "plan",
                Access::Edit => "accept-edits",
            };
            command.args(["--mode", mode]);
            if let Some(session) = &chat.session {
                command.args(["--conversation", session]);
            }
            command.args(["-p", prompt]);
            ""
        }
    };
    Ok((command, input))
}

/// Runs the agent on the chat's last message, and returns its answer.
fn ask(chat: &Chat, files: &Files, live: &mut Live) -> Result<Progress, Box<dyn Error>> {
    let (mut command, input) = command(chat)?;
    let mut child = command
        .current_dir(&chat.dir)
        // Set inside Claude Code, which refuses to start within itself.
        .env_remove("CLAUDECODE")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input.as_bytes())?;
    }
    let stdout = child.stdout.take().ok_or("no output")?;
    let mut stderr = child.stderr.take().ok_or("no output")?;
    let errors = thread::spawn(move || {
        let mut text = String::new();
        let _ = stderr.read_to_string(&mut text);
        text
    });
    let (sender, lines) = channel();
    thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if sender.send(line).is_err() {
                break;
            }
        }
    });

    let mut progress = Progress::default();
    loop {
        match lines.recv_timeout(Duration::from_millis(100)) {
            Ok(output) => {
                if let Ok(event) = serde_json::from_str(&output) {
                    match chat.agent {
                        Agent::Claude => progress.claude(&event),
                        Agent::Antigravity => progress.antigravity(&event),
                    }
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => break,
        }
        if files.stop().exists() {
            child.kill()?;
            child.wait()?;
            progress.paragraph();
            progress.text += "Stopped.";
            progress.finished = Some(false);
            return Ok(progress);
        }
        let changed = live.text != progress.text || live.activity != progress.activity;
        let age = now_ms().saturating_sub(live.updated);
        if age >= HEARTBEAT || (changed && age >= 100) {
            progress.text.clone_into(&mut live.text);
            progress.activity.clone_into(&mut live.activity);
            live.updated = now_ms();
            write(&files.live(), live)?;
        }
    }
    child.wait()?;
    if progress.finished.is_none() {
        let errors = errors.join().unwrap_or_default();
        let last = errors.lines().rfind(|line| !line.trim().is_empty());
        return Err(last.unwrap_or("the agent stopped without an answer").into());
    }
    Ok(progress)
}

/// Answers the chat's last message. This runs in the background, apart from the block.
pub(crate) fn run(id: &str) -> Result<(), Box<dyn Error>> {
    let files = Files::of(id);
    let mut chat: Chat = read(&files.chat()).ok_or("no such chat")?;
    let mut live: Live = read(&files.live()).unwrap_or_default();
    let progress = ask(&chat, &files, &mut live).unwrap_or_else(|err| Progress {
        text: err.to_string(),
        finished: Some(true),
        ..Progress::default()
    });
    chat.session = progress.session.or(chat.session);
    chat.messages.push(Message {
        user: false,
        text: progress.text.trim().to_owned(),
        seconds: now_ms().saturating_sub(live.started) / 1000,
        failed: progress.finished == Some(true),
    });
    write(&files.chat(), &chat)?;
    let _ = fs::remove_file(files.stop());
    fs::remove_file(files.live())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // Shortened from Claude Code 2.1.358.
    #[test]
    fn follows_claude() {
        let mut progress = Progress::default();
        for line in [
            json!({"type":"system","subtype":"init","session_id":"s1"}),
            json!({"type":"assistant","message":{"content":[
                {"type":"tool_use","name":"Read","input":{"file_path":"/x/note.txt"}}]}}),
        ] {
            progress.claude(&line);
        }
        assert_eq!(progress.activity, "Read note.txt");
        for line in [
            json!({"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}),
            json!({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"**hi"}}}),
            json!({"type":"stream_event","parent_tool_use_id":"t","event":{"delta":{"text":"subagent"}}}),
            json!({"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"**"}}}),
            json!({"type":"result","subtype":"success","is_error":false,"result":"**hi**","session_id":"s1"}),
        ] {
            progress.claude(&line);
        }
        let expected = Progress {
            text: "**hi**".to_owned(),
            activity: String::new(),
            session: Some("s1".to_owned()),
            finished: Some(false),
        };
        assert_eq!(progress, expected);
    }

    #[test]
    fn follows_antigravity() {
        let mut progress = Progress::default();
        for line in [
            json!({"event":"init","conversation_id":"c1"}),
            json!({"event":"step_update","step_update":{"state":"DONE","step_type":"user_input"}}),
            json!({"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"ok\n"}}),
            json!({"event":"result","result":{"status":"SUCCESS","response":"ok\n"}}),
        ] {
            progress.antigravity(&line);
        }
        assert_eq!(progress.text, "ok\n");
        assert_eq!(progress.session.as_deref(), Some("c1"));
        assert_eq!(progress.finished, Some(false));
    }
}
