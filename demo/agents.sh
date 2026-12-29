#!/usr/bin/env bash
# Records demo/agents.gif with VHS (https://github.com/charmbracelet/vhs).
# Needs the rexkit command. Uses a throwaway Rex server and configuration, and made-up agents.
set -euo pipefail
cd "$(dirname "$0")/.."

TMP=$(mktemp -d /tmp/rex-demo.XXXXXX)
unset REX_BLOCK REX_SESSION
export REX_SERVER="unix://$TMP/s" REX_CONFIG="$TMP/config/init.lua"
trap 'rex server stop --autostart=false >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT

mkdir "$TMP/config"
touch "$REX_CONFIG"
rex server run --listen "$REX_SERVER" --state-dir "$TMP/state" --restore=false \
  --config "$REX_CONFIG" >"$TMP/log" 2>&1 &
until rex ls --autostart=false >/dev/null 2>&1; do sleep 0.1; done
(cd lua/agents && rexkit install >/dev/null)

agent() {
  mkdir "$TMP/$1"
  rex new "$1" --cwd "$TMP/$1" -- "$PWD/demo/bin/agent" "$2" "$3" "$4" "$5" </dev/null >/dev/null
}
agent site antigravity done "Added the pricing page" "The pricing page is ready, with a monthly and a yearly plan."
agent api codex working "Running the tests" "Running 48 tests"
agent web claude-code working "Fixing the build" "Read vite.config.ts"
rex new demo </dev/null >/dev/null
rex block new -s demo --label agents local.agents.block >/dev/null
# Rex draws a block once something sends it input.
until rex capture -b agents | grep -q Claude; do rex send-key -b agents f12; sleep 0.3; done
export PATH="$PWD/demo/bin:$PATH"
vhs demo/agents.tape
