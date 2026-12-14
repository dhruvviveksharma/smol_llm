#!/bin/bash
# Build Smol.app (release) into app/build/. Ad-hoc signed: no developer account needed.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Smol"

APP="build/Smol.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Smol"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Pin the designated requirement to the bundle id, not the binary hash. Without this,
# every rebuild changes the ad-hoc signature and macOS forgets the Screen Recording grant.
codesign --force --sign - --identifier local.smol.assistant \
  -r='designated => identifier "local.smol.assistant"' "$APP" \
  || codesign --force --sign - --identifier local.smol.assistant "$APP"

echo "built $PWD/$APP"
