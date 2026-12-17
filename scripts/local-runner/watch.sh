#!/bin/bash
# Runs every minute on the Mac that hosts the spacewalk-local runner (a launchd user agent).
# Tells CI whether that Mac can take the next macOS job, through the repo variable LOCAL_RUNNER:
# "<epoch> <state>", state = ready, busy, lowdisk or stopped. CI ignores a value older than 3 minutes.
set -uo pipefail
repo="${SPACEWALK_REPO:-HarnessMD/SpaceWalk}"
min_kb=$(( 6 * 1024 * 1024 ))   # 6 GB free on the data volume, or the Mac sits out
free_kb=$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')
lock="${SPACEWALK_BUILD_LOCK:-$(sed -n 's/^SPACEWALK_BUILD_LOCK=//p' "$HOME/actions-runner/.env" 2>/dev/null)}"
owner() { [ -n "$lock" ] && cat "$lock/owner" 2>/dev/null; }
# A CI job that ended without releasing the lock: the same CI owner before and after a look that finds no
# worker. A live job has a worker all the time it holds the lock. Anyone else's lock is left alone.
was="$(owner)"
if [[ "$was" == "ci-runner "* ]] && ! pgrep -q -f Runner.Worker && [ "$(owner)" = "$was" ]; then
  rm -rf "$lock"; echo "$(date -u +%FT%TZ) removed the lock left by: $was"
fi
if pgrep -q -f Runner.Worker || { [ -n "$lock" ] && [ -d "$lock" ]; }; then state=busy
elif [ "${free_kb:-0}" -lt "$min_kb" ]; then state=lowdisk
elif ! pgrep -q -f Runner.Listener; then state=stopped
else state=ready; fi
gh variable set LOCAL_RUNNER --repo "$repo" --body "$(date +%s) $state" >/dev/null
echo "$(date -u +%FT%TZ) $state free_kb=$free_kb"
