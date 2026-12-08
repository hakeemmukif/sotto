#!/bin/bash
set -euo pipefail

# Bare `swift test` silently runs ZERO tests under the Command Line Tools alone: the `xctest` runner
# ships only with Xcode. SwiftPM builds the .xctest bundle, finds no runner, and exits 0 with no
# output. Pointing swiftc at the CLT framework directory makes SwiftPM use the swift-testing entry
# point instead. Verified 2026-08-05: without -F, 0 tests run and exit is 0.
#
# With Xcode selected, those same flags break the build instead (the CLT Testing.framework no longer
# matches Xcode's macros), so they are applied only when the CLT is the active developer dir.
# Package.swift reads SOTTO_CLT_TESTING to decide.
if [[ "$(xcode-select -p)" == *CommandLineTools* ]]; then
    export SOTTO_CLT_TESTING=1
    exec swift test -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks "$@"
fi
exec swift test "$@"
