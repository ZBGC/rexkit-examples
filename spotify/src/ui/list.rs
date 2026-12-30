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

impl Spotify {
    /// How many rows fit.
    fn page(&self) -> usize {
        usize::from(self.size.1.saturating_sub(ROWS_FROM + 1)).max(1)
    }

    /// Shows an empty search box.
    pub(super) fn search(&mut self) {
        self.show(View::List);
        self.screen.typing = true;
        Listing::default().save();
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

        let mut title = vec![Span::styled("Search: ", Style::plain().fg(GREEN))];
        if self.screen.typing {
            // Shows the row with the cursor, so a long search scrolls.
            let (rows, at) = self.screen.input.rows(cells.saturating_sub(8).max(1));
            title.extend(rows.into_iter().nth(at).unwrap_or_default());
        } else {
            title.push(Span::raw(self.screen.input.text()));
        }
        frame.print(3, 1, title);
        let help = if self.screen.typing {
            "enter to search · esc to go back"
        } else {
            "enter plays · e adds to queue · / searches · esc goes back"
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
            _ => "from Spotify",
        };
        line(frame, 3, 3, status, dim);

        let shown = self.screen.list.visible(listing.rows.len(), self.page());
        for (row, index) in (ROWS_FROM..).zip(shown) {
            let Found { kind, name, by, .. } = &listing.rows[index];
            let text = format!("{kind:<9}{name} · {by}");
            let style = if !self.screen.typing && index == self.screen.list.selected {
                Style::plain().fg("#101216").bg(GREEN)
            } else {
                Style::plain()
            };
            frame.print_styled(3, row, truncate(&text, cells), style);
        }
    }

    pub(super) fn list_key(&mut self, event: &KeyEvent) {
        match event.key.as_str() {
            "Esc" => self.show(View::Player),
            "Enter" if self.screen.typing => self.submit_search(),
            "Down" if self.screen.typing => self.screen.typing = false,
            _ if self.screen.typing => {
                self.screen.input.on_key(event);
            }
            "/" => self.screen.typing = true,
            "Enter" => self.choose(),
            "e" => self.queue_selected(),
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

    /// Does what a row is for.
    fn choose(&mut self) {
        if let Some(found) = self.selected() {
            let context = found.context.unwrap_or_default();
            self.start_playing(&["start", &found.uri, &context]);
            self.show(View::Player);
        }
    }

    fn queue_selected(&mut self) {
        if let Some(song) = self.selected().filter(|found| found.kind == "song") {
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
