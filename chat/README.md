# rexkit-chat

A [Rex](https://www.superlogical.com/rex) block for chatting with Claude Code, Codex, or Antigravity. When Claude wants to edit a file or run a command, you see exactly what, and allow or deny it.

![Allowing an edit in the chat block](https://raw.githubusercontent.com/ZBGC/rexkit-examples/main/demo/chat.gif)

```bash
cargo install rexkit-chat
rexkit-chat install
rex config reload
rex block new dev.rexkit.chat.window '{"dir":"~/src/app"}'
```

`dir` is the folder new chats work in. Without it, that is your home folder.

| Key | |
| --- | --- |
| `enter` | Send. `shift+enter` adds a line |
| `esc` | Stop the answer |
| `ctrl+n` | New chat |
| `ctrl+o` | Choose the model. You can also click its name below the input |
| `ctrl+y` `ctrl+x` | Allow or deny what Claude asks. You can also click the buttons |
| `ctrl+r` | Switch what the agent may do: read only, ask first, or edit files |
| `ctrl+t` | Switch a new chat to the next agent that you have installed |
| `ctrl+s` | Show or hide what the agent did. You can also click "Worked for" |
| `ctrl+f` | Search all chats |
| `ctrl+g` | Put what is selected in another block in the input, such as a line of a [Feed](https://github.com/ZBGC/rexkit/tree/main/blocks/feed) |
| `ctrl+up` `ctrl+down` | Previous or next chat |
| `pageup` `pagedown` | Scroll |

Another block can put a line of code in the input, as [Review](https://github.com/ZBGC/rexkit-examples/tree/main/review) does with `a`. Nothing is sent until you press `enter`.

The list of chats shows in panes at least 76 columns wide.

- It runs your own `claude`, `codex` or `agy` command, with your sign-in, and each message counts toward your plan's limits.
- The models are the ones your agent offers. New chats start with the agent and model you chose last.
- A chat starts with read-only access.
- With "Asks first", Claude asks before it edits a file or runs a command, unless your own Claude Code settings already allow it. With "Can edit files", it still asks before it runs a command. `enter` never allows anything, and other blocks can't either.
- Codex and Antigravity can't ask here, so they only read or edit files, and Codex runs commands in its own sandbox.
- Chats, with the start of what each command printed, are kept in `~/.local/share/rexkit-chat`, or `%LOCALAPPDATA%\rexkit-chat` on Windows. They stay on your machine, apart from what the agent sends to its own service.

It needs Rex 1.1.0-preview.4 or later.
