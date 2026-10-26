#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
if [[ ! -x "dist/Speech & Stress.app/Contents/MacOS/SpeechStress" ]]; then
  ./scripts/build-app.sh
fi
open "dist/Speech & Stress.app"
