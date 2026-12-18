#!/usr/bin/env python3
"""Compare the Python cycle model with XSIM results (per phase cycles / energy).

Needs sim/workload_trace.csv (run the testbench with -testplusarg "TRACE=1")
and sim/cache_metrics*.csv from XSIM runs. Checks the baseline and auto runs,
plus fixed configurations given as arguments (e.g. 66 320 for MAN_CFG runs).
"""
import csv
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cache_model as cm  # noqa: E402

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")


def load_trace():
    rows = list(csv.DictReader(open(os.path.join(ROOT, "sim", "workload_trace.csv"))))
    phases = [int(r["phase"]) for r in rows]
    tr = [(r["we"] == "1", int(r["addr"]) >> 4) for r in rows]
    return tr, phases


def phase_costs(sysm, phases):
    out = {}
    last = {}
    for i, p in enumerate(phases):
        last[p] = i
    prev_i = None
    for p in sorted(last):
        i1 = last[p] + 1
        i0 = 0 if prev_i is None else prev_i
        out[p] = cm.cost_between(sysm.done, i0, i1)
        prev_i = i1
    return out


def runs(cfgs):
    """(label, xsim csv, model System) to compare"""
    import json
    out = [("baseline", "cache_metrics.csv", dict(mode=0))]
    mj = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tuner_model.json")
    if os.path.exists(mj):
        rules = json.load(open(mj))["rules"]

        def decide(f, n=rules):
            while "leaf" not in n:
                n = n["le"] if f[n["f"]] <= n["thr"] else n["gt"]
            return n["leaf"]
        out.append(("auto", "cache_metrics_auto.csv", dict(mode=1, decide=decide)))
    for c in cfgs:
        out.append((f"cfg {c}", f"cache_metrics_cfg{c}.csv", dict(mode=2, man_cfg=c)))
    return out


def main():
    tr, phases = load_trace()
    cfgs = [int(a) for a in sys.argv[1:]]
    worst = 0
    for label, fname, kw in runs(cfgs):
        fn = os.path.join(ROOT, "sim", fname)
        if not os.path.exists(fn):
            continue
        xs = list(csv.DictReader(open(fn)))
        s = cm.System(**kw).run(tr)
        pc = phase_costs(s, phases)
        print(label)
        for p, r in enumerate(xs):
            mc, me = pc[p]
            xc, xe = int(r["Cycles"]), float(r["Energy"])
            ec, ee = (mc - xc) / xc * 100, (me - xe) / xe * 100
            worst = max(worst, abs(ec), abs(ee))
            print(f"  {r['Workload'][:22]:22s} xsim {xc:6d} {xe:9.1f}   model {mc:6d} {me:9.1f}   err {ec:+6.2f}% {ee:+6.2f}%")
    print(f"worst model-vs-XSIM error: {worst:.2f}%")


if __name__ == "__main__":
    main()
