//! The slow work, done in a process of its own.

// Clippy wants `pub`, which `unreachable_pub` rejects.
#![allow(clippy::redundant_pub_crate)]

use crate::{
    api::{self, Error, Source},
    cover, lyrics, soloist,
    state::{Listing, Report},
    store::now_ms,
};
use std::{thread, time::Duration};

/// Spotify takes a moment to do what it was told.
const SETTLE: Duration = Duration::from_millis(500);

/// Added to a command that plays music, to play it with Soloist.
pub(crate) const HERE: &str = "--soloist";

/// Does the work that `words` names. `false` if they name none.
pub(crate) fn run(words: &[&str]) -> bool {
    match *words {
        ["list", source, offset] => {
            if let (Ok(source), Ok(offset)) = (serde_json::from_str(source), offset.parse()) {
                list(&source, offset);
            }
        }
        ["lyrics-fetch"] => {
            if let Some(song) = Report::load().playback {
                lyrics::fetch(&song);
            }
        }
        ["poll"] => refresh(None),
        [ref command @ .., HERE] => return play_here(command),
        ["save", uri] => save(uri),
        _ => {
            let Some(done) = change(words, None) else {
                return false;
            };
            thread::sleep(SETTLE);
            refresh(done.err());
        }
    }
    true
}

/// Plays on this computer, and then waits for the Soloist that it had to start.
fn play_here(words: &[&str]) -> bool {
    let (done, child) = match soloist::device() {
        Ok((id, child)) => match change(words, Some(&id)) {
            Some(done) => (done, child),
            None => return false,
        },
        Err(err) => (Err(err), None),
    };
    thread::sleep(SETTLE);
    refresh(done.err());
    if let Some(mut child) = child {
        let _ = child.wait();
    }
    true
}

/// Tells Spotify to change something. `None` if `words` aren't a command.
fn change(words: &[&str], device: Option<&str>) -> Option<Result<(), Error>> {
    Some(match *words {
        ["play"] => api::play(device),
        ["device"] => {
            let (current, playing) = Report::load()
                .playback
                .map_or_else(|| (String::new(), true), |now| (now.device_id, now.playing));
            api::next_device(&current, playing)
        }
        ["start", uri, album] => {
            api::start(uri, Some(album).filter(|album| !album.is_empty()), device)
        }
        ["songs", uris] => api::play_songs(&uris.split(',').collect::<Vec<_>>(), device),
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
                note_saved(&mut report, &song.uri);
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

/// Asks once for each song whether it is in the library. Without permission, no heart shows.
fn note_saved(report: &mut Report, uri: &str) {
    if report.saved.as_ref().is_some_and(|(known, _)| known == uri) {
        return;
    }
    if let Ok(saved) = api::is_saved(uri) {
        report.saved = Some((uri.to_owned(), saved));
    }
}

fn save(uri: &str) {
    let done = api::toggle_saved(uri);
    let mut report = Report::load();
    let mut listing = Listing::load();
    match done {
        Ok(saved) => {
            report.saved = report
                .saved
                .map(|old| if old.0 == uri { (old.0, saved) } else { old });
            let word = if saved { "Saved to" } else { "Removed from" };
            listing.note = Some(format!("{word} your library."));
        }
        Err(err) => {
            report.problem = Some(err.to_string());
            listing.note = Some(err.to_string());
        }
    }
    report.save();
    listing.save();
}

fn list(source: &Source, offset: u32) {
    let answer = api::list(source, offset).map_err(|err| err.to_string());
    let mut listing = Listing::load();
    // Another list may have been opened meanwhile.
    if listing.source.as_ref() == Some(source) {
        listing.add(answer);
        listing.save();
    }
}
