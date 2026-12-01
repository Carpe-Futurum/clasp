#!/bin/sh
# Remakes docs/chat.png and docs/notes.png from a made-up demo session (docs/demo.js):
# a copy of index.html that skips the lock screen and talks to nothing. Needs Google Chrome.
set -e
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
sed -e 's#</body>#<script src="demo.js"></script></body>#' -e "s#script-src 'unsafe-inline';#script-src 'unsafe-inline' 'self' file:;#" index.html > "$tmp/demo.html"
cp docs/demo.js "$tmp/"
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
for shot in "chat:theme=dark" "notes:theme=dark&notes=1"; do
  "$chrome" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files --force-device-scale-factor=2 \
    --window-size=1280,838 --virtual-time-budget=3000 --screenshot="$PWD/docs/${shot%%:*}.png" "file://$tmp/demo.html?${shot#*:}" 2>/dev/null
done
rm -r "$tmp"
