# rexkit-spotify

A [Rex](https://www.superlogical.com/rex) block that shows what Spotify is playing, with buttons to play, pause and skip. It runs on macOS, Linux and Windows, and needs Rex 1.1.0-preview.4 or later.

The block plays no sound itself. It controls a device that does: the Spotify app, a tab with [the web player](https://open.spotify.com), a phone or a speaker.

## Set up

You need Spotify Premium, and your own Spotify app:

1. In [Spotify's dashboard](https://developer.spotify.com/dashboard), create an app for the **Web API**.
2. Add the redirect URI `http://127.0.0.1:8888/callback`.
3. Copy its **Client ID**. The block doesn't use the client secret.

Then, from the top of this repository:

```bash
cargo install --path spotify
rexkit-spotify login CLIENT_ID
rexkit-spotify install
rex config reload
rex block new dev.rexkit.spotify
```

## Use

| Key | What it does |
| --- | --- |
| `space` | Play or pause |
| `n`, `p` | Next, previous |
| left, right | Back or forward 10 seconds |
| up, down | Volume, on devices that allow it |
| `s`, `x` | Shuffle, repeat |
| `/` | Search for songs, albums, artists and playlists |
| `b` | Your library: liked songs, albums, artists, recent and top, podcasts, audiobooks, playlists |
| `i` | Add the song to a playlist |
| `q` | The queue: what plays next |
| `d` | Devices: choose where it plays |
| `a`, `t` | Album, artist of the song |
| `f` | Save or unsave the song |
| `l` | Lyrics |
| `o` | Open the song on the web |
| `r` | Refresh |

In a list, `enter` plays a song or opens a playlist, album or artist, `p` plays the row, `e` adds a song to the queue, `f` saves or unsaves, follows or unfollows an artist or playlist (press it twice), and `esc` goes back. `i` adds the row to a playlist. In your library, `c` makes a playlist and `m` renames one. In a playlist, `x` removes a song (press it twice) and `[` `]` move it. More results load as you reach the bottom. Podcast episodes go on from where you left them. You can also click the buttons, the progress bar, a result and the device's name.

In a pane 80 columns or wider, the cover is beside the player, drawn with colored characters.

While a pane is open, it asks Spotify what is playing every 10 seconds, or at the end of the song, every 30 seconds when paused and every minute when there is nothing. While Soloist plays, it doesn't ask: one background process listens to Soloist, which needs its local socket (no password, this computer only). Soloist is stopped after 10 minutes without music.

## Play on this computer without the Spotify app

[Spotify Soloist](https://developer.spotify.com/personal/documentation/soloist) is Spotify's own player without a window, for Linux, Apple Silicon Macs and x86_64 Windows. Download it, save your Soloist key with its `setup-api-key` command, and tell the block where it is:

```bash
rexkit-spotify soloist PATH_TO_SOLOIST
rexkit-spotify player soloist
```

Or choose it for one pane: `rex block new dev.rexkit.spotify '{"player":"soloist"}'`. Then playing starts Soloist if it isn't running, and plays on this computer, as a device named Rex. The first time, pick Rex once in a Spotify app. `rexkit-spotify player app` goes back.

## Lyrics

Lyrics are off. They come from [LRCLIB](https://lrclib.net), which gets the title, artist, album and length of each song whose lyrics you look at. **Spotify's [Developer Policy](https://developer.spotify.com/personal/documentation/policy) (III.5) doesn't allow lyrics from another service, so Spotify may end your app's access.** To turn them on anyway: `rexkit-spotify lyrics on`.

## What it saves

The tokens are in `tokens.json`, in `%APPDATA%\rexkit-spotify` on Windows and `~/.config/rexkit-spotify` elsewhere. The list on screen is kept there too. Anyone who can read it can control your playback. `rexkit-spotify logout` deletes it. Spotify ends a login after 6 months; then log in again.
