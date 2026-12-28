//! The models that each agent offers. Codex and Antigravity list their own, which takes time, so those
//! are kept.

#![allow(clippy::redundant_pub_crate)] // `unreachable_pub` asks for `pub(crate)`.

use crate::store::{read, root, write};
use rexkit_agents::{models, Agent, Model};
use rexkit_block::process::run_in_background;
use std::{error::Error, fs, path::PathBuf, time::Duration};

fn cache(agent: Agent) -> PathBuf {
    root().join(format!("{}-models.json", agent.id()))
}

/// The models to choose from. Apart from Claude's, it's empty until [`refresh`] has run once.
pub(crate) fn list(agent: Agent) -> Vec<Model> {
    match agent {
        Agent::Claude => models(agent).unwrap_or_default(),
        _ => read(&cache(agent)).unwrap_or_default(),
    }
}

/// Gets the agent's models in the background, unless that was done today.
pub(crate) fn refresh_if_old(agent: Agent) {
    let age = fs::metadata(cache(agent)).and_then(|meta| meta.modified());
    let fresh = age.is_ok_and(|time| {
        time.elapsed()
            .is_ok_and(|age| age < Duration::from_secs(86_400))
    });
    if agent != Agent::Claude && !fresh {
        // Without a list, the picker still offers the default.
        let _ = run_in_background(&["models", agent.id()]);
    }
}

/// Asks the agent for its models, and saves them.
pub(crate) fn refresh(agent: Agent) -> Result<(), Box<dyn Error>> {
    Ok(write(&cache(agent), &models(agent)?)?)
}
