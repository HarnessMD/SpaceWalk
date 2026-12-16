#!/bin/bash
# Opens an ordinary and a private window in each browser, and checks that the private one stays out of
# capture and out of the element list. For a clean, disposable Mac only: it changes browser settings.
#   scripts/check-private-windows.sh <dir for screenshots>
set -uo pipefail
cd "$(dirname "$0")/.."
[ "${CI:-}" = true ] || [ "${SPACEWALK_CLEAN_MAC:-}" = 1 ] || { echo "only on a clean Mac: set SPACEWALK_CLEAN_MAC=1 if this is one" >&2; exit 2; }
OUT=${1:?output dir}; mkdir -p "$OUT"
BIN=$PWD/.build/debug/jev-cua
W=$(mktemp -d)
page() { printf '<meta charset=utf-8><title>%s</title><body style="font:bold 60px Helvetica">%s' "$2" "$2" > "$W/$1.html"; }
page plain ORDINARY; page secret ZEBRAFISH
limit() { perl -e 'alarm shift; exec @ARGV' "$@"; }
failed=0

# name, language, word only the private window shows, word the ordinary window shows ("" when all of the browser's windows must stay out)
check() {
  echo "== $1 ($2)"
  screencapture -x "$OUT/$1-$2.png"
  local args=(perceive --check-hidden "$3"); [ -n "$4" ] && args+=(--check-seen "$4")
  limit 240 "$BIN" "${args[@]}" 2>&1 | grep -E "CHECK|rror|not "
  [ "${PIPESTATUS[0]}" = 0 ] || { echo "FAILED $1 ($2)"; failed=1; }
}

for lang in en fr; do
  seen=ORDINARY; [ $lang = fr ] && seen=""     # outside English only Safari's windows can be told apart
  for b in "Google Chrome|com.google.Chrome|--incognito" "Microsoft Edge|com.microsoft.edgemac|--inprivate"; do
    IFS='|' read -r name id flag <<< "$b"
    exe="/Applications/$name.app/Contents/MacOS/$name"; [ -x "$exe" ] || { echo "skip $name: not installed"; continue; }
    defaults write "$id" AppleLanguages "($lang)"
    common=(--user-data-dir="$W/$id-$lang" --no-first-run --no-default-browser-check --use-mock-keychain --window-size=500,600)
    "$exe" "${common[@]}" --window-position=0,40 "file://$W/plain.html" >/dev/null 2>&1 & sleep 15
    "$exe" "${common[@]}" "$flag" "file://$W/secret.html" >/dev/null 2>&1 & sleep 10
    # It opens exactly over the first one, and two windows in one place cannot be told apart.
    limit 20 osascript -e "tell application \"System Events\" to tell process \"$name\" to set position of window 1 to {510, 40}" || echo "could not move the private window"
    sleep 2
    check "$name" $lang ZEBRAFISH "$seen"
    pkill -f "$exe"; sleep 3
  done

  exe=/Applications/Firefox.app/Contents/MacOS/firefox
  if [ -x "$exe" ]; then
    defaults write org.mozilla.firefox AppleLanguages "($lang)"
    mkdir -p "$W/ff-$lang"
    printf 'user_pref("browser.aboutwelcome.enabled", false);\nuser_pref("datareporting.policy.dataSubmissionEnabled", false);\nuser_pref("browser.shell.checkDefaultBrowser", false);\nuser_pref("termsofuse.bypassNotification", true);\n' > "$W/ff-$lang/user.js"
    "$exe" -profile "$W/ff-$lang" -width 500 -height 600 "file://$W/plain.html" >/dev/null 2>&1 & sleep 20
    "$exe" -profile "$W/ff-$lang" -private-window "file://$W/secret.html" >/dev/null 2>&1 & sleep 12
    check Firefox $lang ZEBRAFISH "$seen"
    pkill -f "$exe"; sleep 3
  fi

  # GitHub's Firefox speaks only English. Mozilla's French one does so whatever the Mac's language is.
  if [ $lang = en ]; then
    curl -fsSL -o "$W/ff.dmg" "https://download.mozilla.org/?product=firefox-latest-ssl&os=osx&lang=fr" && mkdir -p "$W/mnt" "$W/apps" \
      && hdiutil attach -quiet -nobrowse -mountpoint "$W/mnt" "$W/ff.dmg" && cp -R "$W/mnt/Firefox.app" "$W/apps/" && hdiutil detach -quiet "$W/mnt"
    exe="$W/apps/Firefox.app/Contents/MacOS/firefox"
    if [ -x "$exe" ]; then
      mkdir -p "$W/ff-own"; cp "$W/ff-en/user.js" "$W/ff-own/"
      "$exe" -profile "$W/ff-own" -width 500 -height 600 "file://$W/plain.html" >/dev/null 2>&1 & sleep 20
      "$exe" -profile "$W/ff-own" -private-window "file://$W/secret.html" >/dev/null 2>&1 & sleep 12
      check "Firefox in French" on-an-English-Mac ZEBRAFISH ""
      pkill -f "$exe"; sleep 3
    else echo "FAILED could not get the French Firefox"; failed=1; fi
  fi

  # Safari shows no page content on GitHub's Macs, so its own private start page is the test.
  defaults write com.apple.Safari AppleLanguages "($lang)"; defaults write -g AppleLanguages "($lang)"
  open -a Safari "$W/plain.html"; sleep 10
  item="New Private Window"; word="Private Browsing"
  [ $lang = fr ] && { item="Nouvelle fenêtre privée"; word="Navigation privée"; }
  limit 20 osascript -e "tell application \"System Events\" to tell process \"Safari\" to click menu item \"$item\" of menu 1 of menu bar item 3 of menu bar 1" || echo "could not open a private Safari window"
  sleep 6
  check Safari $lang "$word" ""
  pkill -x Safari; sleep 3
done
exit $failed
