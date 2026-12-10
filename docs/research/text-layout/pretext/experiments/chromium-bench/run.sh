#!/usr/bin/env bash
# pretext's engine in headless Chromium, measuring with the real canvas and the
# bundled Noto faces: the same rows as libs/text-layout/examples/corpus-bench.d
# run with --font. Usage: PRETEXT=<checkout> ./run.sh   (needs node, chromium, python3)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
# The driver's status is the script's: the browser is stopped and awaited
# before its profile is removed, and a cleanup failure changes nothing.
trap 'status=$?; kill $(jobs -p) 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$work" || true; exit $status' EXIT
mkdir -p "$work/src" "$work/corpora" "$work/fonts"
node "$here/strip.mjs" "$work/src" "$PRETEXT/src" 2>/dev/null
cp "$PRETEXT"/corpora/{en-gatsby-opening,zh-guxiang,ar-risalat-al-ghufran-part-1,hi-eidgah}.txt "$work/corpora/"
cp "$SPARKLES_FONTS_PATH"/{NotoSerif.ttf,NotoSansArabic.ttf,NotoSansDevanagari.ttf,NotoSansCJK-VF.otf.ttc} "$work/fonts/"
cp "$here/bench.html" "$here/../lines-contract.mjs" "$work/"
# A job of this shell, not of a subshell, so the trap stops it.
python3 -m http.server 8765 --bind 127.0.0.1 --directory "$work" >/dev/null 2>&1 &
chromium --headless=new --no-sandbox --disable-gpu --remote-debugging-port=9333 \
    --user-data-dir="$work/profile" about:blank >/dev/null 2>&1 &
sleep 3
node "$here/cdp.mjs" 9333 http://127.0.0.1:8765/bench.html
