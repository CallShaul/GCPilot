#!/bin/bash
# The README shows every screenshot (Shaul, 2026-12-10: "i did not tell you to remove screen shots!
# i told you to shrink the text only !"). This fails when a tracked picture in docs/screenshots is not
# in README.md, or when a tracked .md file links a screenshots picture that does not exist (a redrawn
# picture gets a new file name, so an old link shows nothing). Prints ALL PASS.
set -euo pipefail
cd "$(dirname "$0")"
bad=0
while IFS= read -r f; do
  grep -qF "$f" README.md || { echo "README.md does not show $f"; bad=1; }
done < <(git ls-files docs/screenshots)
while IFS= read -r md; do
  while IFS= read -r ref; do
    [ -f "$(dirname "$md")/$ref" ] || { echo "$md: no such picture: $ref"; bad=1; }
  done < <(grep -o -E '[^"( ]*screenshots/[^") ]+\.png' "$md" || true)
done < <(git ls-files '*.md')
[ "$bad" = 0 ] && echo "ALL PASS"
exit "$bad"
