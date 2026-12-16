#!/bin/bash
# Opens dist/SpaceWalk.app as a person would, closes its panel, and quits it from the note that then
# appears and from the menu bar. Both must end the process. For a clean, disposable Mac only.
#   scripts/check-open-app.sh <dir for screenshots>
set -uo pipefail
cd "$(dirname "$0")/.."
[ "${CI:-}" = true ] || [ "${SPACEWALK_CLEAN_MAC:-}" = 1 ] || { echo "only on a clean Mac: set SPACEWALK_CLEAN_MAC=1 if this is one" >&2; exit 2; }
OUT=${1:?output dir}; mkdir -p "$OUT"
limit() { perl -e 'alarm shift; exec @ARGV' "$@"; }
ui() { limit 30 osascript -e "tell application \"System Events\" to tell process \"SpaceWalk\" to $1"; }
shot() { screencapture -x "$OUT/$1.png"; }
fail() { echo "FAILED: $1"; shot failed; ui "get entire contents of every window" | head -c 3000; exit 1; }
start() {   # no Accessibility on this Mac, so the app first says so; its OK opens the panel
  open dist/SpaceWalk.app; sleep 15
  pgrep -x SpaceWalk >/dev/null || fail "SpaceWalk is not running under that name"
  shot "$1-opened"
  ui 'click button "OK" of window 1' || fail "no OK button on the first message"
  sleep 5; shot "$1-panel"
}
gone() {
  for _ in $(seq 20); do pgrep -x SpaceWalk >/dev/null || { sleep 1; shot "$1-quit"; echo "ok: $1"; return; }; sleep 0.25; done
  fail "$1: still running 5 s after Quit"
}

start note
ui 'click (first button of window 1 whose subrole is "AXCloseButton")' || fail "could not close the panel"
sleep 2; shot note-closed
ui 'click button "Quit SpaceWalk" of window 1' || fail "closing the panel did not say it is still running"
gone note

start menu
ui 'click menu bar item 1 of last menu bar' & sleep 3; shot menu-open
ui 'click menu item "Quit SpaceWalk" of menu 1 of menu bar item 1 of last menu bar' || fail "no Quit in the menu bar"
gone menu
