//! The parts of Spotify's Web API that control what is playing.
//! <https://developer.spotify.com/documentation/web-api/reference/start-a-users-playback>

// Clippy wants `pub`, which `unreachable_pub` rejects.
#![allow(clippy::redundant_pub_crate)]

use crate::auth;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{fmt, sync::Arc, time::Duration};

const PLAYER: &str = "https://api.spotify.com/v1/me/player";

/// What is playing, and where.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Playback {
    pub(crate) title: String,
    pub(crate) artist: String,
    pub(crate) playing: bool,
    pub(crate) progress_ms: u64,
    pub(crate) duration_ms: u64,
    pub(crate) device: String,
    pub(crate) device_id: String,
    pub(crate) uri: String,
    pub(crate) album: String,
    /// `None` when the device can't change it.
    pub(crate) volume: Option<u8>,
    pub(crate) shuffle: bool,
    /// `off`, `context` or `track`.
    pub(crate) repeat: String,
    /// The cover, at Spotify's smallest size.
    #[serde(default)]
    pub(crate) image: String,
}

/// Something that a search found.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Found {
    /// `song`, `album`, `artist` or `playlist`.
    pub(crate) kind: String,
    pub(crate) name: String,
    /// The artists, or the owner of a playlist.
    pub(crate) by: String,
    pub(crate) uri: String,
    /// The album that a song is on.
    pub(crate) album_uri: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Error {
    /// Too many requests. Wait this many seconds.
    Wait(u64),
    /// Nothing to play on.
    NoDevice,
    Other(String),
}

impl From<String> for Error {
    fn from(message: String) -> Self {
        Self::Other(message)
    }
}

impl fmt::Display for Error {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Wait(seconds) => write!(out, "Spotify asks to wait {seconds}s."),
            Self::NoDevice => out.write_str("No device. Press o to open the web player."),
            Self::Other(message) => out.write_str(message),
        }
    }
}

pub(crate) fn agent() -> Result<ureq::Agent, String> {
    let tls = native_tls::TlsConnector::new().map_err(|err| err.to_string())?;
    Ok(ureq::AgentBuilder::new()
        .tls_connector(Arc::new(tls))
        .timeout(Duration::from_secs(10))
        .build())
}

/// Sends a request. The answer is `Null` when there's nothing in it, as with HTTP 204.
fn send(method: &str, url: &str, body: Option<&Value>) -> Result<Value, Error> {
    let token = auth::access_token()?;
    let request = agent()?
        .request(method, url)
        .set("Authorization", &format!("Bearer {token}"));
    let response = match body {
        Some(body) => request.send_json(body),
        // Spotify refuses a `PUT` or `POST` that doesn't say how long it is.
        None if method != "GET" => request.set("Content-Length", "0").call(),
        None => request.call(),
    };
    match response {
        Ok(response) => {
            let text = response
                .into_string()
                .map_err(|err| Error::Other(err.to_string()))?;
            Ok(serde_json::from_str(&text).unwrap_or(Value::Null))
        }
        Err(ureq::Error::Status(status, response)) => {
            let wait = response
                .header("Retry-After")
                .and_then(|text| text.parse().ok());
            let body = response.into_json().unwrap_or(Value::Null);
            Err(error(status, wait, &body))
        }
        Err(err) => Err(Error::Other(err.to_string())),
    }
}

fn error(status: u16, retry_after: Option<u64>, body: &Value) -> Error {
    let reason = body["error"]["reason"]
        .as_str()
        .or_else(|| body["reason"].as_str());
    match status {
        429 => Error::Wait(retry_after.unwrap_or(30)),
        404 if reason == Some("NO_ACTIVE_DEVICE") => Error::NoDevice,
        _ => Error::Other(
            body["error"]["message"]
                .as_str()
                .map_or_else(|| format!("Spotify: HTTP {status}"), str::to_owned),
        ),
    }
}

/// `None` when nothing is playing anywhere.
fn parse(body: &Value) -> Option<Playback> {
    let item = body.get("item").filter(|item| item.is_object())?;
    let text = |value: &Value| value.as_str().unwrap_or_default().to_owned();
    // A song has artists, and a podcast episode has a show.
    let artists: Vec<&str> = item["artists"]
        .as_array()
        .map(|artists| {
            artists
                .iter()
                .filter_map(|artist| artist["name"].as_str())
                .collect()
        })
        .unwrap_or_default();
    let artist = if artists.is_empty() {
        text(&item["show"]["name"])
    } else {
        artists.join(", ")
    };
    Some(Playback {
        title: text(&item["name"]),
        artist,
        playing: body["is_playing"].as_bool().unwrap_or_default(),
        progress_ms: body["progress_ms"].as_u64().unwrap_or_default(),
        duration_ms: item["duration_ms"].as_u64().unwrap_or_default(),
        device: text(&body["device"]["name"]),
        device_id: text(&body["device"]["id"]),
        uri: text(&item["uri"]),
        album: text(&item["album"]["name"]),
        volume: body["device"]["volume_percent"]
            .as_u64()
            .filter(|_| body["device"]["supports_volume"].as_bool() != Some(false))
            .and_then(|volume| u8::try_from(volume).ok()),
        shuffle: body["shuffle_state"].as_bool().unwrap_or_default(),
        repeat: text(&body["repeat_state"]),
        // The largest comes first. An episode has its own pictures.
        image: item["album"]["images"]
            .as_array()
            .or_else(|| item["images"].as_array())
            .and_then(|images| images.last())
            .map(|image| text(&image["url"]))
            .unwrap_or_default(),
    })
}

pub(crate) fn playback() -> Result<Option<Playback>, Error> {
    let body = send("GET", &format!("{PLAYER}?additional_types=episode"), None)?;
    Ok(parse(&body))
}

/// The ID and name of each device that takes commands.
fn devices() -> Result<Vec<(String, String)>, Error> {
    let body = send("GET", &format!("{PLAYER}/devices"), None)?;
    Ok(body["devices"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|device| !device["is_restricted"].as_bool().unwrap_or_default())
        .filter_map(|device| {
            let name = device["name"].as_str().unwrap_or_default();
            Some((device["id"].as_str()?.to_owned(), name.to_owned()))
        })
        .collect())
}

pub(crate) fn device_named(name: &str) -> Result<Option<String>, Error> {
    Ok(devices()?
        .into_iter()
        .find(|(_, found)| found == name)
        .map(|(id, _)| id))
}

/// The request for a command that needs no answer, such as `["seek", "1000"]`.
fn request_for(words: &[&str]) -> Option<(&'static str, String)> {
    let value = |name: &str, value: &str| format!("{PLAYER}/{name}={}", auth::encode(value));
    Some(match *words {
        ["pause"] => ("PUT", format!("{PLAYER}/pause")),
        ["next"] => ("POST", format!("{PLAYER}/next")),
        ["previous"] => ("POST", format!("{PLAYER}/previous")),
        ["seek", ms] => ("PUT", value("seek?position_ms", ms)),
        ["volume", percent] => ("PUT", value("volume?volume_percent", percent)),
        ["shuffle", on] => ("PUT", value("shuffle?state", on)),
        ["repeat", state] => ("PUT", value("repeat?state", state)),
        ["queue", uri] => ("POST", value("queue?uri", uri)),
        _ => return None,
    })
}

/// Sends such a command. `None` if `words` aren't one.
pub(crate) fn control(words: &[&str]) -> Option<Result<(), Error>> {
    let (method, url) = request_for(words)?;
    Some(send(method, &url, None).map(drop))
}

/// Goes on with the music, on `device`. With none given and none active, on the first there is.
pub(crate) fn play(device: Option<&str>) -> Result<(), Error> {
    if let Some(id) = device {
        return transfer(id, true);
    }
    match send("PUT", &format!("{PLAYER}/play"), None) {
        Err(Error::NoDevice) => transfer(&first_device()?, true),
        other => other.map(drop),
    }
}

fn first_device() -> Result<String, Error> {
    devices()?
        .into_iter()
        .next()
        .map(|(id, _)| id)
        .ok_or(Error::NoDevice)
}

/// What to send to play a search result. A song plays within its album, so music goes on after it.
fn start_body(uri: &str, album_uri: Option<&str>) -> Value {
    if !uri.starts_with("spotify:track:") {
        return json!({ "context_uri": uri });
    }
    album_uri.map_or_else(
        || json!({ "uris": [uri] }),
        |album| json!({ "context_uri": album, "offset": { "uri": uri } }),
    )
}

/// Plays a song, album, artist or playlist, on `device` if given.
pub(crate) fn start(uri: &str, album_uri: Option<&str>, device: Option<&str>) -> Result<(), Error> {
    let body = start_body(uri, album_uri);
    let on = |id: &str| {
        let url = format!("{PLAYER}/play?device_id={}", auth::encode(id));
        send("PUT", &url, Some(&body)).map(drop)
    };
    if let Some(id) = device {
        return on(id);
    }
    match send("PUT", &format!("{PLAYER}/play"), Some(&body)) {
        Err(Error::NoDevice) => on(&first_device()?),
        other => other.map(drop),
    }
}

/// Spotify allows at most 10 of each kind.
pub(crate) fn search(query: &str) -> Result<Vec<Found>, Error> {
    let url = format!(
        "https://api.spotify.com/v1/search?type=track,album,artist,playlist&limit=5&q={}",
        auth::encode(query)
    );
    Ok(found(&send("GET", &url, None)?))
}

fn found(body: &Value) -> Vec<Found> {
    let text = |value: &Value| value.as_str().unwrap_or_default().to_owned();
    let groups = [
        ("tracks", "song"),
        ("albums", "album"),
        ("artists", "artist"),
        ("playlists", "playlist"),
    ];
    let mut all = Vec::new();
    for (group, kind) in groups {
        // Spotify puts `null` where it may not show a playlist.
        for item in body[group]["items"].as_array().into_iter().flatten() {
            let Some(uri) = item["uri"].as_str() else {
                continue;
            };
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
            all.push(Found {
                kind: kind.to_owned(),
                name: text(&item["name"]),
                by,
                uri: uri.to_owned(),
                album_uri: item["album"]["uri"].as_str().map(str::to_owned),
            });
        }
    }
    all
}

fn transfer(id: &str, play: bool) -> Result<(), Error> {
    let body = json!({ "device_ids": [id], "play": play });
    send("PUT", PLAYER, Some(&body)).map(drop)
}

/// The device after `current`, going round.
fn following<'a>(ids: &'a [String], current: &str) -> Option<&'a String> {
    let next = ids
        .iter()
        .position(|id| id == current)
        .map_or(0, |at| at + 1);
    ids.get(next % ids.len().max(1))
}

/// Moves playback to the next device.
pub(crate) fn next_device(current: &str, playing: bool) -> Result<(), Error> {
    let ids: Vec<String> = devices()?.into_iter().map(|(id, _)| id).collect();
    transfer(following(&ids, current).ok_or(Error::NoDevice)?, playing)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_a_song_and_an_episode() {
        let song = json!({
            "is_playing": true, "progress_ms": 1000, "device": { "id": "d", "name": "PC" },
            "item": { "name": "Song", "duration_ms": 2000,
                      "artists": [{ "name": "A" }, { "name": "B" }] },
        });
        let playback = parse(&song).unwrap_or_default();
        assert_eq!((playback.artist.as_str(), playback.playing), ("A, B", true));
        let episode = json!({ "item": { "name": "Ep", "show": { "name": "Show" } } });
        assert_eq!(parse(&episode).unwrap_or_default().artist, "Show");
        assert_eq!(parse(&Value::Null), None);
    }

    #[test]
    fn understands_errors() {
        let none = json!({ "error": { "reason": "NO_ACTIVE_DEVICE", "message": "No device" } });
        assert_eq!(error(404, None, &none), Error::NoDevice);
        assert_eq!(error(429, Some(7), &Value::Null), Error::Wait(7));
        assert_eq!(
            error(500, None, &Value::Null),
            Error::Other("Spotify: HTTP 500".to_owned())
        );
    }

    #[test]
    fn a_song_plays_within_its_album() {
        let song = start_body("spotify:track:1", Some("spotify:album:2"));
        assert_eq!(song["context_uri"], "spotify:album:2");
        assert_eq!(song["offset"]["uri"], "spotify:track:1");
        assert_eq!(
            start_body("spotify:track:1", None)["uris"][0],
            "spotify:track:1"
        );
        assert_eq!(
            start_body("spotify:artist:3", None)["context_uri"],
            "spotify:artist:3"
        );
    }

    #[test]
    fn search_results_skip_hidden_playlists() {
        let body = json!({
            "tracks": { "items": [{ "name": "S", "uri": "spotify:track:1",
                "artists": [{ "name": "A" }], "album": { "uri": "spotify:album:2" } }] },
            "playlists": { "items": [null, { "name": "P", "uri": "spotify:playlist:3",
                "owner": { "display_name": "O" } }] },
        });
        let all = found(&body);
        assert_eq!(all.len(), 2);
        assert_eq!(
            (all[0].by.as_str(), all[0].album_uri.as_deref()),
            ("A", Some("spotify:album:2"))
        );
        assert_eq!(
            (all[1].kind.as_str(), all[1].by.as_str()),
            ("playlist", "O")
        );
    }

    #[test]
    fn commands_become_requests() {
        let url = |words: &[&str]| request_for(words).map(|(_, url)| url);
        assert_eq!(url(&["pause"]), Some(format!("{PLAYER}/pause")));
        assert_eq!(
            url(&["seek", "1000"]),
            Some(format!("{PLAYER}/seek?position_ms=1000"))
        );
        let queued = format!("{PLAYER}/queue?uri=spotify%3Atrack%3A1");
        assert_eq!(url(&["queue", "spotify:track:1"]), Some(queued));
        assert_eq!(url(&["install"]), None);
    }

    #[test]
    fn devices_go_round() {
        let ids = ["a".to_owned(), "b".to_owned()];
        assert_eq!(following(&ids, "a"), Some(&ids[1]));
        assert_eq!(following(&ids, "b"), Some(&ids[0]));
        assert_eq!(following(&ids, "gone"), Some(&ids[0]));
        assert_eq!(following(&[], "a"), None);
    }
}
