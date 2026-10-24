"""Synthetic-only robustness checks. No human recordings or accuracy claims."""
import json
from pathlib import Path
import tempfile
import unittest
import wave
import numpy as np
from train import features, train, split_groups, load_manifest, export_coreml, softmax, VERSION, NAMES


class AdversarialDetectorTests(unittest.TestCase):
    def manifest(self, root):
        rng = np.random.default_rng(412)
        rows=[]
        for group in range(12):
            for label in ["fluent","repetition","prolongation"]:
                vector = rng.normal(0, .02, 22)
                vector[["fluent","repetition","prolongation"].index(label)] += 2
                rows.append({"group":f"synthetic-{group}","label":label,"feature_version":VERSION,"features":vector.tolist(),"synthetic_fixture":True})
        path=root/"manifest.jsonl"
        path.write_text("\n".join(json.dumps(r) for r in rows))
        return path,rows

    def test_three_class_training_and_confusion_counts(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); path,rows=self.manifest(root)
            artifact=train(path,root/"out",steps=400)
            self.assertEqual(len(artifact["classes"]),3)
            metrics=artifact["metrics"]
            self.assertEqual(sum(map(sum,metrics["confusion_true_rows_predicted_columns"])),metrics["test_clips"])
            self.assertGreater(metrics["held_out_accuracy"],metrics["majority_baseline_accuracy"])
            self.assertFalse(set(metrics["train_groups"]) & set(metrics["test_groups"]))

    def test_held_out_changes_do_not_change_scaler_or_fit(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); path,rows=self.manifest(root)
            first=train(path,root/"a",steps=100)
            _,held=split_groups(rows)
            for i in held:
                rows[i]["features"]=[v+10000 for v in rows[i]["features"]]
                rows[i]["label"]={"fluent":"repetition","repetition":"prolongation","prolongation":"fluent"}[rows[i]["label"]]
            path.write_text("\n".join(json.dumps(r) for r in rows))
            second=train(path,root/"b",steps=100)
            for key in ["means","scales","weights","intercept"]:
                np.testing.assert_array_equal(first[key],second[key])

    def test_split_is_order_invariant_and_groups_never_cross(self):
        rows=[{"group":f"group-{g}"} for g in range(12) for _ in range(g+1)]
        a,b=split_groups(rows)
        reverse=list(reversed(rows)); c,d=split_groups(reverse)
        self.assertEqual({rows[i]["group"] for i in b},{reverse[i]["group"] for i in d})
        self.assertFalse({rows[i]["group"] for i in a} & {rows[i]["group"] for i in b})

    def test_invalid_labels_vectors_groups_and_empty_manifest_fail(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); path,rows=self.manifest(root)
            for row in [{**rows[0],"label":"unsure"},{**rows[0],"features":[0]*21},{**rows[0],"features":[float("nan")]*22},{**rows[0],"group":42},{**rows[0],"group":"  "}]:
                path.write_text(json.dumps(row))
                with self.assertRaises(ValueError): load_manifest(path)
            path.write_text("")
            with self.assertRaises(ValueError): load_manifest(path)

    def test_zero_steps_cannot_silently_export_untrained_weights(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); path,_=self.manifest(root)
            for steps in [0,-1,0.5]:
                with self.assertRaises(ValueError): train(path,root/"bad",steps=steps)
            self.assertFalse((root/"bad/detector.json").exists())

    def test_training_class_absent_from_earlier_groups_fails(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); path,rows=self.manifest(root)
            earlier,held=split_groups(rows)
            for i in earlier: rows[i]["label"]="fluent"
            path.write_text("\n".join(json.dumps(r) for r in rows))
            with self.assertRaisesRegex(ValueError,"lacks a class"): train(path,root/"bad",steps=10)

    def test_waveform_format_silence_clipping_noise_and_three_second_bound(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); rng=np.random.default_rng(91)
            for rate,channels in [(8000,1),(44100,2),(48000,1),(96000,2)]:
                t=np.arange(int(rate*.3))/rate
                for kind,pcm in [("silence",np.zeros(len(t))),("tone",.2*np.sin(2*np.pi*200*t)),("clipped",np.sign(np.sin(2*np.pi*200*t))),("noise",rng.uniform(-.8,.8,len(t)))]:
                    path=root/f"{rate}-{kind}.wav"
                    with wave.open(str(path),"wb") as w:
                        w.setnchannels(channels);w.setsampwidth(2);w.setframerate(rate)
                        w.writeframes(np.repeat((pcm*32767).astype("<i2")[:,None],channels,axis=1).tobytes())
                    vector=features(path)
                    self.assertEqual(vector.shape,(22,));self.assertTrue(np.isfinite(vector).all())
                    if kind=="silence": self.assertEqual(vector[6],0)
            first=np.sin(np.arange(16000*3)*2*np.pi*200/16000)*.2
            def write(name,pcm):
                with wave.open(str(root/name),"wb") as w:
                    w.setnchannels(1);w.setsampwidth(2);w.setframerate(16000);w.writeframes((pcm*32767).astype("<i2").tobytes())
            write("short.wav",first);write("long.wav",np.r_[first,np.ones(16000*7)*.9])
            np.testing.assert_array_equal(features(root/"short.wav"),features(root/"long.wav"))

    def test_coreml_random_inputs_match_numpy_for_multiclass_model(self):
        try: import coremltools as ct
        except ImportError: self.skipTest("Optional Core ML exporter unavailable")
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); path,_=self.manifest(root)
            artifact=train(path,root/"out",steps=100)
            model_path=root/"out/model.mlmodel";export_coreml(artifact,model_path)
            model=ct.models.MLModel(str(model_path),compute_units=ct.ComputeUnit.CPU_ONLY)
            rng=np.random.default_rng(56);means=np.array(artifact["means"]);scales=np.array(artifact["scales"])
            for _ in range(100):
                vector=(means+scales*rng.normal(0,3,len(NAMES))).astype(np.float32)
                expected=softmax((((vector-means)/scales)@np.array(artifact["weights"])+np.array(artifact["intercept"]))[None,:])[0]
                actual=np.asarray(model.predict({"clip_features":vector})["clip_scores"]).reshape(-1)
                np.testing.assert_allclose(actual,expected,atol=1e-5,rtol=1e-4)


if __name__=="__main__":unittest.main(verbosity=2)
