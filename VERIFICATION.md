# Verification — October 26, 2026

Implementation and packaging were performed on an arm64 Mac running macOS 26.5.1. The global developer directory remains CommandLineTools. No Xcode selection change, dataset download, cloud service, or pretrained-weight download was used.

The subsequent adversarial audit found and fixed eight defects missed by the first pass. Current results are **52 Swift tests**, complete **AddressSanitizer and ThreadSanitizer runs**, and **12 Python tests**, all passing. See [TEST_REPORT.md](TEST_REPORT.md) for reproductions, real-data/lifecycle checks, model comparisons, and remaining limits. The original 28-test log is retained as `verification/initial-swift-tests.log`.

## Actual commands and outcomes

| Check | Actual outcome |
|---|---|
| `swift build` with Command Line Tools Swift 6.3.2 | Passed |
| `./scripts/build-app.sh` | Release executable and signed `.app` produced; signature verification passed |
| Full `./scripts/test.sh -c release` with explicit synthetic Core ML/parity fixtures and a private real-data snapshot | **52 XCTest tests passed, 0 failures** using Xcode 26.6 / Swift 6.3.3 via per-command `DEVELOPER_DIR` |
| Full Swift suite with `--sanitize address`; full suite with `--sanitize thread` | **52 passed in each run**, no reported memory-access errors or races; leak detection disabled |
| Python unittest discovery with parity fixtures and Core ML Tools | **12 tests passed**, including actual Core ML export/prediction and native/Python feature parity |
| Optional NumPy classifier training, 1,500 optimization steps on a tiny synthetic WAV fixture | Completed with 6 training groups / 2 held-out groups; Core ML export and centered/non-centered numerical parity passed. This is plumbing evidence only. |
| `plutil -lint scripts/Info.plist` | Passed |
| Native UI inspection using computer-use tools | Recording, calibration, trends, sessions/replay, event editor, interval rating controls, and settings inspected |
| Actual microphone recording | A 4.48 s playable AAC file at 48 kHz mono was written, decoded, analyzed, and opened in native replay |
| Actual camera + microphone recording, final rebuilt bundle | **Passed**: 146.19 s movie, H.264 1920×1080 at 30 fps on the selected camera, AAC 48 kHz mono; source timestamps retained. Saved session is complete. |
| Real-face analysis and live rating | **Passed**: 7,295 audio observations; 731 sampled video observations, 720 usable face observations; 99.8% audio coverage and 98.5% face coverage. Eye/mouth geometry and head motion are present. One 30 s interval rating was saved during recording. |
| Replay | Native player visibly advanced its playhead, and the observed-signal timeline tracked playback |
| Synchronized movie fixture | Real native H.264 video + audio file decoded successfully; video analyzed near 5 fps; black frames correctly yielded missing geometry and 0 face coverage |
| Vision on an actual pixel buffer | No-face result retained missing geometry rather than zero-valued face predictors |

The final runs are saved under `verification/`, including sanitizer logs, Python results, model comparisons, and release build output. After the Mac was unlocked, the rebuilt bundle was inspected again, including saved camera replay and the head-motion chart. The follow-up also exercised actual native training, prediction, annotation correction, graphs, and quit/restart recovery in a separate test store. Core ML Tools 9.0 reports an unrelated unsupported system scikit-learn 1.9 warning, but this exporter uses its native neural-network builder and NumPy, not the scikit-learn conversion API. Export and prediction checks passed.

The optional Core ML fixture is explicitly synthetic, lives under `/tmp`, and is **not** shipped, enabled in the app UI, inserted into personal history, or evidence of accuracy. The native app builds and starts without Python or Core ML Tools installed.

## What the tests establish

- Real deterministic waveform measurements and nonempty conservative acoustic candidate detection, including pitch, repeated chirps, pauses, sustained voice, and broadband-noise quality handling.
- Original-media timing, resampling duration, partial window boundaries, overlap merging, speaking-time event rates, annotation correction, and whole-session/interval label separation.
- Missing-camera/audio behavior; real AVFoundation decoding and WAV clip export; real Vision requests; native AppKit player creation.
- Actual ridge optimization, constant-feature handling, training-only normalization, later-day/session isolation, held-out-vs-constant evaluation, readiness gates, matched camera comparison, serialization, model versions, and versioned estimates.
- Persistence/reopen, interrupted-session recovery, media retention, deletion/model invalidation, CSV quoting/missing values, complete JSON export, and refusal to overwrite a newer schema.
- Optional supervised optimization, independent grouped splits, JSON artifact persistence, valid exported Core ML inference, adapter schema/provenance/granularity, and native/Python feature parity.

## Observed UI defect that was fixed

This macOS 26.5 runtime crashed in `_AVKit_SwiftUI` superclass metadata when constructing SwiftUI `VideoPlayer`. The application now wraps native AppKit `AVPlayerView` instead. The corrected bundle opened and played the recorded microphone session successfully. No substitute or simulated player is used.

## Concrete remaining checks / limitations

1. Hardware disconnection, permission denial/revocation, abrupt power loss, and sustained one-hour load are implemented defensively but were not manually exercised on every device. Normal microphone and camera capture, real-face extraction, media decode/replay, recovery logic, and bounded waveform analysis were exercised. The selected live camera recorded at its supported 1080p/30 fps configuration; other cameras may use different supported settings.
2. The app contains **no trained personal stress model for the user**: the single saved interval rating is insufficient calibration. The test-only synthetic lifecycle trains and predicts successfully, while personal history correctly shows no invented estimates. Collect independent rated sessions across days, then use Calibration → Train & evaluate; the model must pass its held-out readiness gates before estimates appear.
3. The acoustic baseline and optional learned fixture have **no independent human-stuttering accuracy validation**. The baseline remains the functional detector. A schema-validating Core ML adapter is provided, but enabling externally trained weights requires suitable licensed data, independent evaluation, and explicit developer integration. Silence is never automatically confirmed as a block. Real-face feature extraction is observed; geometric accuracy across poses, lighting, and devices is not scientifically validated.
4. The bundle is locally **ad-hoc signed**, arm64, and targets macOS 14+. It has not been notarized, Developer ID signed, submitted to the App Store, tested on Intel, or run on every supported OS release. Ad-hoc rebuilds may require renewing OS permission grants.

## Personal-data state left by verification

Two real sessions, **Live microphone verification** and **Live camera verification**, tagged `verification`, were captured in the app's normal Application Support folder. The microphone session has no ratings. The camera session contains one saved 5/10 rating for 0:54–1:24 and 25 unreviewed acoustic candidates. There are **no confirmed events, trained personal models, or stress estimates**. These recordings are not in the source repository or packaged app. They can be removed using each session's More → Delete session action. Synthetic tests use temporary directories; nothing synthetic is populated on a fresh install. Removing an app/session does not remove previously exported copies, backups, or APFS snapshots.
