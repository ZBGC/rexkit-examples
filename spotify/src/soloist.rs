//! Spotify's own player without a window, so that this computer can play without the Spotify app.
//! <https://developer.spotify.com/personal/documentation/soloist>

// Clippy wants `pub`, which `unreachable_pub` rejects.
#![allow(clippy::redundant_pub_crate)]

use crate::{
    api::{self, Error},
    store,
};
use serde::{Deserialize, Serialize};
use std::{
    path::PathBuf,
    process::{Child, Command, Stdio},
    thread,
    time::Duration,
};

/// The name under which this computer shows up in Spotify.
const NAME: &str = "Rex";
/// Seconds to wait for it to show up.
const PATIENCE: u64 = 20;
/// What Soloist exits with once its build is 90 days old.
const EXPIRED: i32 = 10;

/// What music plays on.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Player {
    /// Whatever Spotify app is in use.
    #[default]
    App,
    /// Soloist, started when needed.
    Soloist,
}

impl Player {
    pub(crate) fn parse(name: &str) -> Option<Self> {
        match name {
            "app" => Some(Self::App),
            "soloist" => Some(Self::Soloist),
            _ => None,
        }
    }

    /// The one to use when a pane doesn't say.
    pub(crate) fn saved() -> Self {
        store::read(&store::path("player.json")).unwrap_or_default()
    }

    pub(crate) fn save(self) -> Result<(), String> {
        store::write(&store::path("player.json"), &self).map_err(|err| err.to_string())
    }
}

/// Remembers where the program is.
pub(crate) fn set_program(path: &str) -> Result<(), String> {
    let path = std::fs::canonicalize(path).map_err(|err| format!("{path}: {err}"))?;
    if !path.is_file() {
        return Err(format!("{} isn't a program", path.display()));
    }
    store::write(&store::path("soloist.json"), &path).map_err(|err| err.to_string())
}

fn program() -> Result<PathBuf, Error> {
    store::read(&store::path("soloist.json"))
        .ok_or_else(|| Error::Other("Run: rexkit-spotify soloist PATH".to_owned()))
}

fn command(program: &PathBuf) -> Command {
    let mut command = Command::new(program);
    command.stdin(Stdio::null()).stderr(Stdio::null());
    // No console window.
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(&mut command, 0x0800_0000);
    command
}

/// Whether a copy is running already.
fn running(program: &PathBuf) -> bool {
    command(program)
        .args(["ctl", "status"])
        .output()
        .is_ok_and(|output| {
            let said = String::from_utf8_lossy(&output.stdout).to_lowercase();
            output.status.success() && !said.contains("not running") && !said.contains("stale")
        })
}

/// The ID of this computer's device, after starting Soloist if it isn't there.
///
/// The second value is the Soloist that this call started. The caller has to wait for it: when a
/// program that Rex started ends, Rex may stop what it started too.
pub(crate) fn device() -> Result<(String, Option<Child>), Error> {
    if let Some(id) = api::device_named(NAME)? {
        return Ok((id, None));
    }
    let program = program()?;
    let mut child = if running(&program) {
        None
    } else {
        let started = command(&program)
            .args(["--device-name", NAME])
            .stdout(Stdio::null())
            .spawn()
            .map_err(|err| Error::Other(format!("Soloist: {err}")))?;
        Some(started)
    };
    for _ in 0..PATIENCE {
        thread::sleep(Duration::from_secs(1));
        if let Some(status) = child
            .as_mut()
            .and_then(|child| child.try_wait().ok().flatten())
        {
            return Err(Error::Other(match status.code() {
                Some(EXPIRED) => "Soloist is too old. Download it again.".to_owned(),
                _ => format!("Soloist stopped: {status}"),
            }));
        }
        if let Some(id) = api::device_named(NAME)? {
            return Ok((id, child));
        }
    }
    Err(Error::Other(format!(
        "{NAME} didn't appear. Pick it once in a Spotify app."
    )))
}
