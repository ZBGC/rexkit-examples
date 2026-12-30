//! The search box and its results.

use super::{line, Spotify, View, GREEN};
use crate::state::Search;
use rexkit_block::{
    widgets::{truncate, List},
    Frame, KeyEvent, MouseEvent, Span, Style,
};

/// The first row of results.
const RESULTS_ROW: u16 = 4;

impl Spotify {
    /// How many results fit.
    fn page(&self) -> usize {
        usize::from(self.size.1.saturating_sub(RESULTS_ROW + 1)).max(1)
    }

    pub(super) fn draw_search(&self, frame: &mut Frame) {
        let dim = Style::plain().dim();
        let cells = usize::from(frame.width.saturating_sub(4));

        let mut prompt = vec![Span::styled("Search: ", Style::plain().fg(GREEN))];
        if self.screen.typing {
            // Shows the row with the cursor, so a long search scrolls.
            let (rows, at) = self.screen.input.rows(cells.saturating_sub(8).max(1));
            prompt.extend(rows.into_iter().nth(at).unwrap_or_default());
        } else {
            prompt.push(Span::raw(self.screen.input.text()));
        }
        frame.print(3, 1, prompt);
        let help = if self.screen.typing {
            "enter to search · esc to go back"
        } else {
            "enter plays · a queues a song · / edits · esc goes back"
        };
        line(frame, 3, 2, help, dim.clone());

        let search = Search::load();
        let status = match &search {
            Search { query, .. } if query.is_empty() => "",
            Search { done: false, .. } => "searching…",
            Search {
                problem: Some(problem),
                ..
            } => problem,
            Search { results, .. } if results.is_empty() => "Nothing found.",
            _ => "Results from Spotify",
        };
        line(frame, 3, 3, status, dim);

        let shown = self.screen.list.visible(search.results.len(), self.page());
        for (row, index) in (RESULTS_ROW..).zip(shown) {
            let found = &search.results[index];
            let text = format!("{:<9}{} · {}", found.kind, found.name, found.by);
            let style = if !self.screen.typing && index == self.screen.list.selected {
                Style::plain().fg("#101216").bg(GREEN)
            } else {
                Style::plain()
            };
            frame.print_styled(3, row, truncate(&text, cells), style);
        }
    }

    pub(super) fn search_key(&mut self, event: &KeyEvent) {
        match event.key.as_str() {
            "Esc" => self.show(View::Player),
            "Enter" if self.screen.typing => self.submit_search(),
            "Down" if self.screen.typing => self.screen.typing = false,
            _ if self.screen.typing => {
                self.screen.input.on_key(event);
            }
            "/" => self.screen.typing = true,
            "Enter" => self.play_selected(),
            "a" => self.queue_selected(),
            _ => {
                let (count, page) = (Search::load().results.len(), self.page());
                self.screen.list.on_key(event, count, page);
                self.screen.list.settle(count, page);
            }
        }
    }

    pub(super) fn search_mouse(&mut self, event: &MouseEvent) {
        let (count, page) = (Search::load().results.len(), self.page());
        if self.screen.list.on_mouse(event, RESULTS_ROW, count, page) {
            self.play_selected();
        }
        self.screen.list.settle(count, page);
    }

    fn submit_search(&mut self) {
        let query = self.screen.input.text().trim().to_owned();
        if query.is_empty() {
            return;
        }
        self.screen.typing = false;
        self.screen.list = List::default();
        // Saved first, so that the answer to an older search is dropped.
        Search {
            query: query.clone(),
            ..Search::default()
        }
        .save();
        self.start(&["search", &query]);
    }

    fn play_selected(&mut self) {
        if let Some(found) = Search::load().results.get(self.screen.list.selected) {
            let album = found.album_uri.as_deref().unwrap_or_default();
            self.start_playing(&["start", &found.uri, album]);
            self.show(View::Player);
        }
    }

    fn queue_selected(&mut self) {
        let search = Search::load();
        let selected = search.results.get(self.screen.list.selected);
        if let Some(song) = selected.filter(|found| found.kind == "song") {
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
        block.show(View::Search);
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
