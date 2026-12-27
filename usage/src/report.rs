//! What the block shows and saves.
#![allow(clippy::redundant_pub_crate)] // `unreachable_pub` asks for `pub(crate)`.

use rexkit_agents::{all_usage, Limit};
use serde::{Deserialize, Serialize};

/// What the last refresh found.
#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Report {
    /// Unix time of the refresh.
    pub(crate) updated_at: u64,
    pub(crate) groups: Vec<Group>,
}

/// Models that share limits.
#[derive(Serialize, Deserialize)]
pub(crate) struct Group {
    pub(crate) name: String,
    pub(crate) limits: Vec<Limit>,
    /// Why there are no limits.
    pub(crate) error: Option<String>,
}

/// Asks every agent at once.
pub(crate) fn collect() -> Vec<Group> {
    let mut groups = Vec::new();
    for (agent, usage) in all_usage() {
        match usage {
            Ok(limits) => groups.extend(limits.into_iter().map(|limits| Group {
                name: limits.models.unwrap_or_else(|| agent.name().to_owned()),
                limits: limits.limits,
                error: None,
            })),
            Err(error) => groups.push(Group {
                name: agent.name().to_owned(),
                limits: Vec::new(),
                error: Some(error.to_string()),
            }),
        }
    }
    groups
}
