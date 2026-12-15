#!/bin/bash
# Builds "Nothering Link.app": the menu bar app with the whole Mac side inside it (the link tool,
# sing-box, the switching scripts and the pairing secret). Carry that one app to a Mac, open it,
# choose Set Up, and the Mac can use the iPhone. Nothing else has to be installed there.
#
#   Prototype/build-app.sh <secret-file> [output-folder]
#
# <secret-file> holds the pre-shared key the iPhone app was built with (see README.md). It ends up
# inside the app, so the app pairs with that iPhone only: don't pass the app on.
#
# Building needs Xcode (for swiftc and actool). sing-box comes from $SING_BOX, from PATH, or is
# downloaded from its GitHub release.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
SECRET="${1:?usage: build-app.sh <secret-file> [output-folder]}"
OUT="${2:-$HERE/build}"
SING_BOX_VERSION="1.14.9"
VERSION_NAME="1.5"

[ -s "$SECRET" ] || { echo "no secret at $SECRET"; exit 1; }
[ "$(uname -m)" = "arm64" ] || { echo "this builds for Apple silicon only"; exit 1; }

APP="$OUT/Nothering Link.app"
WORK="$OUT/work"
rm -rf "$APP" "$WORK"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/helper" "$WORK"
PAYLOAD="$APP/Contents/Resources/helper"

# sing-box
SB="${SING_BOX:-$(command -v sing-box || true)}"
if [ -z "$SB" ]; then
  CACHE="$OUT/cache/sing-box-$SING_BOX_VERSION"
  if [ ! -x "$CACHE/sing-box" ]; then
    mkdir -p "$CACHE"
    curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v$SING_BOX_VERSION/sing-box-$SING_BOX_VERSION-darwin-arm64.tar.gz" \
      | tar -xz -C "$CACHE" --strip-components 1
  fi
  SB="$CACHE/sing-box"
fi
cp -L "$SB" "$PAYLOAD/sing-box"
file -b "$PAYLOAD/sing-box" | grep -q "Mach-O 64-bit executable arm64" || { echo "$SB isn't an arm64 sing-box"; exit 1; }

# The link tool and the switching scripts
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -o "$PAYLOAD/nothering-p2p-link" \
  "$HERE"/MacLink/*.swift "$ROOT/iOS/App/PeerTransport.swift" "$ROOT/iOS/App/PeerMux.swift" "$ROOT/iOS/App/PeerMuxConnection.swift" \
  "$ROOT/ProxyCore/Sources/ByteStream.swift" "$ROOT/ProxyCore/Sources/SocketStream.swift"
cp "$HERE/Helper/tun" "$HERE/Helper/helper.sh" "$HERE/Helper/config.json" "$HERE/Helper/no-quic.json" "$HERE/Helper/install.sh" "$HERE/Helper/uninstall.sh" "$PAYLOAD/"
tr -d '[:space:]' < "$SECRET" > "$PAYLOAD/p2p-secret"
chmod 755 "$PAYLOAD/tun" "$PAYLOAD/helper.sh" "$PAYLOAD/install.sh" "$PAYLOAD/uninstall.sh" "$PAYLOAD/sing-box" "$PAYLOAD/nothering-p2p-link"
chmod 600 "$PAYLOAD/p2p-secret"
# What the app compares with the installed helper, to offer an update when they differ.
( cd "$PAYLOAD" && cat tun helper.sh config.json no-quic.json install.sh sing-box nothering-p2p-link p2p-secret | shasum -a 256 | cut -c1-12 ) > "$PAYLOAD/VERSION"

# The menu bar app, with Nothering's own icon and menu bar glyphs
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 -o "$APP/Contents/MacOS/NotheringLink" "$HERE/MacApp/Monitor.swift"
xcrun actool "$ROOT/Shared/AppIcon.icon" "$ROOT/MacApp/Resources/Assets.xcassets" --compile "$APP/Contents/Resources" \
  --app-icon AppIcon --platform macosx --target-device mac --minimum-deployment-target 14.0 \
  --output-partial-info-plist "$WORK/partial.plist" >/dev/null

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.nothering-link.monitor</string>
  <key>CFBundleName</key><string>Nothering Link</string>
  <key>CFBundleDisplayName</key><string>Nothering Link</string>
  <key>CFBundleExecutable</key><string>NotheringLink</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION_NAME</string>
  <key>CFBundleVersion</key><string>$(cat "$PAYLOAD/VERSION")</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

rm -rf "$WORK"
codesign -s - --force "$PAYLOAD/nothering-p2p-link" 2>/dev/null
codesign -s - --force "$APP" 2>/dev/null
echo "$APP"
