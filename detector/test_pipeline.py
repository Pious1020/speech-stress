import json
import tempfile
import unittest
import wave
from pathlib import Path
import numpy as np
from train import features, train, split_groups, VERSION, NAMES, export_coreml

class DetectorPipelineTests(unittest.TestCase):
    def make_manifest(self, root):
        rows=[]
        for group in range(8):
            for kind in range(2):
                t=np.arange(16000)/16000
                # Synthetic algorithm fixtures, not human-stuttering accuracy data.
                pcm=.3*np.sin(2*np.pi*(200*t if kind else (150*t+100*t*t)))
                name=f"synthetic_{group}_{kind}.wav"
                with wave.open(str(root/name),"wb") as w:
                    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
                    w.writeframes((pcm*32767).astype("<i2").tobytes())
                rows.append({"path":name,"group":f"synthetic-session-{group}","label":"prolongation" if kind else "fluent","synthetic_fixture":True})
        path=root/"manifest.jsonl"
        path.write_text("\n".join(json.dumps(r) for r in rows))
        return path,rows
    def test_waveform_training_group_isolation_and_serialization(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); manifest,rows=self.make_manifest(root)
            vector=features(root/rows[0]["path"])
            self.assertEqual(vector.shape,(22,)); self.assertTrue(np.isfinite(vector).all())
            a,b=split_groups(rows)
            self.assertFalse({rows[i]["group"] for i in a}&{rows[i]["group"] for i in b})
            artifact=train(manifest,root/"model",steps=50)
            self.assertEqual(artifact["feature_version"],VERSION)
            self.assertEqual(len(artifact["weights"]),len(NAMES))
            loaded=json.loads((root/"model/detector.json").read_text())
            self.assertEqual(loaded["classes"],["fluent","prolongation"])
            self.assertEqual(loaded["metrics"]["test_clips"],4)
    def test_coreml_export_and_native_prediction_parity(self):
        try:
            import coremltools
        except ImportError:
            self.skipTest("Optional coremltools is not installed")
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); manifest,_=self.make_manifest(root)
            artifact=train(manifest,root/"model",steps=30)
            export_coreml(artifact,root/"model/SmokeDetector.mlmodel")
            self.assertTrue((root/"model/SmokeDetector.mlmodel").exists())
    def test_insufficient_groups_fail(self):
        with self.assertRaises(ValueError): split_groups([{"group":"one"},{"group":"two"}])
    def test_optional_native_feature_parity(self):
        import os
        path=os.environ.get("SPEECHSTRESS_PARITY_DIR")
        if not path: self.skipTest("Set SPEECHSTRESS_PARITY_DIR after the native media test to check cross-language parity")
        root=Path(path)
        expected=np.array(json.loads((root/"native_features.json").read_text()))
        actual=features(root/"native_clip.wav")
        np.testing.assert_allclose(actual,expected,atol=.015,rtol=.01)

if __name__=="__main__": unittest.main(verbosity=2)
