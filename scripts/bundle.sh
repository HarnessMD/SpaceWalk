#!/bin/bash
# Assemble dist/SpaceWalk.app from a release build and sign it. What to do with it: TESTING.md.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh

"$SWIFT" build -c release
APP=dist/SpaceWalk.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/jev-cua "$APP/Contents/MacOS/SpaceWalk"   # the name Activity Monitor and pkill show
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/HardModels.json "$APP/Contents/Resources/"
# The on-device planner's helper: an app opened from Finder has no working folder to find it in.
mkdir -p "$APP/Contents/Resources/LocalModel" && cp Resources/LocalModel/planner_helper.py "$APP/Contents/Resources/LocalModel/"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# Sign with a stable identity so TCC grants survive rebuilds (an ad-hoc signature changes with
# every build and resets Microphone, Speech, and Accessibility). Preference: the Developer ID
# Application certificate in the keychain, else ad-hoc. No hardened runtime: local builds are not notarized
# and the hardened runtime would need the audio-input entitlement for the microphone.
# Signed by fingerprint, not name: a renewed certificate has the same name as the old one, and codesign
# refuses a name that matches two. A renewal keeps the team, so the grants hold with either.
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application: /{print $2; exit}' || true)   # none is not an error
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" --identifier io.github.harnessmd.spacewalk --timestamp=none "$APP"
  echo "signed with Developer ID certificate $IDENTITY"
else
  codesign --force --sign - --identifier io.github.harnessmd.spacewalk "$APP"
  echo "signed ad-hoc (no Developer ID; macOS will ask for permissions again after each rebuild)"
fi

echo "built $APP"
echo "  open $APP   # the app: it listens and acts for real; add --args --dry-run to only show steps (TESTING.md)"
echo "  $APP/Contents/MacOS/SpaceWalk speech-probe    # any subcommand, with the bundle's permissions"
