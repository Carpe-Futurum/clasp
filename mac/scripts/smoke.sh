#!/bin/bash
# End-to-end smoke test of the app with a throwaway vault: creates a vault, talks to Claude (with
# thinking and a tool call) and a local Ollama model, transcribes speech (a file and a live
# MediaRecorder stream), then reopens a copy of the vault and holds a session through the UI.
# Never touches a real vault: everything lives in a new temporary folder.
#
# Usage: scripts/smoke.sh [ollama-model]
#   CLASP_SMOKE_ENV  a .env with ANTHROPIC_API_KEY (default: the one in your Clasp data folder)
set -euo pipefail
cd "$(dirname "$0")/.."

OLLAMA_MODEL="${1:-ling:8b}"
ENV_FILE="${CLASP_SMOKE_ENV:-$HOME/Library/Application Support/Clasp/.env}"  # only the key file is copied
WORK="$(mktemp -d "${TMPDIR:-/tmp}/clasp-smoke.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
PASSWORD="smoke-$(uuidgen)"

scripts/build-app.sh --debug --out "$WORK" >/dev/null
APP="$WORK/Clasp.app/Contents/MacOS/Clasp"

say -o "$WORK/speech.m4a" --file-format=m4af --data-format=aac "The quick brown fox jumps over the lazy dog. I went for a walk in the garden this morning."
AUDIO="$(base64 -i "$WORK/speech.m4a" | tr -d '\n')"

run() {  # phase data-dir
  sed -e "s|__PHASE__|$1|" -e "s|__PASSWORD__|$PASSWORD|" -e "s|__OLLAMA_MODEL__|$OLLAMA_MODEL|" \
      -e "s|__AUDIO_B64__|$AUDIO|" scripts/smoke.js > "$WORK/smoke-$1.js"
  CLASP_DATA_DIR="$2" CLASP_SMOKE="$WORK/smoke-$1.js" \
    timeout 900 "$APP" | awk '/^SMOKE-LOG /{print > "/dev/stderr"; fflush("/dev/stderr"); next}
      /^SMOKE-RESULT /{sub(/^SMOKE-RESULT /, ""); print; next} /^SMOKE-ERROR /{print}'
}

PRETTY='import json, sys
t = sys.stdin.read().strip()
try:
    d = json.loads(t)
    print(json.dumps(d, indent=2))
    bad = [k for k, v in d.items() if isinstance(v, dict) and not v.get("ok", True)]
    print("FAILED: " + ", ".join(bad) if bad else "all steps passed")
except ValueError:
    print(t or "no result (the app did not finish)")'

mkdir -p "$WORK/data"
[ -f "$ENV_FILE" ] && cp "$ENV_FILE" "$WORK/data/.env" && chmod 600 "$WORK/data/.env"
# Share the app's downloaded speech model (re-creatable, no personal data), so it is fetched only once.
CACHE="$HOME/Library/Caches/nl.carpefuturum.clasp/speech"
mkdir -p "$CACHE"
ln -s "$CACHE" "$WORK/data/speech"

run create "$WORK/data" | python3 -c "$PRETTY"
cp -R "$WORK/data" "$WORK/copy"
run unlock "$WORK/copy" | python3 -c "$PRETTY"
echo "vault files in the copy:"; ls -la "$WORK/copy/vault"
