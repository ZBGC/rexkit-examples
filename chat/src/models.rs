//! The models that each agent offers.

#![allow(clippy::redundant_pub_crate)] // `unreachable_pub` asks for `pub(crate)`.

use crate::store::{read, root, write, Agent, Model};
use rexkit_block::process::{find_program, run_in_background};
use std::{
    error::Error,
    fs,
    path::PathBuf,
    process::{Command, Stdio},
    time::Duration,
};

/// Claude Code's own names for the latest model of each kind. It has no command that lists them.
const CLAUDE: [(&str, &str); 4] = [
    ("opus", "Opus"),
    ("sonnet", "Sonnet"),
    ("haiku", "Haiku"),
    ("fable", "Fable"),
];

fn cache() -> PathBuf {
    root().join("antigravity-models.json")
}

/// The models to choose from. For Antigravity, it's empty until [`refresh`] has run once.
pub(crate) fn list(agent: Agent) -> Vec<Model> {
    match agent {
        Agent::Claude => CLAUDE
            .iter()
            .map(|(id, name)| Model {
                id: (*id).to_owned(),
                name: (*name).to_owned(),
            })
            .collect(),
        Agent::Antigravity => read(&cache()).unwrap_or_default(),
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
    let program = find_program("agy").ok_or("agy isn't installed")?;
    let output = Command::new(program)
        .arg("models")
        .stdin(Stdio::null())
        .output()?;
    let models = parse(&String::from_utf8_lossy(&output.stdout));
    if models.is_empty() {
        return Err("agy listed no models".into());
    }
    Ok(write(&cache(), &models)?)
}

/// Reads lines such as `gemini-x-high<tab>Gemini X (High)`.
fn parse(text: &str) -> Vec<Model> {
    text.lines()
        .filter_map(|line| line.split_once('\t'))
        .map(|(id, name)| Model {
            id: id.trim().to_owned(),
            name: name.trim().to_owned(),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_antigravitys_list() {
        let models = parse("Fetching available models...\ngemini-a-low\tGemini A (Low)\n");
        assert_eq!(models.len(), 1);
        assert_eq!(models[0].id, "gemini-a-low");
        assert_eq!(models[0].name, "Gemini A (Low)");
    }
}
