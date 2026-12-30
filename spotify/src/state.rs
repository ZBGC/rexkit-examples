//! What the background processes write and the pane reads.

// Clippy wants `pub`, which `unreachable_pub` rejects.
#![allow(clippy::redundant_pub_crate)]

use crate::{
    api::{Found, Playback},
    store,
};
use serde::{Deserialize, Serialize};

/// What is playing, as last heard from Spotify.
#[derive(Debug, Default, Serialize, Deserialize)]
pub(crate) struct Report {
    pub(crate) playback: Option<Playback>,
    pub(crate) fetched_at_ms: u64,
    pub(crate) problem: Option<String>,
    /// Spotify asked for no requests until then.
    pub(crate) wait_until_ms: u64,
}

impl Report {
    pub(crate) fn load() -> Self {
        store::read(&store::path("report.json")).unwrap_or_default()
    }

    pub(crate) fn save(&self) {
        // If this fails, the pane shows the last report, and asks again later.
        let _ = store::write(&store::path("report.json"), self);
    }

    /// How far into the song it is now. It moves on between reports while music plays.
    pub(crate) fn progress_ms(&self, now: u64) -> u64 {
        self.playback.as_ref().map_or(0, |playback| {
            let since = if playback.playing {
                now.saturating_sub(self.fetched_at_ms)
            } else {
                0
            };
            playback
                .progress_ms
                .saturating_add(since)
                .min(playback.duration_ms)
        })
    }
}

/// The last search.
#[derive(Debug, Default, Serialize, Deserialize)]
pub(crate) struct Search {
    pub(crate) query: String,
    /// `false` while Spotify hasn't answered.
    pub(crate) done: bool,
    pub(crate) results: Vec<Found>,
    pub(crate) problem: Option<String>,
}

impl Search {
    pub(crate) fn load() -> Self {
        store::read(&store::path("search.json")).unwrap_or_default()
    }

    pub(crate) fn save(&self) {
        let _ = store::write(&store::path("search.json"), self);
    }
}

/// Clears what was saved about the account that logged out.
pub(crate) fn forget() {
    Report::default().save();
    Search::default().save();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn progress_moves_only_while_playing() {
        let playback = Playback {
            playing: true,
            progress_ms: 1000,
            duration_ms: 5000,
            ..Playback::default()
        };
        let mut report = Report {
            playback: Some(playback),
            fetched_at_ms: 10_000,
            ..Report::default()
        };
        assert_eq!(report.progress_ms(12_000), 3000);
        assert_eq!(report.progress_ms(60_000), 5000);
        if let Some(playback) = &mut report.playback {
            playback.playing = false;
        }
        assert_eq!(report.progress_ms(12_000), 1000);
    }
}
