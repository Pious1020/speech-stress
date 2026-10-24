# Optional supervised speech-event clip classifier

This workflow trains a compact **regularized multinomial linear classifier** on 22 real acoustic features from annotated clips. It is separate from personal-stress regression. It runs on local data; it has no download or dataset acquisition step. User corrections in the macOS app affect reviewed summaries immediately but do not fine-tune this classifier or a neural network.

The native app ships the honest acoustic candidate baseline. No trained detector weights have been supplied, licensed, or validated on independent human stuttering, so an optional exported model is not automatically activated in the app. `SpeechEventDetecting` is the replacement boundary. The provided `CoreMLClipDetector` validates exported schema/metadata, fingerprints weights, and can be passed as `SessionAnalyzer(detector: ...)`. It is deliberately not activated by the app UI. A learned adapter must honor the contract below, log its model version, report full clip bounds as candidate bounds, and keep review state unconfirmed. Do not claim precise event timing from a clip classifier.

## Setup

The app itself requires none of these Python dependencies.

```sh
python3 -m venv .venv-detector
.venv-detector/bin/python -m pip install -r detector/requirements.txt
.venv-detector/bin/python detector/train.py /path/to/manifest.jsonl --output /path/to/output --coreml
```

`numpy` is sufficient for training and JSON output; omit `--coreml` if Core ML Tools is unavailable. Core ML export was exercised with Python 3.13, NumPy 2.4.6 and Core ML Tools 9.0 on macOS/arm64. The native Core ML compiler and prediction runtime are used to verify exported numerical parity. A system scikit-learn version warning from Core ML Tools' unrelated converter is harmless; this exporter does not use scikit-learn or PyTorch.

## Manifest

UTF-8 JSON Lines, one reviewed clip per line; paths are relative to the manifest directory:

```json
{"path":"clips/001.wav","group":"person1-session1","label":"repetition","licence":"Private local recording, consent obtained"}
{"path":"clips/002.wav","group":"person1-session2","label":"fluent","licence":"Private local recording, consent obtained"}
```

Allowed single labels: `fluent`, `ordinary_pause`, `repetition`, `prolongation`, `possible_block`. Unsure labels are refused. Multi-label data such as SEP-28k must be deliberately curated into a compatible task; do not collapse conflicting annotators into invented certainty. A possible-block review label is still an annotation, not a verified diagnosis.

Use Settings → **Export confirmed event WAV clips** to export actual PCM16 mono 16 kHz WAV files, source offsets, session/event IDs, provenance/version, label, and optional native feature vectors (`feature_version: clip-acoustic-1.1`, `features: [22 numbers]`). The vectors are recomputed from the exported PCM, using a threshold local to the clip. Version 1.1 fixes dependence on the surrounding recording; old weights must be retrained. Rejected/unsure events are excluded. Ordinary pauses provide one negative class; also curate fluent examples rather than training on positive events alone. The script checks at least two classes and at least four independent groups, but these minimums only verify plumbing and are not sufficient evidence of accuracy.

For local personal data, group by independent recording session. For public or multi-speaker data, group by speaker/show/episode as appropriate; use the broadest correlated source group. Adjacent/overlapping clips and duplicates must remain together. Audit group identity and consent before training. Do not spread one episode or speaker across splits merely by changing its string group ID.

## Input/feature contract

- At most the first **3 seconds** of a clip, mono 16 kHz, PCM16 WAV. Longer clips exported by the app are intentionally truncated for this task. This is **clip-level classification**, with no precision beyond the entire clip's time bounds.
- With native feature vectors supplied, `train.py` consumes them directly. They describe fine observations whose starts fall in the selected first-three-second interval, using the recording's noise/context decisions. If preparing independent WAV data, the Python extractor computes its own clip-local noise/context decisions; keep this preprocessing policy consistent across train/evaluation/inference. Native-vs-Python waveform parity is tested on a deterministic fixture.
- Without supplied features, the script computes the corresponding waveform statistics: 40 ms Hann/mean-centered frames at 20 ms intervals; six spectral frequencies (250/500/1000/2000/3000/4000 Hz), normalized autocorrelation pitch, energy/context speech mask, noise-like rejection, clipping, zero crossing, and longest pause. The 22 ordered features are listed in `detector.json` and `ClipFeatureEncoder.names`. Pitch zeros here have an explicit voiced-availability fraction; the personal-stress predictor instead rejects examples missing required pitch.
- Native recording analysis uses the AVFoundation audio converter. For external WAV data, prefer high-quality resampling before training, for example `ffmpeg -i input.wav -ar 16000 -ac 1 -c:a pcm_s16le output.wav`. The Python fallback interpolation is convenience plumbing, not an anti-aliasing resampler.
- Features are normalized using training rows only, constant/near-constant features use fixed unit-appropriate scale floors to avoid quantization-noise amplification and unstable folded weights, and each training group receives equal total weight. The classifier uses fixed gradient descent and fixed L2 regularization. No test-label tuning or label-based split search occurs.

## Evaluation and output

Groups are deterministically ordered by SHA-256 of their group ID; the last quarter is held out in full. There are at least four independent groups. Training must contain every declared class; missing classes fail with a request to collect more groups. The split is not repeatedly searched using held-out labels. A held-out class can be absent; it is explicitly listed rather than reporting unsupported per-class accuracy.

Output:

- `detector.json`: version/schema, ordered features, class order, training-only scaling, learned weights/intercept, source-manifest hash, and held-out evidence.
- `evaluation.json`: confusion matrix, per-class F1, held-out clip accuracy, majority-class baseline, and exact train/test groups and counts. The dataset may be imbalanced; inspect class evidence rather than trusting aggregate accuracy.
- Optional `SpeechClipDetector.mlmodel`: Core ML neural-network container holding a compact linear layer and softmax. Input `clip_features` is a 22-element float array; output `clip_scores` is one score per class in metadata order. Scaling is folded into the learned layer. Scores are **uncalibrated**, not reliable event probabilities. Export verifies both centered and non-centered predictions against the NumPy model before saving the model.

No quality/accuracy gate automatically activates an exported detector. Evaluate it on genuinely independent human recordings, false-positive rates, class sensitivity, timing granularity, and local CPU/memory performance before enabling a native adapter. Keep the baseline available without downloaded weights.

## Smoke tests

```sh
.venv-detector/bin/python -m unittest discover -s detector -v
```

This uses tiny, clearly synthetic WAV fixtures in temporary directories. It verifies actual feature extraction, supervised optimization, grouped split isolation, JSON serialization, and Core ML export/native prediction parity. These fixtures provide **no evidence of speech-disruption detection accuracy**.

For native/Python feature parity, first run the native media test with a fresh temporary parity directory, then pass the same directory to Python:

```sh
SPEECHSTRESS_PARITY_DIR=/tmp/speechstress-parity ./scripts/test.sh --filter NativeTests.testRealAudioDecodeResamplingAnalysisAndReviewedWAVExport
SPEECHSTRESS_PARITY_DIR=/tmp/speechstress-parity .venv-detector/bin/python -m unittest discover -s detector -v
```

## SEP-28k reference and licensing

[Apple's SEP-28k repository](https://github.com/apple-aiml-research/ml-stuttering-events-dataset) and [the research paper](https://arxiv.org/abs/2102.12394) describe three-second clip annotations, **not a supplied pretrained detector**. The dataset is CC BY-NC 4.0 and original podcast audio rights remain with the owners. The raw audio collection is about 32 GB. None of the dataset, podcast audio, or unverified weights are bundled or downloaded here.

If you choose to use it, read the repository's current license/README, obtain the underlying audio lawfully and only as needed, keep attribution and consent/provenance records, respect noncommercial restrictions and underlying rights, retain show/episode/speaker groups, and curate noisy/multiple annotations explicitly. The existence of public URLs is not a general license to ship audio or derived weights.

Core ML builder/runtime references: [Apple Core ML Tools](https://apple.github.io/coremltools/), [NeuralNetworkBuilder API](https://apple.github.io/coremltools/source/coremltools.models.neural_network.html). No accuracy or clinical validation claim is made.
