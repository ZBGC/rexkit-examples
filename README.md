# RexKit examples

[![CI](https://github.com/ZBGC/rexkit-examples/actions/workflows/ci.yml/badge.svg)](https://github.com/ZBGC/rexkit-examples/actions/workflows/ci.yml)

Custom blocks for [Superlogical Rex](https://www.superlogical.com/rex), made with [RexKit](https://github.com/ZBGC/rexkit). Install them, or read them to see how a block is made. They aren't part of RexKit: installing it doesn't add any of them.

## In Lua

Each is one file, `block.lua`, beside a copy of [RexKit's kit](https://github.com/ZBGC/rexkit/blob/main/docs/lua-kit.md).

![The Player block: a music player with a moving cover, its own fonts, and buttons](demo/player.gif)

| Block | What it does |
| --- | --- |
| [Player](lua/player/block.lua) | Plays the music in a folder, with a GIF, video or picture as the cover. It has normal fonts, and buttons to click. For macOS |
| [Vitals](lua/vitals/block.lua) | How busy your Mac is: rings, live charts, and your apps with their icons. Click a ring for its chart. It's made of the kit's [ready-made parts](https://github.com/ZBGC/rexkit/blob/main/docs/parts.md), has [a test](lua/vitals/tests/sorting.txt), and fits a phone. For macOS |
| [Chat](lua/chat/block.lua) | A chat with Claude that looks like an app: bubbles, buttons, and a sound when the answer is there. It can read your files and search the web, and changes nothing. For macOS, with Claude Code |
| [Git panel](lua/git-panel/block.lua) | A GUI for `git status`, in 75 lines. [This guide](https://github.com/ZBGC/rexkit/blob/main/docs/first-gui.md) makes it step by step. Change `FOLDER` in it first |
| [Photo Desk](lua/photos/block.lua) | Pick, rate and caption the photos in a folder. It has pictures, files that you drop in or drag out, and slow work. For macOS |
| [Agents](lua/agents/block.lua) | Every coding agent that is open, with those that need you first. You can look at one, answer it, or go to it. It needs RexKit's runtime |
| [Feed](lua/feed/block.lua) | Follows any program, such as a log or a build. You can filter it, and send a line to another block |
| [Notes](lua/notes/block.lua) | Your Obsidian vault, or a folder of Markdown files. It takes lines from other blocks |

![The Vitals block: rings, two charts, and a list of apps](demo/vitals.webp)

![The Lua Chat block: a question in a blue bubble, and Claude's answer](demo/lua-chat.webp)

![The Git panel block: a branch name, changed files with colored badges, and a Stage all button](demo/git-panel.webp)

To install one, such as Notes, with [the `rexkit` command](https://github.com/ZBGC/rexkit#make-a-block):

```bash
git clone https://github.com/ZBGC/rexkit-examples
cd rexkit-examples/lua/notes && rexkit install && rex block new local.notes.block
```

![The Agents block: an agent asks for permission and moves to the top, and another one gets a reply](demo/agents.gif)

## In Rust

| Block | What it does | Install |
| --- | --- | --- |
| [Chat](chat) | A chat window for Claude Code, Codex and Antigravity, where you allow or deny what Claude wants to do | `cargo install rexkit-chat && rexkit-chat install` |
| [Review](review) | Shows what an agent changed in each turn, with comments and undo | `cargo install rexkit-review && rexkit-review install` |
| [Usage](usage) | Usage bars for Claude Code and Antigravity | `cargo install rexkit-usage && rexkit-usage install` |

After installing one, run `rex config reload`. They need Rex 1.1.0-preview.4 or later, and run on macOS, Linux, and Windows.

![Allowing an edit in the chat block](demo/chat.gif)

![Reviewing an agent's turn, commenting on a line, and undoing it](demo/review.gif)

Review and Chat work together: press `a` on a line in Review, and it waits in Chat's input for your question.

![Commenting on a line in Review, sending it to Chat, and getting an answer](demo/together.gif)

These recordings use a sample agent with a made-up answer. To record them again, run `demo/blocks.sh` with `chat`, `review` or `together`, or `demo/agents.sh`. The one of Player is put together from the pictures that the block draws.

## Made by others

These live in their own repositories.

| Block | What it does | Install |
| --- | --- | --- |
| [Jukebox](https://github.com/jadendc/jukebox) | A Spotify client in a pane: playback, search, your library, lyrics and themes. Needs Spotify Premium and your own Spotify developer app. Written in Rust, and tested on Windows | `cargo install --locked --git https://github.com/jadendc/jukebox && rexkit-jukebox setup` |

## What to look at

| To see how to | Read |
| --- | --- |
| Do slow work without Rex stopping it | `run_in_background` in [`usage/src/main.rs`](usage/src/main.rs) |
| Read the limits of an agent's plan | [`usage/src/report.rs`](usage/src/report.rs) |
| Ask a coding agent, and show its answer as it arrives | [`chat/src/answer.rs`](chat/src/answer.rs) |
| Get what an agent changed in each turn | `Follower` in [`review/src/main.rs`](review/src/main.rs) |
| Send something to another block, and take it there | `ask` in [`review/src/main.rs`](review/src/main.rs), and `on_message` in [`chat/src/main.rs`](chat/src/main.rs) |
| Use a text input, a list, and the mouse | [`chat/src/main.rs`](chat/src/main.rs) |
| Follow the status of an agent in another pane, and write to it | [`review/src/main.rs`](review/src/main.rs) |

## Development

Rebuild a block in a Rex pane whenever you save, or test it in a hidden copy of Rex:

```bash
cargo install rexkit-cli
cd chat
rexkit dev
rexkit check
rexkit try ctrl+o down enter
```

Please read the [AI Usage Policy](AI_POLICY.md) before opening a pull request.
