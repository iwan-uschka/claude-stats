#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Usage: bash make_release.sh <version>
# Example: bash make_release.sh 0.1.0
#
# Checks that it can sign, renames [Unreleased] in CHANGELOG.md to
# [version] - today, commits that and tags it, builds the app, zips it, signs
# the zip with Sparkle's EdDSA key, writes the appcast item, and prints the
# gh release create command and the appcast step to run. A failure after the
# commit undoes the commit, the tag and the stamped CHANGELOG.md.

if [ -z "${1:-}" ]; then
  echo "error: version required — usage: bash make_release.sh 0.1.0"
  exit 1
fi

VERSION="$1"
TAG="v${VERSION}"
ZIPFILE="ClaudeStats-${TAG}.zip"
ITEM_FILE="build/ClaudeStats-${TAG}-appcast-item.xml"
TODAY=$(date +%Y-%m-%d)
REPO_URL="https://github.com/iwan-uschka/claude-stats"
PLIST_BUDDY=/usr/libexec/PlistBuddy
# This app's own keychain entry for Sparkle's private key. Sparkle's default
# entry is shared by every app that names none.
SPARKLE_ACCOUNT="claude-stats"

# shellcheck source=scripts/appcast_lib.sh
source scripts/appcast_lib.sh

# make_app.sh re-derives the version from CHANGELOG.md with a strict x.y.z grep;
# a malformed version here (e.g. "0.1") would stamp the changelog but ship the
# app with the *previous* version in Info.plist.
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: version must be x.y.z (got '${VERSION}')"
  exit 1
fi

# The zip must be built from exactly the tree the release commit will contain.
if [ -n "$(git status --porcelain)" ]; then
  echo "error: working tree is not clean — commit or stash changes before releasing"
  exit 1
fi

# The feed checks below read the local appcast.xml, and appcast_add.sh only
# updates the feed on main, so a release from another branch checks a feed
# the app never reads.
BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
if [ "$BRANCH" != "main" ]; then
  echo "error: a release is cut on main (this checkout is on '${BRANCH:-no branch}'); appcast_add.sh only updates the feed there"
  exit 1
fi

if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
  echo "error: tag ${TAG} already exists"
  exit 1
fi

echo "→ Version: ${VERSION} (tag: ${TAG})"

# Verify [Unreleased] section has content
UNRELEASED=$(awk '/^\#\# \[Unreleased\]/{found=1; next} found && /^\#\# \[/{exit} found && NF{print}' CHANGELOG.md)
if [ -z "$UNRELEASED" ]; then
  echo "error: [Unreleased] section in CHANGELOG.md is empty — add entries before releasing"
  exit 1
fi

# Everything the release needs to sign is checked here, before the first change
# to the repo, so a missing piece undoes nothing and costs no build.

# The public key the app trusts. It is the pair of the private key that signs
# the zip, so the release refuses to run without it.
SPARKLE_KEY_FILE="${CLAUDE_STATS_SPARKLE_KEY_FILE:-Resources/SparklePublicKey.txt}"
SPARKLE_KEY_STATUS=0
SPARKLE_KEY=$(bash scripts/sparkle_public_key.sh "$SPARKLE_KEY_FILE") || SPARKLE_KEY_STATUS=$?
case "$SPARKLE_KEY_STATUS" in
  0) ;;
  2) echo "error: ${SPARKLE_KEY_FILE} is missing or empty — run generate_keys --account ${SPARKLE_ACCOUNT} and commit the public key it prints"; exit 1 ;;
  *) exit 1 ;;
esac

# `if` keeps a missing identity (exit 1) from tripping `set -e`.
if ! bash scripts/signing_identity.sh >/dev/null; then
  echo "error: code-signing identity '${CLAUDE_STATS_SIGN_IDENTITY:-Claude Stats Signing}' not found or expired in the login keychain — a release never signs ad hoc"
  exit 1
fi

# Sparkle's sign_update: an explicit path, the SwiftPM artifact, or PATH.
find_sign_update() {
  local candidate
  if [ -n "${CLAUDE_STATS_SIGN_UPDATE:-}" ]; then
    [ -x "$CLAUDE_STATS_SIGN_UPDATE" ] && printf '%s' "$CLAUDE_STATS_SIGN_UPDATE"
    return
  fi
  candidate=".build/artifacts/sparkle/Sparkle/bin/sign_update"
  if [ -x "$candidate" ]; then
    printf '%s' "$PWD/$candidate"
    return
  fi
  command -v sign_update
}
SIGN_UPDATE=$(find_sign_update) || SIGN_UPDATE=""
if [ -z "$SIGN_UPDATE" ]; then
  echo "error: sign_update not found — run 'swift package resolve' and look in .build/artifacts/sparkle/Sparkle/bin/, or set CLAUDE_STATS_SIGN_UPDATE"
  exit 1
fi

# The build number is the version (make_app.sh writes it), so a feed that
# already has an equal or newer one fails now, not after the GitHub release.
if [ -e appcast.xml ]; then
  if ! NEWEST_BUILD=$(appcast_newest_build appcast.xml); then
    echo "error: appcast.xml is not well-formed or holds a non-numeric build number"
    exit 1
  fi
  if [ -n "$NEWEST_BUILD" ] && [ "$(build_compare "$VERSION" "$NEWEST_BUILD")" != "1" ]; then
    echo "error: ${VERSION} is not higher than the newest item in appcast.xml (${NEWEST_BUILD}); Sparkle never installs a downgrade"
    exit 1
  fi
fi

# The one place that runs sign_update. It reads Sparkle's private key from the
# login keychain by itself: the key is in no argument, no variable and no file
# of ours. To read it from elsewhere later (a password manager through stdin,
# `sign_update --ed-key-file -`), change only this function. Prints
# sign_update's `sparkle:edSignature="…" length="…"` line.
sparkle_sign() {
  "$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" "$1"
}

START_HEAD=$(git rev-parse HEAD)
COMMITTED=0
TAGGED=0
# A failure from here on puts the repo back as it was: the tag and the commit
# go (the tree was clean at the start, so a mixed reset loses nothing) and
# CHANGELOG.md returns to its pre-stamp text.
cp CHANGELOG.md CHANGELOG.md.bak
undo_release() {
  local status=$?
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    if [ "$TAGGED" = "1" ]; then git tag -d "$TAG" >/dev/null 2>&1 || true; fi
    if [ "$COMMITTED" = "1" ]; then
      git reset -q "$START_HEAD" || true
    else
      # A failed commit leaves the stamp staged; drop it from the index.
      git reset -q -- CHANGELOG.md >/dev/null 2>&1 || true
    fi
    if [ -f CHANGELOG.md.bak ]; then
      mv CHANGELOG.md.bak CHANGELOG.md
      echo "→ CHANGELOG.md restored$([ "$COMMITTED" = "1" ] && echo ", release commit and tag removed")"
    fi
    rm -f "${ZIPFILE}" "${ZIPFILE}.sha256" "${ITEM_FILE}"
  else
    rm -f CHANGELOG.md.bak
  fi
  exit "$status"
}
trap undo_release EXIT

# Stamp [Unreleased] → [VERSION] - DATE and prepend a fresh [Unreleased]
awk -v ver="${VERSION}" -v date="${TODAY}" '
  !done && /^## \[Unreleased\]/ {
    print "## [Unreleased]"
    print ""
    print "## [" ver "] - " date
    done=1
    next
  }
  { print }
' CHANGELOG.md > CHANGELOG.md.tmp && mv CHANGELOG.md.tmp CHANGELOG.md

echo "→ CHANGELOG.md updated"

# The release commit exists before the build because the appcast item takes
# its publication date from it.
git add CHANGELOG.md
git commit -q -m "Release ${VERSION}"
COMMITTED=1
git tag "${TAG}"
TAGGED=1
echo "→ Committed and tagged ${TAG}"

# Build app bundle — pass the version explicitly so it can't drift from the tag.
# A release must carry the stable signing identity, or Sparkle updates lose it,
# so a missing certificate fails the release instead of signing ad hoc.
CLAUDE_STATS_REQUIRE_IDENTITY=1 bash make_app.sh "${VERSION}"

if [ ! -d ClaudeStats.app ]; then
  echo "error: ClaudeStats.app not found — did make_app.sh fail?"
  exit 1
fi

# What Sparkle sees in the installed app, read from the built bundle.
APP_PLIST="ClaudeStats.app/Contents/Info.plist"
BUILD=$("$PLIST_BUDDY" -c "Print :CFBundleVersion" "$APP_PLIST")
SHORT_VERSION=$("$PLIST_BUDDY" -c "Print :CFBundleShortVersionString" "$APP_PLIST")
APP_KEY=$("$PLIST_BUDDY" -c "Print :SUPublicEDKey" "$APP_PLIST" 2>/dev/null || true)
MIN_SYSTEM=$("$PLIST_BUDDY" -c "Print :LSMinimumSystemVersion" "$APP_PLIST" 2>/dev/null || true)

if ! build_is_numeric "$BUILD"; then
  echo "error: CFBundleVersion '${BUILD}' is not numeric — Sparkle cannot order it (expected dot-separated whole numbers)"
  exit 1
fi
if [ "$SHORT_VERSION" != "$VERSION" ]; then
  echo "error: the built app says version ${SHORT_VERSION}, not ${VERSION}"
  exit 1
fi
# The feed offers the update only to Macs the built binary runs on.
if ! build_is_numeric "$MIN_SYSTEM"; then
  echo "error: the built app's LSMinimumSystemVersion ('${MIN_SYSTEM}') is missing or not a version"
  exit 1
fi
if [ -e appcast.xml ]; then
  NEWEST_BUILD=$(appcast_newest_build appcast.xml)
  if [ -n "$NEWEST_BUILD" ] && [ "$(build_compare "$BUILD" "$NEWEST_BUILD")" != "1" ]; then
    echo "error: build ${BUILD} is not higher than the newest item in appcast.xml (${NEWEST_BUILD}); Sparkle never installs a downgrade"
    exit 1
  fi
fi
# An app with another key (or none) would refuse the update this zip carries.
if [ "$APP_KEY" != "$SPARKLE_KEY" ]; then
  echo "error: the built app's SUPublicEDKey ('${APP_KEY}') is not the key in ${SPARKLE_KEY_FILE}"
  exit 1
fi

echo "→ Zipping ClaudeStats.app → ${ZIPFILE}..."
rm -f "${ZIPFILE}" "${ZIPFILE}.sha256"
zip -r --symlinks "${ZIPFILE}" ClaudeStats.app

# The app is self-signed and un-notarized, so a published checksum is the only
# integrity signal users have for the first, manual download.
shasum -a 256 "${ZIPFILE}" > "${ZIPFILE}.sha256"

echo "→ Signing ${ZIPFILE} for Sparkle..."
if ! SIGN_OUTPUT=$(sparkle_sign "${ZIPFILE}"); then
  echo "error: sign_update failed on ${ZIPFILE}"
  exit 1
fi
SIGNATURE=$(printf '%s\n' "$SIGN_OUTPUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' | head -1)
# 64 bytes of base64: 86 characters and "==".
if ! [[ "$SIGNATURE" =~ ^[A-Za-z0-9+/]{86}==$ ]]; then
  echo "error: sign_update did not return an 88-character base64 signature (got ${#SIGNATURE} characters)"
  exit 1
fi
# Against the committed public key, as the app will check it. `sign_update
# --verify` would only check against the private key's own pair.
if ! swift scripts/verify_sparkle_signature.swift "$SPARKLE_KEY" "$SIGNATURE" "${ZIPFILE}"; then
  echo "error: the signature of ${ZIPFILE} does not verify against ${SPARKLE_KEY_FILE}"
  exit 1
fi
echo "→ Signature verifies against ${SPARKLE_KEY_FILE}"

LENGTH=$(stat -f%z "${ZIPFILE}")
PUB_DATE=$(git log -1 --format=%cD "${TAG}")
DESCRIPTION=$(bash scripts/changelog_html.sh CHANGELOG.md "${VERSION}")

mkdir -p build
cat > "${ITEM_FILE}" << XML
    <item>
      <title>Version ${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <sparkle:version>${BUILD}</sparkle:version>
      <sparkle:shortVersionString>${SHORT_VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>${MIN_SYSTEM}</sparkle:minimumSystemVersion>
      <description><![CDATA[
${DESCRIPTION}
      ]]></description>
      <enclosure url="${REPO_URL}/releases/download/${TAG}/${ZIPFILE}" length="${LENGTH}" type="application/octet-stream" sparkle:edSignature="${SIGNATURE}"/>
    </item>
XML

if ! appcast_item_well_formed "${ITEM_FILE}"; then
  echo "error: ${ITEM_FILE} is not well-formed XML"
  exit 1
fi
echo "→ Wrote ${ITEM_FILE}"

echo ""
echo "✓ ${ZIPFILE} is ready ($(du -sh "${ZIPFILE}" | cut -f1))"
echo "  SHA-256: $(cut -d' ' -f1 "${ZIPFILE}.sha256")"
echo ""
echo "Next steps:"
echo ""
echo "  1. Push the release commit and its tag:"
echo ""
echo "     git push && git push origin ${TAG}"
echo ""
echo "  2. Create the GitHub release:"
echo ""
echo "     gh release create ${TAG} ${ZIPFILE} ${ZIPFILE}.sha256 \\"
echo "       --title \"ClaudeStats ${VERSION}\" \\"
echo "       --notes-file <(awk \"/^\#\# \[${VERSION}\]/{found=1; next} found && /^\#\# \[/{exit} found{print}\" CHANGELOG.md)"
echo ""
echo "  3. Once the release page serves the zip, add it to the feed on main:"
echo ""
echo "     bash scripts/appcast_add.sh ${TAG}"
echo ""
echo "     It prints the git commit and git push for appcast.xml; installed copies"
echo "     see this release only after that commit is pushed."
echo ""
echo "  Note for users: the app is self-signed, not notarized — on macOS 15+ they must allow it under"
echo "  System Settings → Privacy & Security after the first blocked launch attempt."
