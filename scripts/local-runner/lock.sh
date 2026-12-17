#!/bin/bash
# The maintainer's Mac shares one build lock between CI and local builds. The runner's .env sets
# SPACEWALK_BUILD_LOCK to that lock's folder; without it this does nothing.
#   lock.sh take     wait up to 15 minutes for the lock, then hold it for this run
#   lock.sh release  remove it, only if this run holds it
# A cancelled job can end without its release step seeing the lock: the wait outlived the step and took the
# lock afterwards. So a guard outside the job releases it once the job's worker is gone. watch.sh cannot do
# this: macOS does not let a launchd agent read ~/Documents, where the lock is.
set -uo pipefail
lock="${SPACEWALK_BUILD_LOCK:-}"
[ -n "$lock" ] || { echo "no build lock configured"; exit 0; }
me="ci-runner ${GITHUB_RUN_ID:-?}-${GITHUB_RUN_ATTEMPT:-?}"
release() { if [ "$(cat "$lock/owner" 2>/dev/null)" = "$me" ]; then rm -rf "$lock"; echo "build lock released"; fi; }
case "${1:-}" in
  take)
    worker=$PPID   # the runner's process for this job, some steps up; 1 or less when run by hand
    while [ "${worker:-0}" -gt 1 ] && [[ "$(ps -ww -o command= -p "$worker")" != *Runner.Worker* ]]; do
      worker=$(ps -o ppid= -p "$worker" | tr -d ' ')
    done
    worker=${worker:-0}
    for _ in $(seq 1 90); do
      if [ "$worker" -gt 1 ] && ! kill -0 "$worker" 2>/dev/null; then echo "the job has ended"; exit 1; fi
      if mkdir "$lock" 2>/dev/null; then
        echo "$me" > "$lock/owner"; echo "build lock taken"
        # Without the tracking id, or the runner would end the guard together with the job.
        if [ "$worker" -gt 1 ]; then RUNNER_TRACKING_ID="" nohup bash "$0" guard "$worker" </dev/null >/dev/null 2>&1 & fi
        exit 0
      fi
      echo "build lock held by: $(cat "$lock/owner" 2>/dev/null || echo unknown); waiting"
      sleep 10
    done
    echo "::error::the build lock stayed busy for 15 minutes"; exit 1 ;;
  release) release ;;
  guard)
    while kill -0 "$2" 2>/dev/null; do sleep 5; done
    release ;;
  *) echo "usage: lock.sh take|release" >&2; exit 2 ;;
esac
