# rexkit-review

A [Rex](https://www.superlogical.com/rex) block that shows what a coding agent changed in each turn. Put it beside the agent.

![Reviewing an agent's turn, commenting on a line, and undoing it](https://raw.githubusercontent.com/ZBGC/rexkit-examples/main/demo/review.gif)

```bash
cargo install rexkit-review
rexkit-review install
rex config reload
rex block new dev.rexkit.review.turns
```

It follows any agent that reports its status to Rex, such as Claude Code. If the agent's own folder isn't the Git repository it works in, name the repository:

```bash
rex block new dev.rexkit.review.turns '{"dir":"~/src/app"}'
```

| Key | |
| --- | --- |
| `[` `]` | Previous or next turn |
| `n` `p` | Next or previous file |
| `c` | Comment on the selected line |
| `x` | Delete the comment |
| `a` | Ask [Chat](https://github.com/ZBGC/rexkit-examples/tree/main/chat) about the line. It opens a chat if there is none, and you decide when to send |
| `s` | Send all comments to the agent, as one message |
| `u`, then `y` | Undo the turn. `u` again brings it back |

- A turn is everything that changed in the repository while the agent worked, including changes you made in that time.
- Undo refuses if any of the turn's files changed since. It doesn't touch your branch, commits, or staged changes.
- Comments wait until the agent has finished, so they can't answer a permission prompt by accident.
- The last 50 turns are kept as Git refs under `refs/rexkit/turns`. Ignored files aren't saved.

It needs Git, and Rex 1.1.0-preview.4 or later.
