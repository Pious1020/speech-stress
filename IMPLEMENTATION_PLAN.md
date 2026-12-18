# Speech & Stress — native macOS v1

## Objective

Build a complete local-first macOS app for one person to record camera/microphone sessions, review speech-disruption candidates, supply stress ratings, train a small personal predictor, and graph observed and estimated signals over time. Working name: Speech & Stress. Make reasonable design decisions and finish the implementation without routine clarification questions or milestone approval pauses.

This document is a build specification, not a request to stop after planning. Read applicable AGENTS.md instructions and relevant skills, then implement, build, test, package, and document the result.

## Environment and architecture

- Workspace: /Users/piousvir/Developer/work_4. It was empty before this plan was written.
- Observed toolchain: arm64 Mac, Swift 6.3.2. The active developer directory is CommandLineTools; xcodebuild currently requires selecting full Xcode. Inspect available installations before choosing the build route, but do not globally change xcode-select or install Xcode.
- Prefer Swift Package Manager with a native SwiftUI executable targeting macOS 14+, plus a script that builds a real .app bundle. Use Apple frameworks and avoid unnecessary external packages. Do not make full Xcode a requirement if the available compiler can build the app.
- SwiftUI: application shell, recording screen, review timeline, calibration, settings. Swift Charts: graphs. AVFoundation: synchronized camera/microphone sample buffers, recording and replay. Vision: facial landmarks. Accelerate: audio math and regression if helpful. SQLite3: persistent metadata and time series. Store media as separate files in Application Support.
- Use explicit, separable services: CaptureService, RecordingStore, AudioFeatureExtractor, SpeechEventDetector, FaceFeatureExtractor, SessionAnalyzer, CalibrationTrainer, PersonalStressPredictor, and repository/export services. These are boundaries, not a mandate for excessive abstraction.
- Capture, disk I/O, feature analysis, and training must not block the UI. Use bounded queues; drop expendable video-analysis frames under load rather than growing memory without bounds. Keep captured timestamps as the synchronization source.
- No server, cloud account, API key, or subscription is needed. No recurring automation, external messaging, or deployment is part of this task.

## User experience

Use a calm, polished native interface, sensible empty states, accessible contrast, and clear units. A sidebar with Record, Sessions, Trends, and Calibration is sufficient. Keep implementation terminology out of ordinary controls.

### Recording

- Enumerate microphones/cameras and allow selection. Ask for native OS permissions when needed. Handle denial, unavailable devices, disconnections, app termination, and microphone-only sessions.
- Show camera preview, audio-level meter, elapsed duration, Start/Stop, and an obvious active-recording indicator.
- Capture both modalities with AVFoundation and a shared timestamp basis. A recorded movie is acceptable when camera is enabled; support an audio-only artifact otherwise. Check supported configurations rather than assuming outputs can be combined.
- Initial target settings: modest video resolution and 24–30 fps recording, with landmark analysis sampled around 5–10 fps. Audio analysis resamples to the rate needed by its algorithm/model. Values are implementation choices and should be adjusted based on measured behavior.
- Allow a session title, tags, an optional session-level 0–10 stress rating, and timestamped ratings for a defined recent interval. Store the interval a rating actually describes. A whole-session rating must never be duplicated across every minute as independent ground truth.
- Starting a fresh install must not require calibration, sample data, or a model download.

### Session review

- Replay saved media with a synchronized timeline and charts. Clicking a timeline position seeks playback.
- Display speech-disruption candidates and their source, type when justified, timestamps, and review state. Let the user confirm, reject, relabel, add, adjust, and delete events. Include ordinary pause, repetition, prolongation, possible block, and unsure as review labels.
- Allow stress ratings to be added or corrected with clear interval selection, and tags/notes to be edited.
- Keep raw observations, user annotations, and model outputs distinguishable. Correcting an annotation must update derived summaries.
- No artificial or random stress readings. Calibration/model absence is a useful explicit state, not an error.

### Trends

- Show within-session and multi-day/week graphs of reported stress and available estimated stress as separate series. Also offer reviewed event rates, candidate rates, pause features, voice features, and camera features.
- Label event rates accurately: automatic candidates are not confirmed stutters. Normalize rates by usable speaking time, with sensible behavior when no speech is present.
- Filter by date and tags. Selecting a session/point opens the relevant review view where possible.
- Show gaps for missing data and bad-quality periods; do not interpolate an all-day stress trace from a few sessions. Include sample counts/usable duration when aggregating and avoid an unweighted average of differently sized intervals.
- Preserve model-version distinctions. Reanalysis is explicit and should not silently rewrite historical estimates or produce fake longitudinal changes.

## Analysis pipeline

### Audio observations and speech events

Implement real waveform-derived features: level, clipping/noise quality indicators, voiced/speech duration, pause timing, and pitch summaries during usable voiced audio. Distinguish speech detection from voiced-only detection; preserve unvoiced speech and context around silence. Do not discard silence before block analysis. If a feature cannot be measured robustly, omit it and describe that limit rather than invent values. Do not call amplitude variation 'stress' or silence a confirmed block.

Use overlapping short windows where suitable for detection, then merge overlapping candidates so one event is not counted repeatedly. Review timestamps must refer to the original media. Log detector/model versions and actual output granularity; a three-second clip label is not precise event localization.

Implement an honest baseline SpeechEventDetector that finds a narrowly defined set of acoustic candidates, such as repeated acoustic patterns and sustained voiced segments. Expose conservative thresholds and confidence/source metadata. Heuristics must be labelled as candidates; omit block claims unsupported by a model or user review. A stub that emits no events, an amplitude-only 'stutter score,' fabricated probabilities, or hard-coded sample detections does not satisfy this requirement.

Provide a clean interface for replacing the baseline with a learned detector. If a suitable licensed model is genuinely available, evaluate it and integrate it only after verifying its input/output contract and on-device performance. The baseline must remain functional without downloaded weights.

Provide a practical optional Python training/export workflow for supervised speech-event detection using annotated clips, with a documented manifest format, grouped train/evaluation splits, a compact model, and Core ML export if that model is supported. A small smoke fixture may verify plumbing, but it is not evidence of accuracy. Do not make installation of Python or a long model-training run necessary to launch the native app. User-reviewed local event clips should be exportable for later training. Initial personal correction affects the annotation-backed summaries; do not claim it fine-tunes a neural network unless that path actually runs.

SEP-28k is a reference dataset, not a supplied pretrained detector. Its annotations use three-second clips, and its data is noncommercial with underlying audio rights retained by owners. Do not silently bundle it, ship weights with unclear provenance, or download the approximately 32 GB raw collection. Document optional acquisition, provenance, and license requirements. References:
- https://github.com/apple-aiml-research/ml-stuttering-events-dataset
- https://arxiv.org/abs/2102.12394

### Camera observations

Use Vision landmarks to derive a small reproducible set of geometric features, such as normalized eye opening, normalized mouth opening/movement, and face/head movement. Implement tracking or association appropriate for the single-user case; handle multiple faces conservatively. Normalize for face size and coordinate conventions. Track face coverage and tracking quality.

Treat these as candidate predictors, not direct measurements of muscle tension, emotion, or stress. Ignore unusable frames. Camera absence must be represented as missing data rather than zeros or a high-stress condition.

### Window summaries

Aggregate observations into explicit windows, initially 30–60 seconds where sufficient usable data exists. Store time bounds, feature values, modality availability, and quality. Retain the finer observations necessary for review. Define a compact initial stress feature set; avoid hundreds of predictors with a handful of personal labels.

## Personal stress model

There are two learning tasks: identifying speech events and predicting the user's reported stress. Keep their labels, training status, and evaluation separate.

Implement a regularized linear regression (ridge) in native code for personal stress prediction. Use only real user ratings as training targets. Fit normalization on training data only, handle constant features, explicitly handle unavailable modalities, and persist the scaler, ordered feature schema, intercept, weights, training IDs, model version, and evaluation results. Keep the initial predictor compact. Clamp displayed predictions to the 0–10 rating scale, but do not call them probabilities or diagnostic measurements.

Match features to each rating's actual time bounds. Whole-session labels train session-level prediction; interval ratings train interval-level prediction. Do not mix those granularities silently. Unrated data may support descriptive baseline statistics but cannot become labelled training data. Do not train on predictions as though the user supplied them.

Evaluate on later, entirely held-out sessions/days; overlapping windows and correlated labels from one session must not cross the split. Training-only preprocessing, feature selection, and tuning must not inspect held-out labels. Report held-out mean absolute error and compare against a constant prediction based on training-set mean. Compare audio-only versus audio-plus-camera only when the available labelled data supports it. Use a documented policy for microphone/camera configuration changes and invalidate or flag incompatible models.

Implement configurable readiness rules based on independent sessions, labelled coverage, rating variation, usable modality coverage, and held-out performance. Explain that thresholds are engineering defaults, not clinically established sample requirements. Insufficient data or no improvement over the simple baseline must result in 'still calibrating' or 'not yet predictive,' while recording/review/trends continue to work. Avoid guaranteed accuracy, a fixed number of days that guarantees readiness, and fabricated certainty percentages. Show data quality and evaluation evidence separately from predicted stress.

Explicit retraining should use corrected labels and produce a new version. Record which historical estimates belong to which model. Demonstrate the full training/prediction lifecycle in tests with clearly synthetic fixtures, never mixed into personal history.

## Persistence, privacy, and exports

- Version the database schema. Persist sessions, media references, observations/windows, annotations, interval/session ratings, tags, model artifacts/versions, and versioned estimates.
- Use Application Support for runtime data; keep user recordings out of the source repository. Use atomic writes and transactions where necessary. Interrupted recording should recover cleanly or be labelled incomplete.
- Settings: media retention, deletion of one session/all personal data, export, and capture/analysis settings. Explain what deletion does to model artifacts and ensure model deletion/retraining does not retain deleted training material silently.
- Export CSV/JSON with timestamps, time zone offsets or UTC convention, units, missing values, event provenance, and model versions. Provide a reviewed-clip manifest for optional detector training.
- Preserve permissions and signing behavior through a real app bundle with stable bundle identifier and Info.plist usage descriptions. Use appropriate sandbox entitlements only if enabling the sandbox; do not add capabilities blindly. A local ad-hoc signature is acceptable if supported. Do not claim Developer ID signing, notarization, or App Store readiness.

## Execution sequence

1. Inspect toolchain and applicable instructions. Scaffold the package, UI, SQLite storage, and .app build/run scripts. Compile immediately.
2. Finish real synchronized recording, permission handling, persistence, replay, ratings, and deletion.
3. Add deterministic waveform and face feature extraction, baseline speech candidates, and complete annotation review.
4. Add aggregation, charts, filters, exports, and quality/missing-data behavior.
5. Implement actual personal regression training, held-out evaluation, readiness gating, model versioning, and prediction.
6. Complete the optional detector training/export path and provenance documentation. Integrate any verified usable model only if available without derailing the working native app.
7. Run meaningful tests and smoke checks, fix issues, package the .app, and write exact run and usage instructions.

These are autonomous work stages, not approval checkpoints. Continue through all stages. If blocked by OS permission UI or unavailable hardware, finish independent work and report precisely which live checks remain.

## Verification and definition of done

- A fresh checkout can build through a documented command, and a bundled .app exists in a predictable output location. Report the actual build command and artifact path.
- Native screens and navigation are complete; real media capture/replay is implemented, not simulated. Do not claim manual microphone/camera validation unless it was actually observed.
- Tests cover timestamp/window alignment, sample-rate conversion as applicable, overlap deduplication, rate denominators, annotation correction, persistence, missing camera/audio, ridge training and serialization, held-out split isolation, readiness behavior, exports, and model versions. Prioritize meaningful correctness; avoid tests that merely mirror trivial code.
- Deterministic audio fixtures exercise features and the baseline event detector. Distinguish algorithm behavior tests from validation on human stuttering.
- Run a real Swift build/test and package build. Inspect the app UI through available computer-use tools when possible. If live sensor access needs a human OS permission click, record the exact remaining check rather than substituting fake data.
- Optional demonstration fixtures are explicitly marked and isolated, with a way to remove them. Never populate a new install with fake personal history.
- README covers setup, running, permissions, recording/review, rating intervals, calibration/readiness, exports/deletion, model limitations/provenance, and optional detector training. Include a concise architecture description.
- Finish with completed capabilities, build/test results, the app path and launch command, and only concrete outstanding limitations. No 'shall I continue?' ending. Do not claim scientific validation or a calibrated model before personal data exists.

## Out of scope

Multi-user accounts, cloud sync, meeting bots, system-audio capture, Apple Watch integration, clinical diagnosis, guaranteed physiological stress measurement, continuous all-day background monitoring, App Store submission, and training a large foundation model. Build focused session recording first.

## Apple references

- Capture: https://sosumi.ai/documentation/avfoundation/setting-up-a-capture-session
- Landmark detection: https://sosumi.ai/documentation/vision/vndetectfacelandmarksrequest
- Core ML: https://sosumi.ai/documentation/coreml

Check current primary documentation for exact APIs as needed. Use the relevant Apple documentation skill if available.
