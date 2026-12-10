#!/bin/bash
# Build-number helpers shared by make_release.sh and appcast_add.sh. Source it;
# it runs nothing by itself.
#
# A build number is what Sparkle compares: dot-separated whole numbers
# ("0.9.19"). A missing component counts as 0, so "1.0" equals "1.0.0".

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
    x=$((10#${left[i]:-0}))
    y=$((10#${right[i]:-0}))
    if [ "$x" -gt "$y" ]; then echo 1; return; fi
    if [ "$x" -lt "$y" ]; then echo -1; return; fi
  done
  echo 0
}

# Prints the sparkle:version of every item in the feed $1, one per line.
# Fails when the file is not well-formed XML.
appcast_builds() {
  xmllint --noout "$1" >/dev/null 2>&1 || return 1
  local found status=0
  # Exit 10 is "no node matched": a feed without items.
  found=$(xmllint --xpath '//*[local-name()="item"]/*[local-name()="version"]' "$1" 2>/dev/null) || status=$?
  if [ "$status" -ne 0 ] && [ "$status" -ne 10 ]; then return 1; fi
  printf '%s' "$found" | sed -e 's/<[^>]*>/ /g' | tr -s ' \n' '\n\n' | grep -v '^$' || true
}

# Prints the highest build number in the feed $1, nothing for an empty feed.
# Fails when the feed is malformed or an item holds a build that is not numeric.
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
