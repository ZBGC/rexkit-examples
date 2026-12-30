//! Lists of things to play (search results, the library, the queue), and saving to the library.

use super::{player, send, Error, API};
use crate::auth;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The most of each kind that Spotify gives for one search.
const SEARCH_PAGE: u32 = 10;
const LIBRARY_PAGE: u32 = 50;
/// The most albums that Spotify gives at once for an artist.
const ARTIST_PAGE: u32 = 10;

/// Where a list comes from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum Source {
    Search(String),
    /// Liked Songs, then the playlists.
    Library,
    Liked,
    /// What plays next.
    Queue,
    /// Where music can play.
    Devices,
    Playlist {
        uri: String,
        name: String,
    },
    Album {
        uri: String,
        name: String,
    },
    /// Their albums and singles.
    Artist {
        uri: String,
        name: String,
    },
}

/// A row of a list.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Found {
    /// `song`, `album`, `artist`, `playlist` or `liked`.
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
        "track" | "episode" => "song",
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

/// A page of the library. Songs are under `field`, inside each item.
fn library_page(body: &Value, field: Option<&str>, offset: u32, size: u32) -> Page {
    let rows = body["items"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|item| row(field.map_or(item, |field| &item[field])))
        .collect();
    Page {
        rows,
        next: body["next"].is_string().then_some(offset + size),
    }
}

/// The ID in a URI such as `spotify:album:abc`.
fn id(uri: &str) -> String {
    auth::encode(uri.rsplit(':').next().unwrap_or_default())
}

fn queue_page(body: &Value) -> Page {
    let rows = body["queue"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(row)
        .collect();
    Page { rows, next: None }
}

/// Each device as a row, with its ID where a song has its URI.
fn device_page() -> Result<Page, Error> {
    let rows = player::devices()?
        .into_iter()
        .map(|device| Found {
            kind: "device".to_owned(),
            name: device.name,
            by: if device.active { "playing here" } else { "" }.to_owned(),
            uri: device.id,
            context: None,
        })
        .collect();
    Ok(Page { rows, next: None })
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
        Source::Library => {
            let body = get(format!("me/playlists?limit={LIBRARY_PAGE}&offset={offset}"))?;
            let mut page = library_page(&body, None, offset, LIBRARY_PAGE);
            if offset == 0 {
                let liked = Found {
                    kind: "liked".to_owned(),
                    name: "Liked Songs".to_owned(),
                    ..Found::default()
                };
                page.rows.insert(0, liked);
            }
            Ok(page)
        }
        Source::Devices => device_page(),
        Source::Queue => Ok(queue_page(&get("me/player/queue".to_owned())?)),
        Source::Liked => {
            let body = get(format!("me/tracks?limit={LIBRARY_PAGE}&offset={offset}"))?;
            Ok(library_page(&body, Some("track"), offset, LIBRARY_PAGE))
        }
        Source::Playlist { uri, .. } => {
            let path = format!("playlists/{}/items", id(uri));
            let body = get(format!("{path}?limit={LIBRARY_PAGE}&offset={offset}"))?;
            let mut page = library_page(&body, Some("item"), offset, LIBRARY_PAGE);
            // A song plays within the playlist, not within its album.
            for row in &mut page.rows {
                row.context = Some(uri.clone());
            }
            Ok(page)
        }
        Source::Album { uri, .. } => {
            let path = format!("albums/{}/tracks", id(uri));
            let body = get(format!("{path}?limit={LIBRARY_PAGE}&offset={offset}"))?;
            let mut page = library_page(&body, None, offset, LIBRARY_PAGE);
            // Spotify leaves the album out of its own songs.
            for row in &mut page.rows {
                row.context = Some(uri.clone());
            }
            Ok(page)
        }
        Source::Artist { uri, .. } => {
            let path = format!("artists/{}/albums", id(uri));
            let query = format!("include_groups=album,single&limit={ARTIST_PAGE}&offset={offset}");
            let body = get(format!("{path}?{query}"))?;
            Ok(library_page(&body, None, offset, ARTIST_PAGE))
        }
    }
}

/// Whether a song or album is in the library.
pub(crate) fn is_saved(uri: &str) -> Result<bool, Error> {
    let url = format!("{API}/me/library/contains?uris={}", auth::encode(uri));
    Ok(send("GET", &url, None)?[0].as_bool().unwrap_or_default())
}

/// Saves to the library, or removes what is there. `true` if it saved.
pub(crate) fn toggle_saved(uri: &str) -> Result<bool, Error> {
    let save = !is_saved(uri)?;
    let method = if save { "PUT" } else { "DELETE" };
    send(
        method,
        &format!("{API}/me/library?uris={}", auth::encode(uri)),
        None,
    )?;
    Ok(save)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_songs_from_a_playlist_page() {
        let song = json!({ "type": "track", "name": "S", "uri": "spotify:track:1" });
        let body = json!({ "next": null, "items": [{ "item": song }, { "item": null }] });
        let page = library_page(&body, Some("item"), 50, LIBRARY_PAGE);
        assert_eq!((page.rows.len(), page.next), (1, None));
        assert_eq!(id("spotify:playlist:abc"), "abc");
    }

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
