#!/usr/bin/env python3
"""Small supervised clip classifier. Local files only; no automatic downloads.

Input: reviewed manifest.jsonl from the macOS app or matching manually annotated WAV clips.
Output: scaled regularized multinomial regression, held-out group metrics and optional Core ML.
This is a separate model from the native personal-stress ridge model.
"""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import wave
import numpy as np

VERSION = "clip-acoustic-1.1"
NAMES = ["levelMeanDb", "levelSDDb", "clippingMean", "zcrMean", "zcrSD", "speechFraction", "voicedFraction", "pitchMeanHz", "pitchCV", "longestPauseSeconds"] + [f"bandMean{i}" for i in range(6)] + [f"bandSD{i}" for i in range(6)]
LABELS = ["ordinary_pause", "fluent", "repetition", "prolongation", "possible_block"]


def features(path: Path) -> np.ndarray:
    """Port of native 16 kHz AudioFeatureExtractor/ClipFeatureEncoder for ≤3 s clips."""
    with wave.open(str(path)) as wav:
        if wav.getsampwidth() != 2:
            raise ValueError(f"{path}: use PCM16 WAV")
        rate, channels = wav.getframerate(), wav.getnchannels()
        pcm = np.frombuffer(wav.readframes(min(wav.getnframes(),rate*3)), dtype="<i2").astype(np.float64) / 32768
    pcm = pcm.reshape(-1, channels).mean(axis=1)
    if rate != 16000:
        # Optional data preparation should use ffmpeg/sox high-quality resampling for production datasets.
        count = int(len(pcm) * 16000 / rate)
        pcm = np.interp(np.arange(count) * rate / 16000, np.arange(len(pcm)), pcm)
    pcm = pcm[:48000]
    if len(pcm) < 640:
        raise ValueError(f"{path}: need at least 40 ms of audio")
    frames = np.lib.stride_tricks.sliding_window_view(pcm, 640)[::320]
    y = frames - frames.mean(axis=1, keepdims=True)
    db = np.maximum(-120, 10*np.log10(np.maximum(1e-12, (y*y).mean(axis=1))))
    clipping = (np.abs(frames) >= .995).mean(axis=1)
    zcr = ((y[:, 1:] >= 0) != (y[:, :-1] >= 0)).sum(axis=1)/640
    hann = .5-.5*np.cos(2*np.pi*np.arange(640)/639)
    frequencies = np.array([250,500,1000,2000,3000,4000])
    transform = np.exp(-2j*np.pi*frequencies[:,None]*np.arange(640)[None,:]/16000)
    bands = np.log1p(np.abs((y*hann)@transform.T)**2*1000)
    pitches = np.full(len(frames), np.nan)
    for index, row in enumerate(y):
        if db[index] <= -60 or clipping[index] >= .05:
            continue
        values = []
        for lag in range(40,268,2):
            a,b = row[:-lag],row[lag:]
            values.append(float(a@b / np.sqrt(max(1e-16,(a@a)*(b@b)))))
        maximum = max(values)
        if maximum <= .6:
            continue
        for i in range(len(values)):
            if values[i] >= maximum*.95 and (i == 0 or values[i] >= values[i-1]) and (i == len(values)-1 or values[i] > values[i+1]):
                pitches[index] = 16000/(40+2*i)
                break
    floor = np.sort(db)[len(db)//5]
    noise_like = (zcr > .35) & (bands.std(axis=1)/np.maximum(.001,bands.mean(axis=1)) < .25) & (db > -30)
    speech = (db > max(-55,min(-38,floor+9))) & (clipping < .03) & ~noise_like
    original = speech.copy()
    for i in range(len(speech)):
        if not original[i] and db[i] > -65 and original[max(0,i-5):i+1].any() and original[i:min(len(original),i+6)].any():
            speech[i] = True
    run=longest=0.
    for speaking in speech:
        run = 0 if speaking else run+.02
        longest = max(longest,run)
    voiced = pitches[np.isfinite(pitches)]
    mean_pitch = voiced.mean() if len(voiced) else 0
    return np.array([db.mean(),db.std(),clipping.mean(),zcr.mean(),zcr.std(),speech.mean(),len(voiced)/len(speech),mean_pitch,voiced.std()/mean_pitch if mean_pitch else 0,longest,*bands.mean(axis=0),*bands.std(axis=0)],dtype=np.float64)


def load_manifest(path: Path):
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    if not rows:
        raise ValueError("Manifest is empty. Confirm and export events, and include fluent negative examples.")
    output = []
    for row in rows:
        if row.get("label") not in LABELS:
            raise ValueError(f"Unsupported/unsure label: {row.get('label')}")
        if not isinstance(row.get("group"), str) or not row["group"].strip():
            raise ValueError("Every clip needs an independent group (session; speaker/episode for public data).")
        if row.get("feature_version") == VERSION and row.get("features") is not None:
            x = np.asarray(row["features"],dtype=float)
        else:
            clip = (path.parent / row["path"]).resolve()
            x = features(clip)
        if x.shape != (len(NAMES),) or not np.isfinite(x).all():
            raise ValueError("Invalid feature vector")
        output.append((row,x))
    return output


def split_groups(rows):
    groups = sorted({r["group"] for r in rows},key=lambda g:hashlib.sha256(g.encode()).hexdigest())
    if len(groups) < 4:
        raise ValueError("Need at least four independent groups; never split clips from one group.")
    n_test = max(1, len(groups)//4)
    # A fixed hash split; no label-based search or held-out tuning.
    held_out = set(groups[-n_test:])
    train = np.array([i for i,r in enumerate(rows) if r["group"] not in held_out])
    test = np.array([i for i,r in enumerate(rows) if r["group"] in held_out])
    return train,test


def softmax(logits):
    z = logits-logits.max(axis=1,keepdims=True)
    p = np.exp(z)
    return p/p.sum(axis=1,keepdims=True)


def train(manifest: Path, output: Path, steps: int = 1500, coreml: bool = False):
    if not isinstance(steps,int) or steps < 1:
        raise ValueError("Training steps must be a positive integer")
    data = load_manifest(manifest)
    rows, vectors = zip(*data)
    classes = sorted({r["label"] for r in rows})
    if len(classes) < 2:
        raise ValueError("Need at least two reviewed classes, including fluent/pause negatives for useful detection.")
    x = np.stack(vectors)
    y = np.array([classes.index(r["label"]) for r in rows])
    train_idx,test_idx = split_groups(rows)
    if set(y[train_idx]) != set(range(len(classes))):
        raise ValueError("Training split lacks a class. Collect more groups; do not tune the split using held-out labels.")
    means = x[train_idx].mean(axis=0)
    # Fixed engineering floors avoid learning quantization noise and unstable folded Core ML weights.
    scale_floors = np.array([1.,.1,.001,.005,.001,.01,.01,1.,.005,.02]+[.1]*6+[.05]*6)
    scales = np.maximum(x[train_idx].std(axis=0),scale_floors)
    z = (x-means)/scales
    weights = np.zeros((len(NAMES),len(classes)))
    bias = np.zeros(len(classes))
    # Each independent training group contributes the same total weight.
    counts = {g:sum(rows[i]["group"] == g for i in train_idx) for g in {rows[i]["group"] for i in train_idx}}
    sample_weights = np.array([1/counts[rows[i]["group"]] for i in train_idx]); sample_weights /= sample_weights.sum()
    targets = np.eye(len(classes))[y[train_idx]]
    for _ in range(steps):
        delta = (softmax(z[train_idx]@weights+bias)-targets)*sample_weights[:,None]
        weights -= .05*(z[train_idx].T@delta+.01*weights)
        bias -= .05*delta.sum(axis=0)
    prediction = softmax(z[test_idx]@weights+bias).argmax(axis=1)
    confusion = np.zeros((len(classes),len(classes)),dtype=int)
    for truth,predicted in zip(y[test_idx],prediction): confusion[truth,predicted] += 1
    f1 = []
    for i in range(len(classes)):
        tp = confusion[i,i]; denominator = confusion[i,:].sum()+confusion[:,i].sum()
        f1.append(float(2*tp/denominator) if denominator else None)
    baseline = np.bincount(y[train_idx],minlength=len(classes)).argmax()
    metrics = {"held_out_accuracy":float((prediction == y[test_idx]).mean()),"majority_baseline_accuracy":float((y[test_idx] == baseline).mean()),"per_class_f1":dict(zip(classes,f1)),"confusion_true_rows_predicted_columns":confusion.tolist(),"train_groups":sorted({rows[i]["group"] for i in train_idx}),"test_groups":sorted({rows[i]["group"] for i in test_idx}),"train_clips":len(train_idx),"test_clips":len(test_idx),"absent_held_out_classes":[c for i,c in enumerate(classes) if i not in set(y[test_idx])],"evaluation_warning":"Group split tests plumbing; validate on independent human speech before use. Scores are not calibrated probabilities. Clips have no precise event localization."}
    artifact = {"feature_version":VERSION,"feature_names":NAMES,"classes":classes,"means":means.tolist(),"scales":scales.tolist(),"weights":weights.tolist(),"intercept":bias.tolist(),"metrics":metrics,"training_manifest_sha256":hashlib.sha256(manifest.read_bytes()).hexdigest(),"input_contract":f"22 {VERSION} features from at most 3 seconds of 16 kHz mono waveform; no precise event localization"}
    output.mkdir(parents=True,exist_ok=True)
    (output/"detector.json").write_text(json.dumps(artifact,indent=2))
    (output/"evaluation.json").write_text(json.dumps(metrics,indent=2))
    if coreml:
        export_coreml(artifact,output/"SpeechClipDetector.mlmodel")
    return artifact


def export_coreml(artifact, destination):
    import coremltools as ct
    from coremltools.models import datatypes
    from coremltools.models.neural_network import NeuralNetworkBuilder
    weights = np.array(artifact["weights"])
    means,scales = np.array(artifact["means"]),np.array(artifact["scales"])
    raw_weights = (weights/scales[:,None]).T
    raw_bias = np.array(artifact["intercept"])-((means/scales)@weights)
    builder = NeuralNetworkBuilder([("clip_features",datatypes.Array(len(NAMES)))],[("clip_scores",datatypes.Array(len(artifact["classes"])))],disable_rank5_shape_mapping=True)
    builder.add_inner_product(name="linear",W=raw_weights.astype(np.float32),b=raw_bias.astype(np.float32),input_channels=len(NAMES),output_channels=len(artifact["classes"]),has_bias=True,input_name="clip_features",output_name="logits")
    builder.add_softmax_nd(name="scores",input_name="logits",output_name="clip_scores",axis=-1)
    model = ct.models.MLModel(builder.spec,compute_units=ct.ComputeUnit.CPU_ONLY)
    model.short_description = "Optional acoustic clip classifier; uncalibrated scores, no precise event localization."
    model.user_defined_metadata["feature_version"] = VERSION
    model.user_defined_metadata["classes"] = json.dumps(artifact["classes"])
    model.user_defined_metadata["training_manifest_sha256"] = artifact["training_manifest_sha256"]
    # Verify native Core ML numerical agreement on this machine, and record conversion failures honestly.
    x = np.array(artifact["means"],dtype=np.float32)
    actual = np.asarray(model.predict({"clip_features":x})["clip_scores"]).reshape(-1)
    expected = softmax(np.array(artifact["intercept"])[None,:])[0]
    if not np.allclose(actual,expected,atol=1e-4): raise ValueError("Core ML parity check failed")
    probe = (means+scales*np.linspace(-.8,.7,len(NAMES))).astype(np.float32)
    actual = np.asarray(model.predict({"clip_features":probe})["clip_scores"]).reshape(-1)
    expected = softmax((((probe-means)/scales)@weights+np.array(artifact["intercept"]))[None,:])[0]
    if not np.allclose(actual,expected,atol=1e-4): raise ValueError("Core ML scaled-feature parity check failed")
    model.save(str(destination))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest",type=Path)
    parser.add_argument("--output",type=Path,required=True)
    parser.add_argument("--steps",type=int,default=1500)
    parser.add_argument("--coreml",action="store_true")
    args = parser.parse_args()
    if args.steps < 1: parser.error("--steps must be positive")
    result = train(args.manifest,args.output,args.steps,args.coreml)
    print(json.dumps(result["metrics"],indent=2))

if __name__ == "__main__": main()
