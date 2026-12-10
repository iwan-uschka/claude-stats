#!/bin/bash
# Feed and build-number helpers shared by make_release.sh and appcast_add.sh.
# Source it; it runs nothing by itself.
#
# A build number is what Sparkle compares: dot-separated whole numbers
# ("0.9.19"). A missing component counts as 0, so "1.0" equals "1.0.0".

# The namespace the sparkle: prefix binds to in the feed and its items.
SPARKLE_NS="http://www.andymatuschak.org/xml-namespaces/sparkle"

# 0 when the appcast item file $1 is well-formed XML. The item sits in a
# channel of its own so the sparkle prefix is bound. xmllint's errors go to
# stderr.
appcast_item_well_formed() {
  {
    printf '%s\n' "<rss version=\"2.0\" xmlns:sparkle=\"${SPARKLE_NS}\"><channel>"
    cat "$1"
    printf '%s\n' '</channel></rss>'
  } | xmllint --noout -
}

# 0 when $1 is a build number Sparkle can order.
build_is_numeric() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]
}

# Prints -1, 0 or 1 for $1 lower than, equal to or higher than $2.
# Both must pass build_is_numeric.
build_compare() {
  local IFS=.
  local -a left right
  read -r -a left <<< "$1"
  read -r -a right <<< "$2"
  local count=${#left[@]} i x y
  if [ "${#right[@]}" -gt "$count" ]; then count=${#right[@]}; fi
  for ((i = 0; i < count; i++)); do
    # Compared as digit strings, not bash integers, so a component of any
    # length works: strip leading zeros, then longer is greater, else lexical.
    x=${left[i]:-0};  x=${x#"${x%%[!0]*}"};  x=${x:-0}
    y=${right[i]:-0}; y=${y#"${y%%[!0]*}"};  y=${y:-0}
    if [ "${#x}" -ne "${#y}" ]; then
      if [ "${#x}" -gt "${#y}" ]; then echo 1; else echo -1; fi
      return
    fi
    if [[ "$x" > "$y" ]]; then echo 1; return; fi
    if [[ "$x" < "$y" ]]; then echo -1; return; fi
  done
  echo 0
}

# Prints the sparkle:version element of every item in the feed $1, one line
# per item, trimmed but otherwise as written, so "1 2" stays one (non-numeric)
# line. Returns 1 when the file is not well-formed XML, and 2 when an item has
# no sparkle:version element or an empty one (the enclosure-attribute form
# included), since such an item would hide from the downgrade checks.
appcast_builds() {
  xmllint --noout "$1" >/dev/null 2>&1 || return 1
  local count i value
  count=$(xmllint --xpath 'count(//*[local-name()="item"])' "$1" 2>/dev/null) || return 1
  for ((i = 1; i <= count; i++)); do
    value=$(xmllint --xpath "string((//*[local-name()=\"item\"])[$i]/*[local-name()=\"version\"])" "$1" 2>/dev/null) || return 1
    value=$(printf '%s' "$value" | tr '\n' ' ' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [ -n "$value" ] || return 2
    printf '%s\n' "$value"
  done
}

# Prints the highest build number in the feed $1, nothing for an empty feed.
# Fails when the feed is malformed, or an item has no build or one that is not
# numeric.
appcast_newest_build() {
  local builds build newest=""
  builds=$(appcast_builds "$1") || return 1
  while IFS= read -r build; do
    [ -n "$build" ] || continue
    build_is_numeric "$build" || return 1
    if [ -z "$newest" ] || [ "$(build_compare "$build" "$newest")" = "1" ]; then
      newest="$build"
    fi
  done <<< "$builds"
  printf '%s' "$newest"
}
