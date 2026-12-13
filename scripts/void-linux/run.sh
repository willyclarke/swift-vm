#!/bin/bash
# Run a VM headlessly — no window, interact via SSH.
# Usage: ./run.sh [bundle-name]
#   bundle-name defaults to "Linux VM" (~/Linux VM.bundle)
#
# Wrapper around `swiftvm run`. Builds the swiftvm CLI (make cli) first if its
# sources changed. Ctrl+C asks the guest to shut down; press it again to power off.

set -e

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NAME="${*:-Linux VM}"

make -s -C "$REPO" cli
exec "$REPO/build/swiftvm" run "$HOME/$NAME.bundle"
