//! The slow work, done in a process of its own.

// Clippy wants `pub`, which `unreachable_pub` rejects.
#![allow(clippy::redundant_pub_crate)]

use crate::{
    api::{self, Error},
    cover, lyrics,
    state::{Report, Search},
    store::now_ms,
};
use std::{thread, time::Duration};

/// Spotify takes a moment to do what it was told.
const SETTLE: Duration = Duration::from_millis(500);

/// Does the work that `words` names. `false` if they name none.
pub(crate) fn run(words: &[&str]) -> bool {
    match *words {
        ["search", query] => search(query),
        ["lyrics-fetch"] => {
            if let Some(song) = Report::load().playback {
                lyrics::fetch(&song);
            }
        }
        ["poll"] => refresh(None),
        _ => {
            let Some(done) = change(words) else {
                return false;
            };
            thread::sleep(SETTLE);
            refresh(done.err());
        }
    }
    true
}

/// Tells Spotify to change something. `None` if `words` aren't a command.
fn change(words: &[&str]) -> Option<Result<(), Error>> {
    Some(match *words {
        ["play"] => api::play(),
        ["device"] => {
            let (current, playing) = Report::load()
                .playback
                .map_or_else(|| (String::new(), true), |now| (now.device_id, now.playing));
            api::next_device(&current, playing)
        }
        ["start", uri, album] => api::start(uri, Some(album).filter(|album| !album.is_empty())),
        _ => api::control(words)?,
    })
}

/// Reads what is playing, and saves it with `failed`, what went wrong just before.
fn refresh(failed: Option<Error>) {
    // Asked to wait, so don't ask again right away.
    let read = match failed {
        Some(Error::Wait(seconds)) => Err(Error::Wait(seconds)),
        _ => api::playback(),
    };
    let mut report = Report::load();
    report.problem = failed.map(|err| err.to_string());
    match read {
        Ok(playback) => {
            if let Some(song) = &playback {
                cover::fetch(&song.image);
            }
            report.playback = playback;
            report.fetched_at_ms = now_ms();
        }
        Err(err) => {
            if let Error::Wait(seconds) = err {
                report.wait_until_ms = now_ms() + seconds * 1000;
            }
            report.problem = Some(err.to_string());
        }
    }
    report.save();
}

fn search(query: &str) {
    let (results, problem) = match api::search(query) {
        Ok(results) => (results, None),
        Err(err) => (Vec::new(), Some(err.to_string())),
    };
    // A later search may have started meanwhile.
    if Search::load().query == query {
        Search {
            query: query.to_owned(),
            done: true,
            results,
            problem,
        }
        .save();
    }
}
