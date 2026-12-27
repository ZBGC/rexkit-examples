//! The models that each agent offers. Antigravity takes seconds to list its own, so they are kept.

#![allow(clippy::redundant_pub_crate)] // `unreachable_pub` asks for `pub(crate)`.

use crate::store::{read, root, write};
use rexkit_agents::{models, Agent, Model};
use rexkit_block::process::run_in_background;
use std::{error::Error, fs, path::PathBuf, time::Duration};

fn cache() -> PathBuf {
    root().join("antigravity-models.json")
}

/// The models to choose from. For Antigravity, it's empty until [`refresh`] has run once.
pub(crate) fn list(agent: Agent) -> Vec<Model> {
    match agent {
        Agent::Antigravity => read(&cache()).unwrap_or_default(),
        _ => models(agent).unwrap_or_default(),
    }
}

/// Gets Antigravity's models in the background, unless that was done today.
pub(crate) fn refresh_if_old(agent: Agent) {
    let age = fs::metadata(cache()).and_then(|meta| meta.modified());
    let fresh = age.is_ok_and(|time| {
        time.elapsed()
            .is_ok_and(|age| age < Duration::from_secs(86_400))
    });
    if agent == Agent::Antigravity && !fresh {
        // Without a list, the picker still offers the default.
        let _ = run_in_background(&["models"]);
    }
}

/// Asks Antigravity for its models, and saves them.
pub(crate) fn refresh() -> Result<(), Box<dyn Error>> {
    Ok(write(&cache(), &models(Agent::Antigravity)?)?)
}
