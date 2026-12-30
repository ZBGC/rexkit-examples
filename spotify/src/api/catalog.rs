//! Lists of things to play: search results, for one.

use super::{send, Error, API};
use crate::auth;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The most of each kind that Spotify gives for one search.
const SEARCH_PAGE: u32 = 10;

/// Where a list comes from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Source {
    Search(String),
}

/// A row of a list.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Found {
    /// `song`, `album`, `artist` or `playlist`.
    pub(crate) kind: String,
    pub(crate) name: String,
    /// The artists, or the owner of a playlist.
    pub(crate) by: String,
    pub(crate) uri: String,
    /// What a song plays within, so that music goes on after it.
    pub(crate) context: Option<String>,
}

/// Some rows, and where the ones after them start.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Page {
    pub(crate) rows: Vec<Found>,
    pub(crate) next: Option<u32>,
}

fn text(value: &Value) -> String {
    value.as_str().unwrap_or_default().to_owned()
}

/// A song, album, artist or playlist. `None` where Spotify puts `null`, or hides one.
fn row(item: &Value) -> Option<Found> {
    let uri = item["uri"].as_str()?;
    let artists: Vec<&str> = item["artists"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|artist| artist["name"].as_str())
        .collect();
    let by = if artists.is_empty() {
        text(&item["owner"]["display_name"])
    } else {
        artists.join(", ")
    };
    let kind = match item["type"].as_str()? {
        "track" => "song",
        other => other,
    };
    Some(Found {
        kind: kind.to_owned(),
        name: text(&item["name"]),
        by,
        uri: uri.to_owned(),
        context: item["album"]["uri"].as_str().map(str::to_owned),
    })
}

fn search_page(body: &Value, offset: u32) -> Page {
    let groups = ["tracks", "albums", "artists", "playlists"];
    let rows = groups
        .iter()
        .flat_map(|group| body[group]["items"].as_array().into_iter().flatten())
        .filter_map(row)
        .collect();
    let more = groups.iter().any(|group| body[group]["next"].is_string());
    Page {
        rows,
        next: more.then_some(offset + SEARCH_PAGE),
    }
}

/// The rows of `source` from `offset` on.
pub(crate) fn list(source: &Source, offset: u32) -> Result<Page, Error> {
    let get = |path: String| send("GET", &format!("{API}/{path}"), None);
    match source {
        Source::Search(query) => {
            let body = get(format!(
                "search?type=track,album,artist,playlist&limit={SEARCH_PAGE}&offset={offset}&q={}",
                auth::encode(query)
            ))?;
            Ok(search_page(&body, offset))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_search_results_and_knows_if_there_are_more() {
        let body = json!({
            "tracks": { "next": "url", "items": [{ "type": "track", "name": "S",
                "uri": "spotify:track:1", "artists": [{ "name": "A" }],
                "album": { "uri": "spotify:album:2" } }] },
            "playlists": { "items": [null, { "type": "playlist", "name": "P",
                "uri": "spotify:playlist:3", "owner": { "display_name": "O" } }] },
        });
        let page = search_page(&body, 0);
        assert_eq!(page.next, Some(10));
        assert_eq!(page.rows.len(), 2);
        assert_eq!(
            (page.rows[0].kind.as_str(), page.rows[0].context.as_deref()),
            ("song", Some("spotify:album:2"))
        );
        assert_eq!(
            (page.rows[1].kind.as_str(), page.rows[1].by.as_str()),
            ("playlist", "O")
        );
    }
}
