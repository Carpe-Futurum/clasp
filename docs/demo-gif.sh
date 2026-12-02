#!/bin/sh
# Remakes docs/demo.gif from the made-up demo session (docs/demo.js): Clasp looks something up in an
# earlier session, answers, and the person replies. Needs Google Chrome and ffmpeg.
set -e
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
sed -e 's#</body>#<script src="demo.js"></script></body>#' -e "s#script-src \('[^']*'\);#script-src \1 'self' file:;#" index.html > "$tmp/demo.html"
cp docs/demo.js "$tmp/"
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
run() { "$chrome" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files --window-size=1280,838 --virtual-time-budget=3000 "$@" 2>/dev/null; }
title=$(run --dump-dom "file://$tmp/demo.html?theme=dark&step=0" | sed -n 's#.*<title>\(steps=[^<]*\)</title>.*#\1#p')
steps=${title#steps=}; steps=${steps%%;*}
ms=${title#*ms=}
: > "$tmp/list.txt"
i=0
for d in $(echo "$ms" | tr ',' ' '); do
  f=$(printf '%s/f%03d.png' "$tmp" "$i")
  run --force-device-scale-factor=1 --screenshot="$f" "file://$tmp/demo.html?theme=dark&step=$i"
  printf "file '%s'\nduration %s\n" "$f" "${d}ms" >> "$tmp/list.txt"
  i=$((i + 1))
done
printf "file '%s'\n" "$f" >> "$tmp/list.txt"  # the concat demuxer drops the last duration otherwise
[ "$i" -eq "$steps" ] || { echo "made $i frames, expected $steps" >&2; exit 1; }
ffmpeg -loglevel error -y -f concat -safe 0 -i "$tmp/list.txt" \
  -vf "fps=12,scale=960:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=96:stats_mode=diff[p];[b][p]paletteuse=dither=none:diff_mode=rectangle" \
  -loop 0 docs/demo.gif
rm -r "$tmp"
echo "docs/demo.gif: $steps frames, $(du -h docs/demo.gif | cut -f1)"
