#!/bin/bash
# Windows scripts are ASCII only. Windows PowerShell 5.1 reads a .ps1 without a BOM as Windows-1252, so a
# non-ASCII character can turn into a quote mark: on 2026-12-10 the em dash in tauri/setup.ps1 (bytes E2 80 94)
# read as "â€”", whose last character (U+201D) closed a string early, and the parse failed with "The string is
# missing the terminator". This fails on any byte above 0x7F in a tracked Windows script. Prints ALL PASS.
set -euo pipefail
cd "$(dirname "$0")"
bad=0
while IFS= read -r f; do
  n=$(LC_ALL=C tr -d '\000-\177' < "$f" | wc -c | tr -d ' ')
  [ "$n" = 0 ] || { echo "$f: $n bytes outside ASCII:"; LC_ALL=C grep -n "$(printf '[\200-\377]')" "$f" | head -5; bad=1; }
done < <(git ls-files '*.ps1' '*.psm1' '*.psd1' '*.bat' '*.cmd')
[ "$bad" = 0 ] && echo "ALL PASS"
exit "$bad"
