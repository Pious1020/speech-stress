# Adversarial testing — October 26, 2026

The first verification pass missed real defects. This follow-up reproduced eight defects, fixed them, retained regression tests, and rebuilt the application. Passing these tests establishes the listed engineering behaviors; it does not establish reliable stress prediction or human-stuttering detection.

## Defects reproduced and fixed

| Reproduction | Before | Corrected behavior |
|---|---|---|
| Change only stored face observations after training | Model remained valid | Changes to face/audio measurements, duration, recording setup, status, or labels invalidate affected models; historical estimates retain their version |
| Append two estimates with different IDs for the same model/session/interval in one batch | Two copies persisted | The batch is idempotent, including duplicates inside it |
| Predict with nonfinite weights, zero scales, or malformed scaler dimensions | A plausible `0` could be returned; short arrays could crash | Invalid models/overflow return no estimate; invalid regression matrices/settings are rejected |
| Speech/silence observations separated by 99 seconds of missing audio | Two disconnected pieces of silence became one completed pause | A missing span resets pause context |
| Float waveform containing NaN/infinity | Invalid frames could remain usable | Affected frames are finite serialized observations marked unusable, with missing pitch |
| Repeated chirps in a clip shorter than one second | Detector skipped every short pattern | The loop admits the actual minimum pattern length and handles exact end boundaries |
| Same clip measurements with a speech mask inherited from a different recording context | Training/inference clip vectors differed | The clip encoder derives its own mask; reviewed-clip manifests are measured from exported PCM; the contract is now `clip-acoustic-1.1` and old weights are rejected |
| Sweep tones across the declared pitch range | 60 Hz was omitted; 400 Hz became 200 Hz | Endpoints participate in peak selection in both Swift and Python |

Failing evidence is retained in `verification/adversarial-before.log`, `verification/clip-contract-before.log`, and `verification/pitch-before.log`. Additional hardening rejects unsafe media filenames, invalid learned-model metadata/output shapes, nonfinite clip vectors, and zero-step Python training. Python feature extraction reads only the first three seconds required by its contract.

The analysis version is now `acoustic-1.1/vision-1.0`. Existing recordings/estimates are not silently reanalyzed. Explicit reanalysis uses the updated version and requires compatible calibration.

## Final automated checks

- **52 Swift tests passed, zero failures**, using release optimization.
- **52 tests passed under AddressSanitizer**, with no reported memory-access errors. Leak detection was disabled because this run exercises Apple framework caches; this is not a leak-free certification.
- **52 tests passed under ThreadSanitizer**, with no reported data races.
- **12 Python tests passed**, including three-class optimization, held-out isolation, invalid manifests, format/quality cases, 100 random Core ML/NumPy inference comparisons, and Swift/Python feature parity.
- Release package build and strict code-signature verification passed. Version **1.0.1, build 2** is packaged as an arm64 `.app`. The ZIP was extracted into another temporary directory; its executable permission, version, and signature also passed verification.

Coverage includes randomized interval partitions, timestamp conservation, overlap deduplication, pitch sweeps, silence/noise/clipping/nonfinite samples, 8/44.1/48/96 kHz and mono/stereo decoding, the 20-second processing boundary, missing/corrupt/truncated media, cancellation, annotation preservation, missing camera, real Vision requests, and actual WAV export.

Persistence checks include 64 concurrent saves and reopen, deliberately corrupt JSON, newer-schema refusal, interrupted-session recovery, retention/deletion, model invalidation, repeated estimates, and an injected SQLite write failure that rolls back the entire estimate batch and permits a successful retry.

The app coordinator itself was exercised through load → train → persist → predict → correct → invalidate → retrain → delete, in an isolated store. A one-hour observation fixture used **180,000 frames**, produced 120 summary windows, and completed detection/aggregation with finite values. This is accelerated analysis of synthetic observations, not a one-hour live camera endurance test.

## Real data and interface checks

The two existing recordings were copied with a SQLite backup into a private temporary audit directory. Original media were read-only sources; no synthetic ratings or models were added to normal history.

| Recording | Duration | Audio observations | Audio coverage | Face observations / coverage |
|---|---:|---:|---:|---:|
| Camera + microphone | 146.19 s | 7,295 | 99.8% | 731 / 98.5% |
| Microphone only | 4.43 s analyzed | 220 | 99.4% | Missing, as expected |

Reanalysis preserved the real rating and original-media bounds. One rated interval correctly remained insufficient to train a personal model.

In a separate explicitly synthetic UI store, native controls trained on 32 sessions, persisted a model, generated 32 estimates, graphed 64 reported/estimated observations as separate series, opened a session from Trends, saved a manually reviewed event, updated the confirmed rate, and invalidated the model after a rating correction. Those fixtures were never inserted into normal history or packaged into the app.

A new live microphone recording in that isolated store was deliberately interrupted with Quit. The app finalized a playable **21.85 s AAC container**, saved the session as **incomplete**, and recorded the reason: “App closed during recording. Media was finalized.” Restart recovery and review were checked after repackaging.

After restart, native playback visibly advanced. Explicit analysis produced real observations and six unreviewed pause candidates while retaining the incomplete status and failure explanation. SHA-256 comparison of the original session/model/estimate documents against the pre-audit snapshot confirmed that normal history was unchanged: two sessions, zero personal models, zero estimates.

The private copied recordings and the isolated UI fixture store were removed after verification. The retained `verification/` logs contain summaries and synthetic model metrics, not recorded media or a synthetic personal history.

## Model comparisons

Eighty artificial datasets, each with 24 earlier training sessions and 8 later evaluation sessions, exercise eight scenarios across ten fixed seeds. Camera scenarios produce separate audio and audio+camera artifacts: **100 native model evaluations** in total. The comparisons use a constant, unregularized least squares, ridge strengths 0.1/1/5/20/100, and a two-leaf regression tree. All fitting and tree threshold selection use earlier training rows only. Production remains the specification's fixed ridge strength 5; held-out comparisons do not select production parameters.

An independent NumPy solution matches native ridge held-out MAE to within **8.9 × 10⁻¹⁶** in these fixtures.

| Synthetic scenario | Schema | Constant MAE | Native ridge MAE | Tree MAE | Native models enabled |
|---|---|---:|---:|---:|---:|
| Linear signal | Audio | 2.064 | 0.356 | 1.064 | 10/10 |
| Unrelated random labels | Audio | 2.202 | 2.242 | 2.279 | **1/10** |
| Relationship reverses on later days | Audio | 2.192 | 3.880 | 4.149 | 0/10 |
| Constant ratings | Audio | 0 | 0 | 0 | 0/10 |
| Information present only in camera | Audio | 2.064 | 2.064 | 2.064 | 0/10 |
| Information present only in camera | Audio + camera | 2.064 | 0.356 | 1.064 | 10/10 |
| Camera adds no information | Audio + camera | 2.064 | 0.356 | 1.064 | 0/10; audio models remain usable |
| Step-shaped relationship | Audio | 3.917 | 1.670 | 0.100 | 10/10 |
| Nonlinear periodic relationship | Audio | 2.484 | 2.515 | 2.268 | 0/10 |

**A readiness gate can pass noise by chance.** One of ten unrelated-label fixtures passed this split's engineering thresholds. Ten fixtures do not estimate a general false-positive rate. This finding is documented in Calibration; passing a split is not a guarantee of future accuracy. More independent real ratings and prospective evaluation are needed. Repeatedly trying models or lowering thresholds until one passes would further bias that evidence.

The tree handles the artificial step better, while ridge handles the artificial linear relationship better. These constructed examples do not determine which model is best for this person's real stress. The complete strengths, seeds, and metrics are in `verification/model-comparison.json`.

## Reproduce

Full Xcode provides XCTest; the app itself builds with Command Line Tools. Optional detector checks need NumPy and Core ML Tools installed in `.venv-detector` (see `detector/README.md`). No datasets or pretrained weights are downloaded.

```sh
./scripts/audit.sh --coreml --sanitizers \
  --real-data "/Users/piousvir/Library/Application Support/SpeechStress"
```

Omit `--real-data` to test synthetic data only. The script prints a new private temporary directory containing fixture models, logs, comparisons, and any copied real media. Remove that directory when finished. Use `SPEECHSTRESS_PYTHON` to select another Python environment. The normal app data directory is never used as the test store.

## Remaining limits

- There is still no independently validated human speech-event model or calibrated personal stress model. The actual real rating count remains insufficient; normal history contains no invented stress estimates.
- Only the available Mac and selected devices were used. Physical disconnection, permission revocation, abrupt power loss, prolonged thermal pressure/disk exhaustion, and a full hour of live camera capture have not all been manually exercised. Simulated write failure/recovery is covered.
- A passing sanitizer run does not prove absence of every race, leak, or native framework defect. Human annotation accuracy, changing environments, pose/lighting, and future distribution shift remain unvalidated.
- The bundle is arm64, locally ad-hoc signed, and unnotarized. Intel and all supported macOS versions were not tested.
