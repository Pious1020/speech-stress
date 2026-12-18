# Speech & Stress

A local-first native macOS application for recording, reviewing acoustic speech-event candidates, collecting reported stress, training a personal predictor, and exploring session history. Requires macOS 14 or later. The delivered build is Apple silicon; build on an Intel Mac to target Intel.

## Status

Personal prototype, built and run on one Apple silicon Mac. The acoustic event candidates are heuristics and have not been validated as a stuttering detector; the personal stress model is ridge regression gated by engineering defaults, not a clinical instrument. Test fixtures are synthetic. See [VERIFICATION.md](VERIFICATION.md) and [TEST_REPORT.md](TEST_REPORT.md) for what was actually checked; the logs behind them are in `verification/`.

## Build and launch

From this directory:

```sh
./scripts/build-app.sh
open "dist/Speech & Stress.app"
```

The app is at `/Users/piousvir/Developer/work_4/dist/Speech & Stress.app`. `./scripts/run.sh` builds it if missing and opens it. Building uses Swift Package Manager, the installed macOS SDK, and Apple frameworks. No external Swift packages, server, Python, dataset, model download, or account is required. The compiler can be Command Line Tools; no global `xcode-select` change is made. Swift language mode 5 is explicitly selected under the Swift 6 compiler.

The bundle has a stable identifier (`local.speechstress.mac`), privacy usage descriptions, a generated native icon, and a verified local ad-hoc signature. It is **not** Developer ID signed, notarized, sandboxed, or App Store packaged. Permission grants may need renewing after ad-hoc rebuilds. Launch the `.app`, rather than the bare Swift executable, for predictable privacy identity.

## Record, review, and rate

1. In **Record**, choose a microphone, optionally enable a camera, and enter a title/tags. Refresh devices after connecting hardware. Native OS permissions are requested on Start; the app never requests access at launch. If denied, use Settings → Microphone/Camera privacy. Audio-only sessions work without camera access.
2. Start recording. The red indicator, timer, live audio meter, and Stop & save control show recording state. Camera preview runs during camera recording. Sessions have a one-hour safety limit. Capture/device failures save surviving media as incomplete. Quitting during capture finalizes media; unexpected termination is detected on next launch.
3. During recording, **Rate recent interval** describes the last 30 seconds (or available time since start). If it overlaps the preceding live rating, the existing interval is extended and replaced, with the actual bounds shown in the save message. No duplicated independent targets are created.
4. **Sessions** opens native media playback, a seekable observed-signal chart, candidate review, ratings, and notes. Click an event timestamp or the chart to seek. Event times show hundredths of a second. Confirm, reject, relabel, adjust timing, add, or delete events. Ordinary pause, repetition, prolongation, possible block, and unsure are review labels. Only user review can mark a possible block.
5. Choose **Whole session** or a bounded **Selected interval** when adding stress ratings. Whole-session ratings contribute one example, never one per window. Interval ratings cannot overlap other interval ratings. Edit or delete a rating to correct it. These changes invalidate affected trained models. Whole-session and interval models remain separate.
6. Reanalysis is explicit in the session's More menu. It replaces measurements/unreviewed detections and preserves reviewed events. Models using changed measurements require retraining. Estimates already saved retain their original version.

No sample history is loaded on a fresh install. Two real microphone/camera verification sessions were created during development and tagged `verification`. The camera session contains one saved interval rating; there are **no confirmed events, personal models, or model estimates**. These recordings stay in this Mac's Application Support folder and are not bundled. They can be removed using each session's Delete action if unwanted. Automated synthetic fixtures are confined to temporary test directories and never enter personal history.

## What is measured

- A serial AVFoundation sample-buffer queue writes AAC audio (48 kHz mono) and optional H.264 camera video to `.m4a` or `.mov`. Both modalities use the same captured presentation timestamps. The first microphone sample establishes the origin; expendable video frames may be dropped under pressure. Unsupported input/output combinations fail with a useful message.
- Offline `AVAssetReader` decodes to mono 16 kHz with the platform audio converter. The analyzer processes bounded 20-second waveform chunks, preserving source offsets and discontinuities. It retains 40 ms acoustic frames on a 20 ms hop for review. The small pure Swift linear resampler is independently tested; production decoding uses AVFoundation's converter rather than that fallback.
- Real waveform features include dBFS, clipping fraction, zero-crossing rate, six short-time spectral band values, normalized autocorrelation pitch/periodicity, energy/context speech duration, and pause timing. The speech mask includes unvoiced energy and short gaps, rather than selecting only voiced frames. Silence remains in the observations. A conservative high-level broadband/noise-like indicator is retained; these frames and clipped frames are excluded from usable coverage. The 20th-percentile quiet-level estimate is content-dependent and is **not** a calibrated environmental noise measurement. The speech mask is an acoustic heuristic, not a language recognizer, and may include environmental sounds.
- Baseline candidates include three matching changing spectral trajectories (100–320 ms patterns), sustained stable periodic voice (default ≥1.4 s), and low-energy gaps between speech (default ≥0.8 s). Overlapping candidates of the same type merge. Similarity thresholds are adjustable. Version metadata records actual thresholds and the 20 ms output step. Similarity/periodicity scores are **not probabilities**. Ordinary emphasis, repeated background sounds, and singing can trigger candidates. No baseline block claims are made. This has not been validated as a human stuttering detector.
- Vision processes decoded video near 5 fps on a background actor. With exactly one usable face, it measures eye/mouth aspect ratios and head displacement in face widths per second. Association resets on jumps, multiple faces, or long gaps. Missing camera/landmarks are missing values. Coverage and landmark confidence are stored separately from predictors. Geometry is not muscle tension, emotion, or direct stress measurement; pose and lighting affect it.
- Summaries use explicit 30-second windows and the finer observations. Event rates use **usable speech minutes**. Automatic candidate counts include reviewed/rejected candidates, while confirmed disruption rates exclude ordinary pause and unsure. Counts, usable speech, and coverage accompany the rates. Very short speaking durations produce unstable rates; inspect the denominator.

## Personal-model training

**Calibration** selects a rating granularity and recording setup. Choose **Train & evaluate** to run actual native ridge regression. Models fit five compact audio predictors: speech fraction, pauses per speech minute, mean pause length, level dBFS, and pitch coefficient of variation. No transcript, amplitude-to-stress mapping, pseudo-labels, or predictions-as-labels are used.

Each rating is matched to its exact interval. Examples require ≥20 s duration, ≥5 s usable speech, ≥80% audio coverage, ≤2% clipping, and measurable pitch variation. Intervals with missing required predictors do not receive estimates. Each training session has equal total weight even if it has many interval labels. Scaling is fitted on the training split only; constant features are handled. Ridge strength is fixed at 5, not tuned on held-out labels.

The latest quarter of UTC days is held out **in full**. There must be at least three days, three earlier training sessions, and two later evaluation sessions. No session can cross the split. Reported held-out MAE is duration-weighted and compared with a constant based on the earlier session-weighted rating mean. Models persist ordered feature names, scaling, intercept, weights, ridge strength, training/evaluation rating IDs, session IDs, split date, readiness rules, MAE, and baseline MAE.

Defaults require eight independent usable sessions overall, 600 s of labelled coverage in the **earlier training split**, earlier rating SD ≥1, held-out MAE ≤2.5 points, and at least 10% improvement over the constant baseline. Settings can adjust readiness rules. These are engineering defaults, not clinically established sample requirements or an accuracy guarantee. Insufficient coverage/variation yields **Still calibrating**; failed held-out improvement yields **Not yet predictive**. Recording, annotation review, and descriptive graphs continue in both states.

When enough matched camera-labelled examples exist, a separate fixed audio+camera schema adds mouth movement and head motion. It is compared with audio-only regression fitted on the same labelled subset and split. The combined model is not enabled unless it improves on the paired audio baseline as well as passing the other gates. The app records both evaluations; it does not tune feature selection using held-out labels.

Models are compatible only with the exact microphone ID, camera ID/absence, and analysis version. Device changes start another calibration. New compatible sessions may receive estimates from the latest enabled model for that scope. **Estimate compatible saved recordings** explicitly adds versioned estimates to old sessions. Re-running it does not duplicate the same model/interval. Interval models predict eligible 30 s windows; session models predict one whole-session value. Displayed predictions are clamped to 0–10 and describe reported stress, not probability or clinical state. No model or estimates are supplied on a fresh install.

A held-out split can pass by chance: the adversarial audit observed one pass among ten artificial unrelated-label datasets. This is a small implementation experiment, not a measured clinical false-positive rate. Continue collecting independent ratings and reevaluating; passing the readiness gate does not establish reliable future accuracy. See [TEST_REPORT.md](TEST_REPORT.md) for comparisons with constants, other ridge strengths, and a regression tree.

## Trends

Filter by recent week/month/all time and tag. Compare reported and estimated stress as separate series, with whole-session/interval scope and an explicit estimate version. Other views show candidate rate, confirmed disruption rate, pause fraction, voice level, pitch, mouth variation, or head motion. Select a session point/list row to review it.

Session/day/week plots use points with gaps rather than interpolated all-day traces. Reported/estimated aggregation weights actual interval duration; event rates weight usable speech time; camera aggregates weight covered face time and pitch aggregates weight voiced time. Grouped views show sample counts and usable duration. Versions are never averaged together. Saved estimates remain distinguishable after a later model becomes stale.

## Storage, exports, deletion

Runtime data: `~/Library/Application Support/SpeechStress/`.

- Versioned SQLite database (`PRAGMA user_version=1`) with session, model, and estimate documents, using WAL, transactions, complete-read error checks, and atomic archive/media-file writes where applicable. Media files live separately under `Media/`. A newer database schema is refused rather than overwritten. Dates retain millisecond precision; UTC ISO timestamps are used in exports.
- Settings → Export archive creates JSON plus ratings/events/windows/estimates CSV files with UTC dates, original-media offsets in seconds, units, missing fields, provenance, and versions. Media are not copied into that archive. Notes/tags and raw observations are in JSON. Exported JSON includes personal model artifacts, so keep it private.
- Export confirmed event WAV clips creates actual mono PCM16 16 kHz audio clips and a grouped JSONL manifest with provenance, exact source offsets, and feature vectors. Rejected/unsure events are excluded; ordinary pauses are retained as their own class. This does **not** fine-tune a model in the app. Clips can be longer than three seconds; the optional classifier's contract explicitly uses at most the first three seconds and does not claim finer event localization.
- Retention can remove media older than 7/30/90 days, at launch or explicitly. Measurements/annotations/ratings remain. Reanalysis and clip export need surviving media.
- Deleting one session clears **all models and estimates** before removing its media/annotations, avoiding silently retained deleted training/evaluation material. Deleting models only preserves recordings/annotations. Delete all clears the database content, models/estimates, and files in Media; preferences remain. SQLite secure deletion/checkpointing is enabled, but APFS snapshots/backups and previously exported copies are outside the app's deletion scope.

## Optional supervised speech detector

See [detector/README.md](detector/README.md) for manifest format, provenance, grouped supervised learning, reproducible testing, and verified Core ML export. No learned weights or third-party audio are bundled. `SpeechEventDetecting` is the replaceable native detector boundary; `ClipFeatureEncoder` defines the optional 22-feature clip contract. A schema-validating `CoreMLClipDetector` adapter is provided and can be injected into `SessionAnalyzer`; enabling externally trained weights requires independent human-speech evaluation; the baseline remains the shipping detector. The optional classifier is a compact regularized multinomial linear model, not a fine-tuned neural network.

## Tests and verification

The adversarial follow-up reproduced and repaired eight defects. The expanded suite has 52 Swift and 12 Python tests, with complete Swift runs under AddressSanitizer and ThreadSanitizer. See [TEST_REPORT.md](TEST_REPORT.md) for failing-before logs, real-data results, model comparisons, and exact limitations. Run `./scripts/audit.sh --coreml --sanitizers --real-data "/path/to/SpeechStress"` to repeat the complete audit against an isolated snapshot; omit real data for a synthetic-only run.

```sh
./scripts/test.sh
python3 -m unittest discover -s detector -v
# Optional exporter / cross-language parity:
python3 -m venv .venv-detector
.venv-detector/bin/python -m pip install -r detector/requirements.txt
SPEECHSTRESS_PARITY_DIR=/tmp/speechstress-parity ./scripts/test.sh --filter NativeTests.testRealAudioDecodeResamplingAnalysisAndReviewedWAVExport
SPEECHSTRESS_PARITY_DIR=/tmp/speechstress-parity .venv-detector/bin/python -m unittest discover -s detector -v
```

On the implementation machine, Command Line Tools Swift 6.3.2 builds the app. XCTest is absent from Command Line Tools, so the test script uses installed Xcode 26.6 / Swift 6.3.3 with per-command `DEVELOPER_DIR` and a separate `.build-tests` directory. It never changes `xcode-select`. Full Xcode/XCTest is needed to run these tests on a machine whose Command Line Tools lack XCTest, but not to build/run the app.

Tests cover waveform-derived features and detector behavior, resampling, timestamp/window boundaries, overlap deduplication, speaking-time denominators, annotation corrections, SQLite persistence/recovery/retention, missing sensors, exact rating intervals, native ridge fitting/scaling/serialization, held-out isolation, readiness, paired camera evaluation, exports, versioned estimates, deletion invalidation, real AVFoundation WAV decoding, real reviewed-WAV export, native AppKit player construction, and Vision no-face behavior. Fixtures are explicitly synthetic and are not accuracy evidence on human stuttering or personal stress. Live microphone and camera recording, saved replay, real-face features, and native charts were also observed in the packaged app. See [VERIFICATION.md](VERIFICATION.md) for actual results and remaining limitations.

## Architecture

- `SpeechStressCore`: Codable domain, deterministic `AudioFeatureExtractor`, replaceable `SpeechEventDetector`, `WindowAggregator`, `CalibrationTrainer`, `PersonalStressPredictor`, SQLite `RecordingStore` actor, CSV/JSON `ExportService`, optional clip feature contract.
- `SpeechStressApp`: SwiftUI/Charts screens, AppKit player bridge, serial `CaptureService`/AVAssetWriter, `FaceFeatureExtractor`/Vision, `SessionAnalyzer` actor, `ReviewedClipExporter` actor, and main-actor state coordinating background work. A capture session and writer share a serial queue. Decoding, Vision, training, and database work run away from the main actor; video analysis is offline, avoiding unbounded live inference queues. Analysis memory contains bounded waveform chunks plus the finer observations for the one-hour maximum session.
- `scripts`: Command Line Tools package build, app-bundle assembly, local signing, generated icon, launch, and test commands.
- `detector`: optional NumPy supervised clip classifier, grouped evaluation, native feature parity tests, and Core ML export.

No cloud sync, system audio, clinical diagnosis, all-day surveillance, accounts, App Store submission, or foundation-model training is included.
