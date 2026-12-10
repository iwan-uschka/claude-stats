#!/bin/bash
# Adds the item make_release.sh wrote for release $1 (vX.Y.Z) to appcast.xml,
# first in the channel, the feed the installed app reads. Run it after the
# GitHub release exists and the download link works.
#
# Refuses, and changes nothing, when
#   - the checkout is not on main,
#   - appcast.xml or the item is not well-formed XML,
#   - the item's version does not match the tag,
#   - the item's build number is not numeric, or a feed item has no
#     sparkle:version element, an empty one or a non-numeric one,
#   - an item of the same build with other content is already in the feed,
#   - the build number is not higher than the newest item (Sparkle never
#     installs a downgrade),
#   - the feed has no line where the item can go (an <item> or </channel>
#     starting a line).
# The same item again changes nothing and exits 0.
#
# It writes a temporary file next to appcast.xml, validates it, moves it over
# appcast.xml, and prints the git commands to run. It commits and pushes
# nothing. A missing appcast.xml starts from an empty channel.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:-}"
if ! [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: version tag required, as vX.Y.Z — usage: bash scripts/appcast_add.sh v0.1.0" >&2
  exit 1
fi
VERSION="${TAG#v}"
APPCAST="appcast.xml"
ITEM="build/ClaudeStats-${TAG}-appcast-item.xml"

# shellcheck source=appcast_lib.sh
source scripts/appcast_lib.sh

# The text of a feed with no items. A test keeps it equal to the committed
# appcast.xml without its items.
EMPTY_APPCAST="<?xml version=\"1.0\" encoding=\"utf-8\"?>
<rss version=\"2.0\" xmlns:sparkle=\"${SPARKLE_NS}\">
  <channel>
    <title>Claude Stats</title>
  </channel>
</rss>"

BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
if [ "$BRANCH" != "main" ]; then
  echo "error: appcast.xml is only updated on main (this checkout is on '${BRANCH:-no branch}')" >&2
  exit 1
fi

if [ ! -f "$ITEM" ]; then
  echo "error: ${ITEM} not found — make_release.sh ${VERSION} writes it" >&2
  exit 1
fi

if [ -e "$APPCAST" ]; then
  if ! xmllint --noout "$APPCAST" 2>/dev/null; then
    echo "error: ${APPCAST} is not well-formed XML; fix it before adding an item" >&2
    exit 1
  fi
fi

if ! appcast_item_well_formed "$ITEM" 2>/dev/null; then
  echo "error: ${ITEM} is not well-formed XML" >&2
  exit 1
fi

tag_value() {
  sed -n "s|^.*<$1>\([^<]*\)</$1>.*\$|\1|p" "$ITEM" | head -1
}
BUILD=$(tag_value "sparkle:version")
SHORT=$(tag_value "sparkle:shortVersionString")
if [ "$SHORT" != "$VERSION" ]; then
  echo "error: ${ITEM} is for version '${SHORT}', not ${VERSION}" >&2
  exit 1
fi
if ! build_is_numeric "$BUILD"; then
  echo "error: build number '${BUILD}' in ${ITEM} is not numeric (expected dot-separated whole numbers, like 0.9.19)" >&2
  exit 1
fi

CURRENT=""
if [ -e "$APPCAST" ]; then
  BUILDS_STATUS=0
  BUILDS=$(appcast_builds "$APPCAST") || BUILDS_STATUS=$?
  if [ "$BUILDS_STATUS" -eq 2 ]; then
    echo "error: ${APPCAST} holds an item without a sparkle:version build number" >&2
    exit 1
  elif [ "$BUILDS_STATUS" -ne 0 ]; then
    echo "error: ${APPCAST} is not well-formed XML; fix it before adding an item" >&2
    exit 1
  fi
  NEWEST=""
  while IFS= read -r existing; do
    [ -n "$existing" ] || continue
    if ! build_is_numeric "$existing"; then
      echo "error: ${APPCAST} holds the non-numeric build number '${existing}'" >&2
      exit 1
    fi
    if [ "$(build_compare "$existing" "$BUILD")" = "0" ]; then SAME_BUILD=1; fi
    if [ -z "$NEWEST" ] || [ "$(build_compare "$existing" "$NEWEST")" = "1" ]; then NEWEST="$existing"; fi
  done <<< "$BUILDS"
  CURRENT=$(cat "$APPCAST")

  if [ "${SAME_BUILD:-0}" = "1" ]; then
    if [[ "$CURRENT" == *"$(cat "$ITEM")"* ]]; then
      echo "✓ ${APPCAST} already lists ${VERSION}; nothing to do"
      exit 0
    fi
    echo "error: ${APPCAST} already has an item for build ${BUILD} that differs from ${ITEM}; remove it by hand if it is wrong" >&2
    exit 1
  fi
  if [ -n "$NEWEST" ] && [ "$(build_compare "$BUILD" "$NEWEST")" != "1" ]; then
    echo "error: build ${BUILD} is not higher than the newest item in ${APPCAST} (${NEWEST}); Sparkle never installs a downgrade" >&2
    exit 1
  fi
else
  CURRENT="$EMPTY_APPCAST"
fi

TMP=$(mktemp "${APPCAST}.XXXXXX")
trap 'rm -f "$TMP"' EXIT

# Before the first item, or before the end of an empty channel.
printf '%s\n' "$CURRENT" | awk -v item_file="$ITEM" '
  function emit(    line) {
    while ((getline line < item_file) > 0) print line
    close(item_file)
    done = 1
  }
  !done && /^[[:space:]]*<item>/ { emit() }
  !done && /^[[:space:]]*<\/channel>/ { emit() }
  { print }
' > "$TMP"

if ! xmllint --noout "$TMP" 2>/dev/null; then
  echo "error: the new ${APPCAST} would not be well-formed XML; left ${APPCAST} unchanged" >&2
  exit 1
fi
# The awk step only matches an <item> or </channel> at the start of a line; a
# feed laid out otherwise (or a commented-out <item>) gets no item at all.
NEW_BUILDS=$(appcast_builds "$TMP" || true)
if ! grep -qxF "$BUILD" <<< "$NEW_BUILDS"; then
  echo "error: could not find where to insert the item in ${APPCAST}; left it unchanged" >&2
  exit 1
fi
chmod 644 "$TMP"
mv "$TMP" "$APPCAST"

echo "✓ ${APPCAST} now lists ${VERSION} first"
echo ""
echo "Next steps (not run for you):"
echo ""
echo "  git add ${APPCAST} && git commit -m 'Appcast: ${VERSION}'"
echo "  git push"
