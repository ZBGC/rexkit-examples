//! Asks the agent in the background, and saves its answer as it arrives.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use crate::store::{now_ms, read, write, Chat, Decision, Files, Live, Message, HEARTBEAT};
use rexkit_agents::{ask_with, Next, Question, StepState};
use std::{error::Error, fs};

/// How long a step waits for the user, in milliseconds. Then the answer stops.
const PATIENCE: u64 = 3_600_000;

/// Answers the chat's last message. This runs in the background, apart from the block.
pub(crate) fn run(id: &str) -> Result<(), Box<dyn Error>> {
    let files = Files::of(id);
    let mut chat: Chat = read(&files.chat()).ok_or("no such chat")?;
    let mut live: Live = read(&files.live()).unwrap_or_default();
    let prompt = chat.messages.last().map_or("", |message| &message.text);
    let question = Question::new(chat.agent, prompt, &chat.dir)
        .access(chat.access)
        .model(chat.model.as_ref().map(|model| model.id.clone()))
        .conversation(chat.session.clone());
    let mut step = None;
    let answer = ask_with(&question, |so_far| {
        if files.stop().exists() {
            return Next::Stop;
        }
        let mut steps = so_far.steps.iter();
        let waiting = steps.find(|step| step.state == StepState::Waiting);
        let waiting = waiting.map(|step| step.id.clone());
        if waiting != step {
            // An earlier answer isn't one to this question.
            let _ = fs::remove_file(files.decision());
            live.asked = now_ms();
            step.clone_from(&waiting);
        } else if let Some(id) = waiting {
            if let Some(decision) = read::<Decision>(&files.decision()) {
                let _ = fs::remove_file(files.decision());
                if decision.step == id {
                    let next = if decision.allow {
                        Next::Allow
                    } else {
                        Next::Deny
                    };
                    return next(id);
                }
            }
            if now_ms().saturating_sub(live.asked) > PATIENCE {
                return Next::Stop;
            }
        }
        let changed = live.text != so_far.text
            || live.activity != so_far.activity
            || live.steps != so_far.steps;
        if changed || now_ms().saturating_sub(live.updated) >= HEARTBEAT {
            so_far.text.clone_into(&mut live.text);
            so_far.activity.clone_into(&mut live.activity);
            live.steps.clone_from(&so_far.steps);
            live.updated = now_ms();
            // The next update may work, and the whole answer is saved at the end.
            let _ = write(&files.live(), &live);
        }
        Next::Continue
    });
    let (mut text, failed, steps) = match answer {
        Ok(mut answer) => {
            chat.session = answer.conversation.take().or(chat.session);
            if answer.stopped {
                answer.text += "\n\nStopped.";
            }
            for step in &mut answer.steps {
                if matches!(step.state, StepState::Running | StepState::Waiting) {
                    step.state = StepState::Failed;
                }
            }
            (answer.text, answer.failed, answer.steps)
        }
        Err(error) => (error.to_string(), true, Vec::new()),
    };
    text.truncate(text.trim_end().len());
    chat.messages.push(Message {
        user: false,
        text: text.trim_start().to_owned(),
        seconds: now_ms().saturating_sub(live.started) / 1000,
        failed,
        steps,
    });
    write(&files.chat(), &chat)?;
    let _ = fs::remove_file(files.stop());
    let _ = fs::remove_file(files.decision());
    fs::remove_file(files.live())?;
    Ok(())
}
