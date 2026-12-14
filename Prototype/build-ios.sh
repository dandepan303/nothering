#!/bin/bash
# Builds the iPhone app as an unsigned .ipa, for a tool that signs and installs it with your own
# Apple ID (Sideloadly, AltStore), so no Mac has to stay signed in to Xcode for it.
#
#   Prototype/build-ios.sh <secret-file> [output-folder]
#
# <secret-file> holds the pre-shared key (see README.md): the same one the Mac app is built with.
# The bundle ID and name come from the environment, as for any build of the fork:
#
#   TUIST_BUNDLE_PREFIX=your.prefix TUIST_DISPLAY_NAME="Nothering P2P" Prototype/build-ios.sh secret
#
# Install over the app that's already on the iPhone with the same prefix (and the same Apple ID in
# the signing tool) and it updates in place, keeping its settings. Needs Xcode and Tuist.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
SECRET="${1:?usage: build-ios.sh <secret-file> [output-folder]}"
OUT="${2:-$HERE/build}"
# The configuration whose bundle ID ends in .dev, so it installs beside the App Store's Nothering.
CONFIGURATION="${CONFIGURATION:-Development}"

[ -s "$SECRET" ] || { echo "no secret at $SECRET"; exit 1; }
printf 'enum PeerSecret {\n  static let value = "%s"\n}\n' "$(tr -d '[:space:]' < "$SECRET")" > "$ROOT/iOS/App/PeerSecret.swift"

cd "$ROOT"
TUIST_DISPLAY_NAME="${TUIST_DISPLAY_NAME:-Nothering P2P}" tuist generate --no-open
WORK="$OUT/ios"
rm -rf "$WORK/Payload"
xcodebuild -workspace Nothering.xcworkspace -scheme NotheringiOS -configuration "$CONFIGURATION" \
  -sdk iphoneos -destination "generic/platform=iOS" -derivedDataPath "$WORK/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -quiet build

APP="$(find "$WORK/DerivedData/Build/Products/$CONFIGURATION-iphoneos" -maxdepth 1 -name '*.app' | head -1)"
[ -d "$APP" ] || { echo "the build left no app in $WORK/DerivedData"; exit 1; }
mkdir -p "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
IPA="$OUT/Nothering-P2P.ipa"
rm -f "$IPA"
( cd "$WORK" && zip -qry "$IPA" Payload )
rm -rf "$WORK/Payload"
echo "$IPA"
