#!/bin/sh
# The Web Shell page: clients/fugue-web/index.html is its source; fugue-server and the Mac app
# serve shared/resources/WebTerminalAssets/index.html.gz, made from it here. The page's command
# palette, clients/fugue-web/palette.js, is loaded by the page on first use; it is served from
# shared/resources/WebTerminalAssets/fugue-palette.js.gz, also made here.
#
#   sh scripts/build-web-shell.sh           # regenerate both .gz files after editing a source
#   sh scripts/build-web-shell.sh --check   # exit 1 when either disagrees with its source
#
# The served page leaves out the source's whole-line comments (a line that is only a `//` comment
# inside <script>, or only a `/* … */` comment inside <style>; section markers, `// ── …`, stay
# so tests and readers can find the blocks): about 14 % of the compressed page,
# which phones on slow links load. Nothing else changes, so line breaks and code stay as written.
# The page has no multi-line template literals, so no such line is ever part of a string.
# palette.js is all script: the same `//` rule applies to the whole file. The Rust tests
# `web_terminal::tests::page_gz_matches_its_source` and `palette_gz_matches_its_source`
# (fugue-feishu) apply the same rules and fail when a .gz and its source disagree.
#
# `gzip -n` leaves out the name and time stamp, so the same source always gives the same bytes. For
# a fast loop in a Debug build, FUGUE_DEBUG_WEB_SHELL_PAGE=<path to the source> makes a debug
# fugue-server read the page (comments included) from the file on every request, and palette.js
# from the same folder.
set -eu
repo_dir=$(cd "$(dirname "$0")/.." && pwd)
source_file="$repo_dir/clients/fugue-web/index.html"
gz_file="$repo_dir/shared/resources/WebTerminalAssets/index.html.gz"
palette_source="$repo_dir/clients/fugue-web/palette.js"
palette_gz="$repo_dir/shared/resources/WebTerminalAssets/fugue-palette.js.gz"

served() {
    python3 - "$source_file" <<'PY'
import re, sys
mode = None
out = []
for line in open(sys.argv[1], encoding="utf-8").read().split("\n"):
    text = line.strip()
    if text.startswith("<script"):
        mode = "js"
    elif text.startswith("<style"):
        mode = "css"
    if mode == "js" and text.startswith("//") and not text.startswith("// ──"):
        continue
    if mode == "css" and text.startswith("/*") and text.endswith("*/"):
        continue
    out.append(line)
    if "</script>" in text or "</style>" in text:
        mode = None
sys.stdout.write("\n".join(out))
PY
}

served_palette() {
    python3 - "$palette_source" <<'PY'
import sys
out = []
for line in open(sys.argv[1], encoding="utf-8").read().split("\n"):
    text = line.strip()
    if text.startswith("//") and not text.startswith("// ──"):
        continue
    out.append(line)
sys.stdout.write("\n".join(out))
PY
}

if [ "${1:-}" = --check ]; then
    status=0
    if [ "$(served | shasum)" = "$(gunzip -c "$gz_file" | shasum)" ]; then
        echo "index.html.gz matches clients/fugue-web/index.html"
    else
        echo "index.html.gz differs from clients/fugue-web/index.html: run sh scripts/build-web-shell.sh" >&2
        status=1
    fi
    if [ -f "$palette_gz" ] && [ "$(served_palette | shasum)" = "$(gunzip -c "$palette_gz" | shasum)" ]; then
        echo "fugue-palette.js.gz matches clients/fugue-web/palette.js"
    else
        echo "fugue-palette.js.gz differs from clients/fugue-web/palette.js: run sh scripts/build-web-shell.sh" >&2
        status=1
    fi
    exit $status
fi

served | gzip -n -9 -c > "$gz_file.tmp"
mv "$gz_file.tmp" "$gz_file"
echo "Wrote $(basename "$gz_file") ($(wc -c < "$gz_file" | tr -d ' ') bytes) from clients/fugue-web/index.html"
served_palette | gzip -n -9 -c > "$palette_gz.tmp"
mv "$palette_gz.tmp" "$palette_gz"
echo "Wrote $(basename "$palette_gz") ($(wc -c < "$palette_gz" | tr -d ' ') bytes) from clients/fugue-web/palette.js"
