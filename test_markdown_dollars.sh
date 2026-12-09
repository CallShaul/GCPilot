#!/bin/bash
# GitHub shows the text between two $ on one line as a math formula, even when they are written \$
# or &#36; (the README's "$/hr ... $" did so until 2026-12-09). In prose, write a $ as <span>$</span>
# or put it in a code span. This fails on any line of a tracked .md file with a bare $ followed by a
# non-space and, later on the line, a bare $ not followed by a letter or digit: GitHub's own render
# made a formula of "$5 and 87$" and "$/hr b $", and none of "$/hr b $86" or "$/hr b $x".
# Prints ALL PASS.
set -euo pipefail
cd "$(dirname "$0")"
git ls-files -z '*.md' | xargs -0 awk '
  FNR == 1 { fence = 0; code = 0 }
  /^[ \t]*(```|~~~)/ { fence = !fence; code = 0; next }
  fence { next }
  /^[ \t]*$/ { code = 0; next }                                 # a code span ends with its paragraph
  {
    n = split($0, part, "`"); s = ""                              # keep only the text outside code spans,
    for (k = 1; k <= n; k++) { if (!code) s = s part[k]; if (k < n) code = !code }   # which can span lines
    gsub(/<span>\$<\/span>/, "", s); gsub(/&#36;/, "$", s)
    while ((i = index(s, "$")) > 0) {
      s = substr(s, i + 1)
      if (s == "" || substr(s, 1, 1) ~ /[ \t]/) continue          # no formula starts at "$ "
      rest = s
      while ((j = index(rest, "$")) > 0) {
        if (substr(rest, j + 1, 1) !~ /[A-Za-z0-9]/) {
          printf "%s:%d: GitHub shows the text between two $ here as a formula: write <span>$</span>\n", FILENAME, FNR
          bad = 1; s = ""; break
        }
        rest = substr(rest, j + 1)
      }
    }
  }
  END { if (bad) exit 1; print "ALL PASS" }
'
