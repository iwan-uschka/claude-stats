#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# BSD mktemp only substitutes trailing X's, so make a temp dir and place the .plist inside it.
PARTIAL_DIR=$(mktemp -d /tmp/claude_stats_partial.XXXXXX)
PARTIAL_PLIST="$PARTIAL_DIR/partial.plist"
trap 'rm -rf "$PARTIAL_DIR"' EXIT

# Version comes from make_release.sh as $1; standalone runs derive it from the
# latest release heading in CHANGELOG.md.
VERSION="${1:-$(grep -oE '\[[0-9]+\.[0-9]+\.[0-9]+\]' CHANGELOG.md | head -1 | tr -d '[]' || true)}"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: invalid or missing version '${VERSION}' — pass x.y.z as \$1 or release it in CHANGELOG.md"
  exit 1
fi
echo "→ Version: ${VERSION}"

# Sparkle's EdDSA public key. The key file arrives with the release signing
# setup; until then the app still checks for updates but can install nothing,
# because Sparkle refuses an update it cannot verify. The shared script owns
# the validity rule: exit 2 is "no key", exit 1 is a bad, unreadable or
# non-file key path.
# It runs before the build, so a bad key stops the script before the slow steps.
SPARKLE_KEY_FILE="${CLAUDE_STATS_SPARKLE_KEY_FILE:-Resources/SparklePublicKey.txt}"
SPARKLE_KEY_STATUS=0
SPARKLE_KEY=$(bash scripts/sparkle_public_key.sh "$SPARKLE_KEY_FILE") || SPARKLE_KEY_STATUS=$?
SPARKLE_KEY_PLIST=""
case "$SPARKLE_KEY_STATUS" in
  0) SPARKLE_KEY_PLIST="  <key>SUPublicEDKey</key><string>${SPARKLE_KEY}</string>" ;;
  2) echo "warning: ${SPARKLE_KEY_FILE} is missing or empty — SUPublicEDKey left out; the app checks for updates but installs nothing" ;;
  *) exit 1 ;;
esac

echo "→ Building release binary..."
swift build -c release

echo "→ Assembling ClaudeStats.app..."
rm -rf ClaudeStats.app
mkdir -p ClaudeStats.app/Contents/MacOS
mkdir -p ClaudeStats.app/Contents/Resources

cp .build/release/ClaudeStats ClaudeStats.app/Contents/MacOS/ClaudeStats

# Sparkle ships as a framework next to the release binary. `ditto` keeps the
# framework's internal symlinks (Versions/Current and friends); `cp -R` would
# turn them into copies and break the code signature.
SPARKLE_FRAMEWORK=".build/release/Sparkle.framework"
if [ ! -d "$SPARKLE_FRAMEWORK" ]; then
  echo "error: $SPARKLE_FRAMEWORK missing — the app would not launch without Sparkle"
  exit 1
fi
echo "→ Embedding Sparkle.framework..."
mkdir -p ClaudeStats.app/Contents/Frameworks
ditto "$SPARKLE_FRAMEWORK" ClaudeStats.app/Contents/Frameworks/Sparkle.framework

# SwiftPM links against the framework in .build; the packaged app finds it in
# Contents/Frameworks. install_name_tool refuses an rpath the binary already
# has, so add it only when the build did not. otool's output goes to a variable
# first: under pipefail, `grep -q` quitting early could SIGPIPE otool and make
# the pipeline fail even on a match.
FRAMEWORK_RPATH="@executable_path/../Frameworks"
RPATHS=$(otool -l ClaudeStats.app/Contents/MacOS/ClaudeStats)
if ! grep -qF "path ${FRAMEWORK_RPATH} " <<< "$RPATHS"; then
  install_name_tool -add_rpath "$FRAMEWORK_RPATH" ClaudeStats.app/Contents/MacOS/ClaudeStats
fi

# SettingsView resolves this itself (doesn't use SwiftPM's generated
# Bundle.module accessor — it only checks Bundle.main.bundleURL, the .app's
# own root, and a baked-in `.build/...` path that only exists on this
# machine). Contents/Resources is the conventional, codesign-sealed location.
# Keep in sync with SettingsView.bundledScriptURL()'s `bundleName` — SwiftPM
# derives this name from the package/target names in Package.swift.
RESOURCE_BUNDLE=".build/release/ClaudeStats_ClaudeStats.bundle"
if [ ! -d "$RESOURCE_BUNDLE" ]; then
  echo "error: $RESOURCE_BUNDLE missing — Settings' script reveal would ship broken"
  exit 1
fi
echo "→ Bundling resources..."
cp -R "$RESOURCE_BUNDLE" ClaudeStats.app/Contents/Resources/

echo "→ Compiling asset catalog..."
xcrun actool \
  --output-format human-readable-text \
  --notices --warnings \
  --output-partial-info-plist "$PARTIAL_PLIST" \
  --app-icon AppIcon \
  --compress-pngs \
  --enable-on-demand-resources NO \
  --target-device mac \
  --minimum-deployment-target 14.0 \
  --platform macosx \
  --compile ClaudeStats.app/Contents/Resources \
  Sources/ClaudeStats/Assets.xcassets

# LSUIElement duplicates what `NSApplication.setActivationPolicy(.accessory)`
# already does in ClaudeStatsApp.swift, but it does so *earlier*: the plist key
# is read by launchd before any of our code runs, so the app never flashes a
# Dock tile or steals focus during the launch it takes us to call the API. It
# also keeps ClaudeStats out of the Cmd-Tab switcher for the same window. Cheap
# belt-and-braces; the runtime call stays as the authority for `swift run`
# builds, which have no bundle and therefore no plist.
cat > ClaudeStats.app/Contents/Info.plist << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>ClaudeStats</string>
  <key>CFBundleIdentifier</key><string>com.creativytool.claude-stats</string>
  <key>CFBundleName</key><string>ClaudeStats</string>
  <key>CFBundleDisplayName</key><string>ClaudeStats</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>SUFeedURL</key><string>https://raw.githubusercontent.com/iwan-uschka/claude-stats/main/appcast.xml</string>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
${SPARKLE_KEY_PLIST}
</dict></plist>
EOF

if [ -f "$PARTIAL_PLIST" ]; then
  if ! /usr/libexec/PlistBuddy -c "Merge $PARTIAL_PLIST" ClaudeStats.app/Contents/Info.plist; then
    echo "warning: could not merge asset catalog partial plist — app icon keys may be missing from Info.plist"
  fi
fi

# The repo has no LICENSE yet. Bundle one the moment it appears rather than
# silently shipping binaries without it — but don't hard-fail the build on a
# file that has never existed.
if [ -f LICENSE ]; then
  echo "→ Bundling LICENSE..."
  cp LICENSE ClaudeStats.app/Contents/Resources/LICENSE
fi

echo "→ Signing..."
bash scripts/sign_app.sh ClaudeStats.app

echo "✓ ClaudeStats.app is ready"
echo "  To share: zip -r ClaudeStats.zip ClaudeStats.app"
