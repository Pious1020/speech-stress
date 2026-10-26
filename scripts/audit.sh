#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
audit_root="$(mktemp -d "${TMPDIR:-/tmp}/speechstress-audit.XXXXXX")"
audit_python="${SPEECHSTRESS_PYTHON:-$PWD/.venv-detector/bin/python}"
if [[ ! -x "$audit_python" ]]; then audit_python=python3; fi
audit_prepare=(--output "$audit_root")
audit_sanitizers=false
audit_coreml=false
while (( $# )); do
  case "$1" in
    --coreml) audit_coreml=true; audit_prepare+=(--coreml); shift ;;
    --sanitizers) audit_sanitizers=true; shift ;;
    --real-data) audit_prepare+=(--real-data "$2"); export SPEECHSTRESS_REAL_DATA_DIR="$audit_root/real-snapshot"; shift 2 ;;
    *) print -u2 "Usage: ./scripts/audit.sh [--coreml] [--sanitizers] [--real-data PATH]"; exit 2 ;;
  esac
done
print "Audit directory: $audit_root"
"$audit_python" scripts/prepare-audit.py "${audit_prepare[@]}" > "$audit_root/preparation.log" 2>&1
if $audit_coreml; then
  export SPEECHSTRESS_COREML_FIXTURE="$audit_root/detector-fixture/trained/SpeechClipDetector.mlmodel"
  export SPEECHSTRESS_INVALID_MODELS="$audit_root/invalid-models"
fi
export SPEECHSTRESS_PARITY_DIR="$audit_root/parity"
export SPEECHSTRESS_BENCHMARK_JSON="$audit_root/model-input.json"
./scripts/test.sh -c release > "$audit_root/swift-tests.log" 2>&1
"$audit_python" -m unittest discover -s detector -v > "$audit_root/python-tests.log" 2>&1
"$audit_python" scripts/compare-models.py "$audit_root/model-input.json" --output "$audit_root/model-comparison.json" > "$audit_root/model-comparison.log"
if $audit_sanitizers; then
  # Use the installed Xcode for XCTest without changing xcode-select.
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ASAN_OPTIONS=detect_leaks=0 xcrun swift test --scratch-path .build-asan -c release --sanitize address > "$audit_root/address-sanitizer.log" 2>&1
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test --scratch-path .build-tsan -c release --sanitize thread > "$audit_root/thread-sanitizer.log" 2>&1
fi
./scripts/build-app.sh > "$audit_root/build.log" 2>&1
print "Audit passed. Logs and synthetic model comparisons: $audit_root"
print "Any copied real media remain private in $audit_root/real-snapshot; remove that audit directory when finished."
