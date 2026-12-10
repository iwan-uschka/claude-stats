#!/bin/bash
# Prints the CHANGELOG.md ($1) section of version $2 as HTML for an appcast
# item: "### X" becomes <h3>, entries become <ul><li>, "&", "<" and ">" are
# escaped, and a pair of backticks becomes <code>. A wrapped entry (indented
# continuation line) joins the entry above it. A nested bullet ("  - x")
# becomes a sibling <li>; the list stays flat.
#
# Exit 1 with an error on stderr when the section is missing or has no
# entries (headings alone do not count).
set -euo pipefail

FILE="${1:?usage: changelog_html.sh <CHANGELOG.md> <x.y.z>}"
VERSION="${2:?usage: changelog_html.sh <CHANGELOG.md> <x.y.z>}"

HTML=$(awk -v heading="## [${VERSION}]" '
  function escape(s) {
    gsub(/&/, "\\&amp;", s)
    gsub(/</, "\\&lt;", s)
    gsub(/>/, "\\&gt;", s)
    return s
  }
  function inline(s,    out, a, rest, b) {
    s = escape(s)
    out = ""
    while ((a = index(s, "`")) > 0) {
      rest = substr(s, a + 1)
      b = index(rest, "`")
      if (b == 0) break
      if (b == 1) {            # an empty pair stays literal
        out = out substr(s, 1, a + 1)
        s = substr(rest, 2)
        continue
      }
      out = out substr(s, 1, a - 1) "<code>" substr(rest, 1, b - 1) "</code>"
      s = substr(rest, b + 1)
    }
    return out s
  }
  function flush() {
    if (entry != "") { print "<li>" inline(entry) "</li>"; entry = "" }
  }
  function closeList() {
    flush()
    if (inList) { print "</ul>"; inList = 0 }
  }
  index($0, heading) == 1 { inSection = 1; next }
  inSection && /^## \[/ { exit }
  !inSection { next }
  /^### / {
    closeList()
    print "<h3>" inline(substr($0, 5)) "</h3>"
    next
  }
  /^[[:space:]]*- / {
    flush()
    if (!inList) { print "<ul>"; inList = 1 }
    line = $0
    sub(/^[[:space:]]*- /, "", line)
    entry = line
    next
  }
  /^[[:space:]]+[^[:space:]]/ && entry != "" {
    line = $0
    sub(/^[[:space:]]+/, "", line)
    entry = entry " " line
    next
  }
  /^[[:space:]]*$/ { flush(); next }
  {
    closeList()
    print "<p>" inline($0) "</p>"
  }
  END { closeList() }
' "$FILE")

# Headings alone are no entries. Text is escaped, so "<li>" and "<p>" can only
# be tags the awk program printed.
if [[ "$HTML" != *"<li>"* && "$HTML" != *"<p>"* ]]; then
  echo "error: ${FILE} has no entries under '## [${VERSION}]'" >&2
  exit 1
fi
printf '%s\n' "$HTML"
