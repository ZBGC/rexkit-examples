#!/usr/bin/env bash
# Records demo/chat.gif, review.gif or together.gif with VHS: demo/blocks.sh chat|review|together
# Uses a throwaway Rex server and home directory, and a sample agent with a made-up answer.
set -euo pipefail
cd "$(dirname "$0")/.."
BLOCK=$1

BLOCKS=$BLOCK
[[ $BLOCK == together ]] && BLOCKS="review chat"
for name in $BLOCKS; do cargo build -q -p "rexkit-$name"; done
TMP=$(mktemp -d /tmp/rex-demo.XXXXXX)
trap 'kill "${SERVER:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT
unset REX_BLOCK REX_SESSION
export REX_SERVER="unix://$TMP/s" REXKIT_CHAT_DIR="$TMP/chats"
export PATH="$PWD/demo/sample:$PWD/demo/bin:$PATH"
REPO="$TMP/api"
mkdir -p "$REPO/src"
git -C "$REPO" init -q
cat >"$REPO/src/limiter.rs" <<'RS'
pub fn allow(&self) -> bool {
    let count = self.count.load(SeqCst);
    self.count.store(count + 1, SeqCst);
    count < self.limit
}
RS

for name in $BLOCKS; do "target/debug/rexkit-$name" install "$TMP" >/dev/null; done
HOME="$TMP" rex server run --listen "$REX_SERVER" --state-dir "$TMP/state" --restore=false \
  --config "$TMP/init.lua" >"$TMP/log" 2>&1 &
SERVER=$!
for name in $BLOCKS; do
  until rex block types --json 2>/dev/null | grep -q "rexkit.$name"; do sleep 0.1; done
done

if [[ $BLOCK == chat ]]; then
  for title in "Explain the build script" "Name ideas for the CLI"; do
    id=$((${id:-1700000000000} + 1))
    mkdir -p "$REXKIT_CHAT_DIR/$id"
    printf '{"agent":"Claude","access":"Read","dir":"%s","session":null,"messages":[{"user":true,"text":"%s"}]}' \
      "$REPO" "$title" >"$REXKIT_CHAT_DIR/$id/chat.json"
  done
  rex new demo </dev/null >/dev/null
  rex block new --label chat dev.rexkit.chat.window "{\"dir\":\"$REPO\"}" >/dev/null
else
  export REVIEW_SESSION=demo
  rex new demo --shell=none --cwd "$REPO" -- "$PWD/demo/sample/agent" </dev/null >/dev/null
  rex block new --label review dev.rexkit.review.turns >/dev/null
  if [[ $BLOCK == together ]]; then
    rex block new --label chat dev.rexkit.chat.window "{\"dir\":\"$REPO\"}" >/dev/null
  fi
fi
vhs "demo/$BLOCK.tape"
