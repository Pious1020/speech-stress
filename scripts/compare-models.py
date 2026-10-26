#!/usr/bin/env python3
"""Independent synthetic-only model comparison; never selects the app's production model.

Input is emitted by ModelStressTests via SPEECHSTRESS_BENCHMARK_JSON. All rows
are artificial algorithm fixtures, not human accuracy evidence or personal history.
"""
import argparse
import json
from pathlib import Path
import numpy as np


def compare(path, output):
    records = json.loads(path.read_text())
    results = []
    max_parity_error = 0.0
    for row in records:
        names = row["schema"]
        x = np.array([[r["features"][k] for k in names] for r in row["train"]])
        y = np.array([r["y"] for r in row["train"]])
        xt = np.array([[r["features"][k] for k in names] for r in row["test"]])
        yt = np.array([r["y"] for r in row["test"]])
        means = x.mean(axis=0)
        scales = np.maximum(x.std(axis=0), 1e-8)
        z, zt = (x-means)/scales, (xt-means)/scales
        mean = y.mean()
        def mae(prediction):
            return float(np.average(np.abs(np.clip(prediction, 0, 10)-yt), weights=[r["seconds"] for r in row["test"]]))
        errors = {"constant":mae(np.full(len(yt), mean))}
        for strength in [0, 0.1, 1, 5, 20, 100]:
            if strength == 0:
                coefficients = np.linalg.lstsq(z, y-mean, rcond=None)[0]
            else:
                coefficients = np.linalg.solve(z.T@z+strength*np.eye(len(names)), z.T@(y-mean))
            errors[f"ridge_{strength}"] = mae(mean+zt@coefficients)
            if strength == 5:
                error = abs(errors["ridge_5"]-row["native_mae"])
                max_parity_error = max(max_parity_error,error)
                if error > 1e-7:
                    raise AssertionError(f"Native ridge differs from independent NumPy solve: {error}")
        # Two-leaf regression tree: fit feature and threshold entirely on earlier training rows.
        best = (float("inf"), None)
        for column in range(x.shape[1]):
            values = np.unique(x[:,column])
            for threshold in (values[:-1]+values[1:])/2:
                mask = x[:,column] <= threshold
                left, right = y[mask].mean(), y[~mask].mean()
                loss = ((y-np.where(mask,left,right))**2).sum()
                if loss < best[0]: best = (loss,(column,threshold,left,right))
        if best[1] is None:
            errors["decision_stump"] = errors["constant"]
        else:
            column,threshold,left,right = best[1]
            errors["decision_stump"] = mae(np.where(xt[:,column] <= threshold,left,right))
        results.append({"scenario":row["scenario"],"seed":row["seed"],"features":len(names),"native_ready":row["ready"],"mae":errors})
    groups = []
    for scenario,count in sorted({(r["scenario"],r["features"]) for r in results}):
        rows = [r for r in results if r["scenario"] == scenario and r["features"] == count]
        groups.append({"scenario":scenario,"features":count,"datasets":len(rows),"native_enabled":sum(r["native_ready"] for r in rows),"mean_held_out_mae":{name:float(np.mean([r["mae"][name] for r in rows])) for name in rows[0]["mae"]}})
    report = {"synthetic_only":True,"warning":"These experiments test implementation behavior. They are not human speech/stress validation. No hyperparameter was selected for the app using these held-out results.","native_numpy_max_mae_difference":max_parity_error,"datasets":len(results),"groups":groups,"results":results}
    output.write_text(json.dumps(report,indent=2)+"\n")
    print(json.dumps({k:v for k,v in report.items() if k != "results"},indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    compare(args.input,args.output)
