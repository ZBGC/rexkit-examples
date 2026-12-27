//! Asks the agent in the background, and saves its answer as it arrives.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use crate::store::{now_ms, read, write, Chat, Files, Live, Message, HEARTBEAT};
use rexkit_agents::{ask, Question};
use std::{error::Error, fs, ops::ControlFlow};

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
    let answer = ask(&question, |so_far| {
        if files.stop().exists() {
            return ControlFlow::Break(());
        }
        let changed = live.text != so_far.text || live.activity != so_far.activity;
        if changed || now_ms().saturating_sub(live.updated) >= HEARTBEAT {
            so_far.text.clone_into(&mut live.text);
            so_far.activity.clone_into(&mut live.activity);
            live.updated = now_ms();
            // The next update may work, and the whole answer is saved at the end.
            let _ = write(&files.live(), &live);
        }
        ControlFlow::Continue(())
    });
    let (mut text, failed) = match answer {
        Ok(mut answer) => {
            chat.session = answer.conversation.take().or(chat.session);
            if answer.stopped {
                answer.text += "\n\nStopped.";
            }
            (answer.text, answer.failed)
        }
        Err(error) => (error.to_string(), true),
    };
    text.truncate(text.trim_end().len());
    chat.messages.push(Message {
        user: false,
        text: text.trim_start().to_owned(),
        seconds: now_ms().saturating_sub(live.started) / 1000,
        failed,
    });
    write(&files.chat(), &chat)?;
    let _ = fs::remove_file(files.stop());
    fs::remove_file(files.live())?;
    Ok(())
}
