#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
# XCTest is not shipped with this Mac's Command Line Tools. Use Xcode locally, never xcode-select.
if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test --scratch-path .build-tests "$@"
else
  swift test "$@"
fi
