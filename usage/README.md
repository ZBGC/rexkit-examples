# rexkit-usage

A [Rex](https://www.superlogical.com/rex) block with usage bars for Claude Code and Antigravity.

```bash
cargo install rexkit-usage
rexkit-usage install
rex config reload
rex block new dev.rexkit.usage
```

It asks `claude -p /usage` and `agy usage --json` every 5 minutes. Neither one uses tokens. Press `r` or click to refresh now. It needs Rex 1.1.0-preview.4 or later.
