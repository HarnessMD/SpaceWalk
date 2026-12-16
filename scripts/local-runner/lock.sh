#!/bin/bash
# The maintainer's Mac shares one build lock between CI and local builds. The runner's .env sets
# SPACEWALK_BUILD_LOCK to that lock's folder; without it this does nothing.
#   lock.sh take     wait up to 15 minutes for the lock, then hold it for this run
#   lock.sh release  remove it, only if this run holds it
set -uo pipefail
lock="${SPACEWALK_BUILD_LOCK:-}"
[ -n "$lock" ] || { echo "no build lock configured"; exit 0; }
me="ci-runner ${GITHUB_RUN_ID:-?}-${GITHUB_RUN_ATTEMPT:-?}"
case "${1:-}" in
  take)
    for _ in $(seq 1 90); do
      if mkdir "$lock" 2>/dev/null; then echo "$me" > "$lock/owner"; echo "build lock taken"; exit 0; fi
      echo "build lock held by: $(cat "$lock/owner" 2>/dev/null || echo unknown); waiting"
      sleep 10
    done
    echo "::error::the build lock stayed busy for 15 minutes"; exit 1 ;;
  release)
    if [ "$(cat "$lock/owner" 2>/dev/null)" = "$me" ]; then rm -rf "$lock"; echo "build lock released"; fi ;;
  *) echo "usage: lock.sh take|release" >&2; exit 2 ;;
esac
