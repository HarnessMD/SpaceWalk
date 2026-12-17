#!/bin/bash
# The fast loop for trying main on this Mac: quit SpaceWalk, pull main, rebuild
# dist/SpaceWalk.app with scripts/bundle.sh (Developer ID if there is one), open it as a dry run.
#   scripts/dev.sh --live   open it like a double-click: it listens and acts for real. For people, not agents.
# Prints one line. The build log is kept only when the build fails.
set -euo pipefail
cd "$(dirname "$0")/.."

say() { echo "dev.sh: $*"; }

# A release build needs room: refuse below 3 GB free.
free_kb=$(df -k . | awk 'NR==2 {print $4}')
if [ "$free_kb" -lt $((3 * 1024 * 1024)) ]; then
  say "only $((free_kb / 1024 / 1024)) GB free, need 3 GB. Nothing was changed."; exit 1
fi

branch=$(git rev-parse --abbrev-ref HEAD)
if [ "$branch" != main ]; then
  say "this checkout is on $branch, not main. Switch to main first. Nothing was changed."; exit 1
fi

# Quit SpaceWalk (the app) and the old jev-cua (run from a terminal): ask, then insist.
quit_all() {
  osascript -e 'tell application id "io.github.harnessmd.spacewalk" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5; do pgrep -x SpaceWalk >/dev/null || pgrep -x jev-cua >/dev/null || return 0; sleep 1; done
  pkill -TERM -x SpaceWalk 2>/dev/null || true
  pkill -TERM -x jev-cua 2>/dev/null || true
  for _ in 1 2 3; do pgrep -x SpaceWalk >/dev/null || pgrep -x jev-cua >/dev/null || return 0; sleep 1; done
  pkill -KILL -x SpaceWalk 2>/dev/null || true
  pkill -KILL -x jev-cua 2>/dev/null || true
}
quit_all

if ! git pull --ff-only --quiet origin main; then
  say "git pull of main failed (local changes or a diverged main?). SpaceWalk is quit; nothing was rebuilt."; exit 1
fi

log=$(mktemp -t spacewalk-dev)
if ! scripts/bundle.sh >"$log" 2>&1; then
  tail -20 "$log"
  say "build failed at $(git rev-parse --short HEAD); full log: $log"; exit 1
fi
signed=$(grep -q 'signed with Developer ID' "$log" && echo "Developer ID" || echo "ad-hoc")
rm -f "$log"

if [ "${1:-}" = --live ]; then open dist/SpaceWalk.app; else open dist/SpaceWalk.app --args --dry-run; fi
say "SpaceWalk $(git rev-parse --short HEAD) is open from dist/SpaceWalk.app (signed $signed)."
