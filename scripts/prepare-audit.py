#!/usr/bin/env python3
"""Prepare isolated synthetic fixtures and an optional private, read-only-source snapshot."""
import argparse
import json
from pathlib import Path
import shutil
import sqlite3
import sys
import wave
import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"detector"))
from train import train


def prepare(root, coreml=False, real=None):
    root.mkdir(parents=True,exist_ok=True,mode=0o700)
    root.chmod(0o700)
    (root/"parity").mkdir(exist_ok=True)
    if coreml:
        import coremltools as ct
        fixture=root/"detector-fixture";fixture.mkdir(exist_ok=True)
        rows=[]
        for group in range(8):
            for kind in range(2):
                t=np.arange(16000)/16000
                pcm=.3*np.sin(2*np.pi*(200*t if kind else 150*t+100*t*t))
                name=f"synthetic_{group}_{kind}.wav"
                with wave.open(str(fixture/name),"wb") as w:
                    w.setnchannels(1);w.setsampwidth(2);w.setframerate(16000)
                    w.writeframes((pcm*32767).astype("<i2").tobytes())
                rows.append({"path":name,"group":f"synthetic-session-{group}","label":"prolongation" if kind else "fluent","synthetic_fixture":True})
        manifest=fixture/"manifest.jsonl"
        manifest.write_text("\n".join(json.dumps(r) for r in rows))
        train(manifest,fixture/"trained",steps=1500,coreml=True)
        model_path=fixture/"trained/SpeechClipDetector.mlmodel"
        invalid=root/"invalid-models";invalid.mkdir(exist_ok=True)
        for name,values in [("old-version",{"feature_version":"clip-acoustic-1.0"}),("duplicate-classes",{"classes":json.dumps(["fluent","fluent"])}),("wrong-output-count",{"classes":json.dumps(["fluent","repetition","prolongation"])})]:
            spec=ct.models.MLModel(str(model_path),skip_model_load=True).get_spec()
            spec.description.metadata.userDefined.update(values)
            ct.models.MLModel(spec,skip_model_load=True).save(str(invalid/(name+".mlmodel")))
        (invalid/"corrupt.mlmodel").write_bytes(b"Not a Core ML model")
    if real:
        snapshot=root/"real-snapshot";snapshot.mkdir(mode=0o700)
        (snapshot/"Media").mkdir(mode=0o700)
        source=sqlite3.connect(f"file:{real/'speechstress.sqlite'}?mode=ro",uri=True)
        destination=sqlite3.connect(snapshot/"speechstress.sqlite")
        source.backup(destination)
        for (blob,) in destination.execute("SELECT document FROM sessions"):
            name=json.loads(blob).get("mediaFile")
            if name and Path(name).name==name and (real/"Media"/name).is_file():
                shutil.copy2(real/"Media"/name,snapshot/"Media"/name)
        destination.close();source.close()
    print(f"Isolated audit fixtures: {root}")


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output",required=True,type=Path)
    parser.add_argument("--coreml",action="store_true")
    parser.add_argument("--real-data",type=Path)
    args=parser.parse_args()
    prepare(args.output,args.coreml,args.real_data)
