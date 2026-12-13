#!/bin/bash
# Writes a BuildInfo.swift with the current git commit hash.
#
# Usage: scripts/update-build-info.sh [OUTPUT]
#   OUTPUT defaults to SwiftVM/BuildInfo.swift (the app's copy). Run automatically
#   as an Xcode build phase and via `make build`. `make cli` writes its own copy to
#   build/cli/BuildInfo.swift, so CLI builds leave the tracked file alone.
#
# The file is only rewritten when its content changes, so an unchanged hash does
# not trigger a rebuild.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/SwiftVM/BuildInfo.swift}"
HASH=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo "dev")

NEW="// Auto-generated — do not edit. Run scripts/update-build-info.sh to refresh.
enum BuildInfo {
    static let gitHash = \"$HASH\"
}"

if [ ! -f "$OUT" ] || [ "$(cat "$OUT")" != "$NEW" ]; then
    mkdir -p "$(dirname "$OUT")"
    printf '%s\n' "$NEW" > "$OUT"
fi
