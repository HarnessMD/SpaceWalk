#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
exec "$SWIFT" test ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} "$@"
