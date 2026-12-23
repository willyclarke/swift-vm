#!/bin/bash
# Xcode build phase: put the swiftvm CLI into the app as Contents/Helpers/swiftvm.
# The app uses it to start the owner processes of private networks
# (docs/networks-spec.md); it is the same binary as `make cli` builds.
set -euo pipefail

cd "$SRCROOT"
# A clean environment: Xcode's build settings for the app must not leak into the
# CLI's swiftc invocation or override the Makefile's variables. The system PATH makes
# `swiftc` the /usr/bin shim, which finds the SDK itself; the toolchain's own swiftc,
# first in Xcode's PATH, needs SDKROOT.
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" \
    ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} make cli

helpers="$BUILT_PRODUCTS_DIR/$CONTENTS_FOLDER_PATH/Helpers"
mkdir -p "$helpers"
cp build/swiftvm "$helpers/swiftvm"

# Signed like the app (ad hoc by default), before Xcode seals the app around it.
# Notarization needs the hardened runtime on every executable.
options=()
if [ "${ENABLE_HARDENED_RUNTIME:-NO}" = YES ]; then options+=(--options runtime); fi
codesign --force ${options[@]+"${options[@]}"} --entitlements CLI/swiftvm.entitlements \
    -s "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$helpers/swiftvm"
