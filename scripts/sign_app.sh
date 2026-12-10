#!/bin/bash
# Signs ClaudeStats.app ($1) with the identity from signing_identity.sh, the
# embedded Sparkle framework's parts first and the app last, then verifies it.
#
# No identity: signs ad hoc and warns, unless CLAUDE_STATS_REQUIRE_IDENTITY=1,
# which stops with an error before anything is signed.
#
# Signs WITHOUT the hardened runtime: no `-o runtime`, no entitlements.
set -euo pipefail

APP="${1:?usage: sign_app.sh <ClaudeStats.app>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
FRAMEWORK="${APP}/Contents/Frameworks/Sparkle.framework"

if [ ! -d "$FRAMEWORK" ]; then
  echo "error: ${FRAMEWORK} missing; the app would not launch without Sparkle"
  exit 1
fi

# `if` keeps a missing identity (exit 1) from tripping `set -e`.
if IDENTITY=$(bash "$HERE/signing_identity.sh"); then
  echo "→ Signing with '${CLAUDE_STATS_SIGN_IDENTITY:-Claude Stats Signing}' (${IDENTITY})..."
else
  if [ "${CLAUDE_STATS_REQUIRE_IDENTITY:-}" = "1" ]; then
    echo "error: code-signing identity '${CLAUDE_STATS_SIGN_IDENTITY:-Claude Stats Signing}' not found or expired in the login keychain, and CLAUDE_STATS_REQUIRE_IDENTITY=1"
    exit 1
  fi
  echo "warning: code-signing identity '${CLAUDE_STATS_SIGN_IDENTITY:-Claude Stats Signing}' not found or expired; signing ad hoc. This build has no stable identity, so macOS treats it as a new app."
  IDENTITY="-"
fi

# Versions/Current is a symlink; resolve it so the parts are signed in place.
VERSION_DIR="$(cd -P "${FRAMEWORK}/Versions/Current" && pwd)"

sign() {
  codesign --force --sign "$IDENTITY" "$1"
}

# Inside out: a container's signature seals the signatures of what it holds.
sign "${VERSION_DIR}/XPCServices/Installer.xpc"
sign "${VERSION_DIR}/XPCServices/Downloader.xpc"
sign "${VERSION_DIR}/Autoupdate"
sign "${VERSION_DIR}/Updater.app"
sign "$FRAMEWORK"
sign "$APP"

codesign --verify --deep --strict "$APP"
