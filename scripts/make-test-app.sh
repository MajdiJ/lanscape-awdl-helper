#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
# SPDX-License-Identifier: MIT

# Builds build/AWDLCtl.app: awdlctl, the helper, and the daemon's plist, signed and ready for
# `AWDLCtl.app/Contents/MacOS/awdlctl register`. Also the template for embedding the helper in an app.
#
#   scripts/make-test-app.sh "Apple Development"     # a signing identity (Keychain may ask to use the key)
#   scripts/make-test-app.sh -                       # ad hoc: development on this Mac only (see below)
#   BUNDLE_ID=com.example.awdlctl OUT=/some/dir scripts/make-test-app.sh "Developer ID Application"
#
# The helper only accepts the app it's in (this app's bundle id), signed by the helper's own team: it
# builds that requirement itself, and refuses to run if the plist's --requirement (written here as a
# cross-check) differs. Ad hoc signatures have no team, so the requirement is then the identifier
# alone, which anyone can copy; such a helper runs only when built for development (done here for
# "-"): never ship that.
set -euo pipefail

IDENTITY="${1:?usage: scripts/make-test-app.sh <signing identity, or - for ad hoc>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${OUT:-$ROOT/build}"
BUNDLE_ID="${BUNDLE_ID:-com.example.awdlctl}"
LABEL="$BUNDLE_ID.awdl-helper"
APP="$OUT/AWDLCtl.app"

# An ad-hoc helper has no team, so it runs only when built for development (AWDL_HELPER_DEVELOPMENT).
FLAGS=()
[ "$IDENTITY" = "-" ] && FLAGS=(-Xswiftc -DAWDL_HELPER_DEVELOPMENT)
swift build -c release --package-path "$ROOT" ${FLAGS[@]+"${FLAGS[@]}"} >/dev/null
BIN="$(swift build -c release --package-path "$ROOT" ${FLAGS[@]+"${FLAGS[@]}"} --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Library/LaunchDaemons"
cp "$BIN/awdlctl" "$BIN/awdl-helper" "$APP/Contents/MacOS/"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>AWDLCtl</string>
  <key>CFBundleExecutable</key><string>awdlctl</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>AWDLHelperLabel</key><string>$LABEL</string>
</dict></plist>
EOF

# The helper first: its team decides the requirement written into the daemon's plist.
codesign -f -s "$IDENTITY" --options runtime --identifier "$LABEL" "$APP/Contents/MacOS/awdl-helper"
TEAM="$(codesign -dv "$APP/Contents/MacOS/awdl-helper" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
if [[ -z "$TEAM" || "$TEAM" == "not set" ]]; then
  REQUIREMENT="identifier \"$BUNDLE_ID\""
  echo "warning: no team (ad hoc): the helper will accept anything signed as $BUNDLE_ID" >&2
else
  REQUIREMENT="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\" and identifier \"$BUNDLE_ID\""
fi

cat > "$APP/Contents/Library/LaunchDaemons/$LABEL.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>BundleProgram</key><string>Contents/MacOS/awdl-helper</string>
  <key>ProgramArguments</key><array>
    <string>Contents/MacOS/awdl-helper</string>
    <string>--service</string><string>$LABEL</string>
    <string>--requirement</string><string>$REQUIREMENT</string>
  </array>
  <key>MachServices</key><dict><key>$LABEL</key><true/></dict>
  <key>AssociatedBundleIdentifiers</key><array><string>$BUNDLE_ID</string></array>
</dict></plist>
EOF
plutil -lint "$APP/Contents/Library/LaunchDaemons/$LABEL.plist" >/dev/null

# Then the app, which seals the plist and the helper inside it.
codesign -f -s "$IDENTITY" --options runtime "$APP"
codesign --verify --strict --deep "$APP"

echo "built $APP"
echo "  helper label: $LABEL"
echo "  requirement:  $REQUIREMENT"
echo "next: $APP/Contents/MacOS/awdlctl register"
