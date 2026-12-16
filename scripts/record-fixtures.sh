#!/bin/bash
# Save standard Mac screens as test fixtures: an accessibility tree and a picture of each window.
# For a clean, disposable Mac only (a GitHub runner or a fresh VM): the files hold whatever is on
# screen. It opens and closes apps, and asks for no permissions.
#   scripts/record-fixtures.sh <output dir>
set -uo pipefail
cd "$(dirname "$0")/.."
[ "${CI:-}" = true ] || [ "${SPACEWALK_CLEAN_MAC:-}" = 1 ] || { echo "only on a clean Mac: set SPACEWALK_CLEAN_MAC=1 if this is one" >&2; exit 2; }
OUT=${1:?output dir}
BIN=.build/debug/jev-cua
DOC=$(mktemp -d)/Shopping.txt
printf 'Shopping list\n\nBread\nOlive oil\nTwo lemons\n' > "$DOC"

shot() {   # name, app name or bundle id, arguments for `open`
  local name=$1 app=$2; shift 2
  open "$@" || { echo "skip $name: did not open"; return; }
  sleep 7
  "$BIN" perceive --record "$OUT" --app "$app" --name "$name" || echo "skip $name"
}
done_with() { pkill -x "$1"; sleep 1; }

shot finder com.apple.finder /Applications
shot finder-utilities com.apple.finder /System/Applications/Utilities
shot textedit com.apple.TextEdit -a TextEdit "$DOC"; done_with TextEdit
for p in General-Settings Appearance-Settings Accessibility-Settings Desktop-Settings Displays-Settings Keyboard-Settings Notifications-Settings Sound-Settings; do
  n=$(echo "${p%-Settings}" | tr '[:upper:]' '[:lower:]')
  case $p in
    Accessibility-Settings|Displays-Settings|Desktop-Settings|Keyboard-Settings|Notifications-Settings|Sound-Settings|Appearance-Settings) id="com.apple.$p.extension" ;;
    General-Settings) id="com.apple.systempreferences.GeneralSettings" ;;
  esac
  shot "settings-$n" com.apple.systempreferences "x-apple.systempreferences:$id"
done
done_with "System Settings"
while IFS='|' read -r name app; do
  shot "$name" "$app" -b "$app" </dev/null
  osascript -e "tell application id \"$app\" to quit" >/dev/null 2>&1 & sleep 2; kill $! 2>/dev/null
done <<'APPS'
notes|com.apple.Notes
calendar|com.apple.iCal
reminders|com.apple.reminders
contacts|com.apple.AddressBook
calculator|com.apple.calculator
dictionary|com.apple.Dictionary
font-book|com.apple.FontBook
disk-utility|com.apple.DiskUtility
activity-monitor|com.apple.ActivityMonitor
shortcuts|com.apple.shortcuts
clock|com.apple.clock
photos|com.apple.Photos
maps|com.apple.Maps
music|com.apple.Music
books|com.apple.iBooksX
automator|com.apple.Automator
stickies|com.apple.Stickies
APPS
ls "$OUT" | grep -c 'tree.json'
