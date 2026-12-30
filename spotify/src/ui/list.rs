//! Lists of things to play, and the search box above search results.

use super::{line, Spotify, View, GREEN};
use crate::{
    api::{Found, Source},
    state::Listing,
};
use rexkit_block::{
    widgets::{truncate, List},
    Frame, KeyEvent, MouseEvent, Span, Style,
};

/// The first row of the list.
const ROWS_FROM: u16 = 4;
/// Songs sent at once from a list that isn't a playlist or album. They have to fit on a command line.
const SENT_AT_ONCE: usize = 50;

impl Spotify {
    /// How many rows fit.
    fn page(&self) -> usize {
        usize::from(self.size.1.saturating_sub(ROWS_FROM + 1)).max(1)
    }

    /// Shows an empty search box.
    pub(super) fn search(&mut self) {
        self.show(View::List);
        self.screen.typing = true;
        self.screen.trail.clear();
        Listing::default().save();
    }

    /// Shows `source`, and asks Spotify for its rows.
    pub(super) fn open(&mut self, source: Source) {
        self.show(View::List);
        self.screen.trail.push(source);
        self.load_top();
    }

    /// Loads the list that is last on the trail.
    fn load_top(&mut self) {
        let Some(source) = self.screen.trail.last().cloned() else {
            return;
        };
        self.screen.list = List::default();
        if let Source::Search(query) = &source {
            self.screen.input.set(query.clone());
        }
        Listing {
            source: Some(source.clone()),
            ..Listing::default()
        }
        .save();
        self.load_rows(&source, 0);
    }

    fn back(&mut self) {
        self.screen.trail.pop();
        if self.screen.trail.is_empty() || self.screen.typing {
            self.screen.trail.clear();
            self.show(View::Player);
        } else {
            self.load_top();
        }
    }

    fn load_rows(&mut self, source: &Source, offset: u32) {
        let mut listing = Listing::load();
        listing.loading = true;
        // Saved first, so that a second key doesn't ask again.
        listing.save();
        if let Ok(source) = serde_json::to_string(source) {
            self.start(&["list", &source, &offset.to_string()]);
        }
    }

    /// Asks for more rows once the last one is selected.
    fn load_more(&mut self, listing: &Listing) {
        let at_end = self.screen.list.selected + 1 >= listing.rows.len();
        if let (true, false, Some(source), Some(next)) =
            (at_end, listing.loading, &listing.source, listing.next)
        {
            self.load_rows(source, next);
        }
    }

    pub(super) fn draw_list(&self, frame: &mut Frame) {
        let dim = Style::plain().dim();
        let cells = usize::from(frame.width.saturating_sub(4));
        let listing = Listing::load();

        frame.print(3, 1, self.title(&listing, cells));
        let help = if self.screen.typing {
            "enter to search · esc to go back"
        } else if listing.source == Some(Source::Devices) {
            "enter plays there · esc back"
        } else {
            "enter opens · p plays · e queues · f saves or follows · esc back"
        };
        line(frame, 3, 2, help, dim.clone());

        let status = match &listing {
            Listing { source: None, .. } => "",
            Listing { loading: true, .. } => "loading…",
            Listing {
                problem: Some(problem),
                ..
            } => problem,
            Listing { rows, .. } if rows.is_empty() => "Nothing here.",
            Listing {
                note: Some(note), ..
            } => note,
            _ => "from Spotify",
        };
        line(frame, 3, 3, status, dim);

        let shown = self.screen.list.visible(listing.rows.len(), self.page());
        for (row, index) in (ROWS_FROM..).zip(shown) {
            let Found { kind, name, by, .. } = &listing.rows[index];
            let text = if kind.is_empty() {
                format!("▸ {name}")
            } else if by.is_empty() {
                format!("{kind:<9}{name}")
            } else {
                format!("{kind:<9}{name} · {by}")
            };
            let style = if !self.screen.typing && index == self.screen.list.selected {
                Style::plain().fg("#101216").bg(GREEN)
            } else {
                Style::plain()
            };
            frame.print_styled(3, row, truncate(&text, cells), style);
        }
    }

    /// The first line: the search box, or what the list is of.
    fn title(&self, listing: &Listing, cells: usize) -> Vec<Span> {
        let green = Style::plain().fg(GREEN);
        let name = match &listing.source {
            Some(Source::Library) => "Your library",
            Some(Source::Liked) => "Liked Songs",
            Some(Source::SavedAlbums) => "Saved albums",
            Some(Source::FollowedArtists) => "Followed artists",
            Some(Source::Recent) => "Recently played",
            Some(Source::TopSongs) => "Your top songs",
            Some(Source::TopArtists) => "Your top artists",
            Some(Source::Episodes) => "Saved episodes",
            Some(Source::Podcasts) => "Podcasts",
            Some(Source::Audiobooks) => "Audiobooks",
            Some(Source::Queue) => "Up next",
            Some(Source::Devices) => "Devices",
            Some(
                Source::Playlist { name, .. }
                | Source::Album { name, .. }
                | Source::Artist { name, .. }
                | Source::Podcast { name, .. }
                | Source::Audiobook { name, .. },
            ) => name,
            Some(Source::Search(_)) | None => {
                let mut title = vec![Span::styled("Search: ", green)];
                if self.screen.typing {
                    // Shows the row with the cursor, so a long search scrolls.
                    let (rows, at) = self.screen.input.rows(cells.saturating_sub(8).max(1));
                    title.extend(rows.into_iter().nth(at).unwrap_or_default());
                } else {
                    title.push(Span::raw(self.screen.input.text()));
                }
                return title;
            }
        };
        vec![Span::styled(truncate(name, cells), green)]
    }

    /// Whether `what` was asked for twice in a row. The first time, says so.
    fn confirmed(&mut self, armed: Option<&str>, what: &str, says: &str) -> bool {
        if armed == Some(what) {
            return true;
        }
        self.screen.armed = Some(what.to_owned());
        let mut listing = Listing::load();
        listing.note = Some(says.to_owned());
        listing.save();
        false
    }

    pub(super) fn list_key(&mut self, event: &KeyEvent) {
        // Any other key takes back what was armed.
        let armed = self.screen.armed.take();
        match event.key.as_str() {
            "Esc" => self.back(),
            "Enter" if self.screen.typing => self.submit_search(),
            "Down" if self.screen.typing => self.screen.typing = false,
            _ if self.screen.typing => {
                self.screen.input.on_key(event);
            }
            "/" => self.screen.typing = true,
            "Enter" => self.choose(),
            "p" => self.play_selected(),
            "e" => self.queue_selected(),
            "f" => self.save_selected(armed.as_deref()),
            _ => {
                let listing = Listing::load();
                let (count, page) = (listing.rows.len(), self.page());
                self.screen.list.on_key(event, count, page);
                self.screen.list.settle(count, page);
                self.load_more(&listing);
            }
        }
    }

    pub(super) fn list_mouse(&mut self, event: &MouseEvent) {
        let listing = Listing::load();
        let (count, page) = (listing.rows.len(), self.page());
        if self.screen.list.on_mouse(event, ROWS_FROM, count, page) {
            self.choose();
            return;
        }
        self.screen.list.settle(count, page);
        self.load_more(&listing);
    }

    fn submit_search(&mut self) {
        let query = self.screen.input.text().trim().to_owned();
        if query.is_empty() {
            return;
        }
        self.screen.typing = false;
        self.screen.list = List::default();
        let source = Source::Search(query);
        Listing {
            source: Some(source.clone()),
            ..Listing::default()
        }
        .save();
        self.load_rows(&source, 0);
    }

    fn selected(&self) -> Option<Found> {
        Listing::load().rows.get(self.screen.list.selected).cloned()
    }

    /// Opens what holds songs, and plays a song.
    fn choose(&mut self) {
        let Some(found) = self.selected() else {
            return;
        };
        if let Some(source) = found.opens {
            return self.open(source);
        }
        // The artist at the top of their own page plays.
        let here = matches!(self.screen.trail.last(), Some(Source::Artist { uri, .. }) if *uri == found.uri);
        if here {
            return self.play_selected();
        }
        match found.kind.as_str() {
            "device" => self.move_to(&found.uri),
            "playlist" => self.open(Source::Playlist {
                uri: found.uri,
                name: found.name,
            }),
            "album" => self.open(Source::Album {
                uri: found.uri,
                name: found.name,
            }),
            "artist" => self.open(Source::Artist {
                uri: found.uri,
                name: found.name,
            }),
            "podcast" => self.open(Source::Podcast {
                uri: found.uri,
                name: found.name,
            }),
            "book" => self.open(Source::Audiobook {
                uri: found.uri,
                name: found.name,
            }),
            _ => self.play_selected(),
        }
    }

    /// Plays the row, whatever it is.
    fn play_selected(&mut self) {
        let listing = Listing::load();
        let Some(found) = listing.rows.get(self.screen.list.selected) else {
            return;
        };
        if found.kind == "device" {
            return self.move_to(&found.uri);
        }
        if let Some(source) = &found.opens {
            // A part of the library can't be played by name, so open it to play what is in it.
            return self.open(source.clone());
        }
        let loose = matches!(
            listing.source,
            Some(Source::Liked | Source::Recent | Source::TopSongs)
        );
        if loose {
            // These have no playlist to go on in, so send the ones after it too.
            let uris: Vec<&str> = listing.rows[self.screen.list.selected..]
                .iter()
                .take(SENT_AT_ONCE)
                .map(|row| row.uri.as_str())
                .collect();
            self.start_playing(&["songs", &uris.join(",")]);
        } else {
            let context = found.context.as_deref().unwrap_or_default();
            let from = found.resume_ms.to_string();
            self.start_playing(&["start", &found.uri, context, &from]);
        }
        self.screen.trail.clear();
        self.show(View::Player);
    }

    fn move_to(&mut self, device: &str) {
        self.start(&["transfer", device]);
        self.screen.trail.clear();
        self.show(View::Player);
    }

    /// Saves or follows the row, or takes that back.
    fn save_selected(&mut self, armed: Option<&str>) {
        let Some(found) = self.selected() else {
            return;
        };
        match found.kind.as_str() {
            "song" | "episode" | "album" | "podcast" | "book" => {}
            // Removing your own playlist from the library is how Spotify deletes it.
            "artist" | "playlist" => {
                let says = format!("Press f again to follow or unfollow {}.", found.name);
                if !self.confirmed(armed, &found.uri, &says) {
                    return;
                }
            }
            _ => return,
        }
        self.start(&["save", &found.uri]);
    }

    fn queue_selected(&mut self) {
        let queues = |found: &Found| found.kind == "song" || found.kind == "episode";
        if let Some(song) = self.selected().filter(queues) {
            self.start(&["queue", &song.uri]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rexkit_block::RexBlock;

    #[test]
    fn typing_a_search_keeps_its_letters_and_survives_a_restart() {
        let mut block = Spotify::load();
        block.logged_in = true;
        block.screen.view = View::List;
        block.screen.typing = true;
        for key in ["n", "p", "Space", "d"] {
            block.on_key(KeyEvent {
                key: key.to_owned(),
                ctrl: false,
                alt: false,
                shift: false,
            });
        }
        let mut again = Spotify::load();
        again.on_init(block.save_state());
        assert_eq!(again.screen.input.text(), "np d");
        assert!(again.screen.typing);
    }
}
