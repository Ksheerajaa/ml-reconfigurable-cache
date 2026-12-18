#!/usr/bin/env python3
"""
Offline training of the workload tuner (the cache's "ML" component).

1. Generate synthetic application traces: each trace chains several program
   phases drawn from 12 families (sequential / streaming / strided scans,
   small and large loops, aliased arrays, set conflicts, random access with
   writes, memset, memcpy, table lookups with sparse writes, hot/cold mixes)
   with random sizes, strides, base addresses and write ratios.
2. Replay each trace through the cycle-exact model (cache_model.py, checked
   against XSIM by validate_model.py). At every 32-access window boundary:
     * record the window's features (UMON misses for 1/2/4 ways, sequential /
       strided / new-line / write counts) exactly as the RTL tuner computes them
     * oracle: copy the whole system state, run the next HORIZON windows once
       per preset, and score  cost = cycles/cycles_base + energy/energy_base
       (base = preset 0 from the same state). The label is the cheapest
       preset; the sample weight is how much it saves over the baseline.
     * continue the trajectory with the oracle's choice (or a random preset,
       for exploration), so states after reconfiguration are seen too.
3. Train a decision tree (integer thresholds), pick the depth by closed-loop
   results on held-out traces (the tuner with hysteresis, in the model).
4. Write rtl/tuner_model.vh and scripts/ml/tuner_model.json.

Usage:  python scripts/ml/train_tuner.py [--traces N] [--seed S] [--jobs J]
"""

import argparse
import copy
import json
import os
import random
import sys
from multiprocessing import Pool

import numpy as np
from sklearn.tree import DecisionTreeClassifier, DecisionTreeRegressor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cache_model as cm  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
HORIZON = 3          # windows of look-ahead for the oracle
MEM_LINES = 4096     # 64 KB of memory


# ---------------------------------------------------------------- traces
def _wrap(a):
    return a % (MEM_LINES * 16)


def gen_phase(rng, kind):
    """Return [(we, byte_addr)] for one program phase."""
    out = []
    base = rng.randrange(0, MEM_LINES * 16, 256)
    if kind == "seq_rw":
        size = rng.choice([64, 128, 256, 512, 768])
        passes = rng.randint(1, 3)
        if rng.random() < 0.5:
            out += [(1, _wrap(base + i)) for i in range(0, size, 4)]
        for _ in range(passes):
            out += [(0, _wrap(base + i)) for i in range(0, size, 4)]
    elif kind == "stream":
        size = rng.choice([1024, 2048, 3072, 4096])
        step = rng.choice([4, 4, 4, 8])
        out += [(0, _wrap(base + i)) for i in range(0, size, step)]
    elif kind == "small_loop":
        size = rng.choice([32, 64, 128, 192, 256])
        reps = rng.randint(4, 14)
        for _ in range(reps):
            out += [(1 if rng.random() < 0.1 else 0, _wrap(base + i)) for i in range(0, size, 4)]
    elif kind == "strided":
        stride = rng.choice([32, 48, 64, 128, 256])
        n = rng.randint(128, 320)
        out += [(0, _wrap(base + i * stride)) for i in range(n)]
    elif kind == "aliased":
        k = rng.randint(2, 5)
        length = rng.choice([64, 128, 256])
        passes = rng.randint(2, 5)
        arrs = [_wrap(base + j * 256 * rng.choice([1, 2, 4])) for j in range(k)]
        for p in range(passes):
            for i in range(0, length, 4):
                for j, a in enumerate(arrs):
                    out.append((1 if j == k - 1 else 0, _wrap(a + i)))
    elif kind == "conflict":
        k = rng.randint(2, 6)
        reps = rng.randint(8, 30)
        st = rng.randrange(0, 16) * 16
        tags = [_wrap(base + st + j * 256) for j in range(k)]
        wr = rng.random() < 0.5
        for _ in range(reps):
            for t in tags:
                out.append((1 if wr else 0, t))
    elif kind == "random":
        foot = rng.choice([256, 512, 1024, 2048, 4096, 8192])
        n = rng.randint(200, 500)
        wf = rng.choice([0.0, 0.1, 0.3, 0.5])
        out += [(1 if rng.random() < wf else 0, _wrap(base + rng.randrange(0, foot, 4))) for _ in range(n)]
    elif kind == "memset":
        size = rng.choice([1024, 2048, 3072])
        out += [(1, _wrap(base + i)) for i in range(0, size, 4)]
    elif kind == "memcpy":
        size = rng.choice([512, 1024, 2048])
        dst = _wrap(base + rng.choice([4096, 8192, 12288]))
        for i in range(0, size, 4):
            out.append((0, _wrap(base + i)))
            out.append((1, _wrap(dst + i)))
    elif kind == "table_sparse":
        tsize = rng.choice([64, 128, 256, 512])
        region = rng.choice([4096, 8192, 16384])
        rbase = _wrap(base + 4096)
        n = rng.randint(200, 450)
        ratio = rng.choice([2, 3, 4])
        for i in range(n):
            out.append((0, _wrap(base + (i * 4) % tsize)))
            if i % ratio == ratio - 1:
                out.append((1, _wrap(rbase + rng.randrange(0, region, 16))))
    elif kind == "cyclic":
        lines = rng.choice([80, 96, 112, 128, 160])
        passes = rng.randint(2, 5)
        for _ in range(passes):
            out += [(0, _wrap(base + i * 16)) for i in range(lines)]
    elif kind == "hotcold":
        hot = rng.choice([128, 256, 512])
        n = rng.randint(250, 500)
        for _ in range(n):
            if rng.random() < 0.8:
                out.append((1 if rng.random() < 0.2 else 0, _wrap(base + rng.randrange(0, hot, 4))))
            else:
                out.append((0, _wrap(base + 8192 + rng.randrange(0, 16384, 4))))
    return out


KINDS = ["seq_rw", "stream", "small_loop", "strided", "aliased", "conflict", "random",
         "memset", "memcpy", "table_sparse", "cyclic", "hotcold"]


def gen_trace(seed, n_phases=None):
    rng = random.Random(seed)
    n_phases = n_phases or rng.randint(3, 6)
    tr = []
    for _ in range(n_phases):
        tr += gen_phase(rng, rng.choice(KINDS))
    return [(bool(we), a >> 4) for we, a in tr]


# ---------------------------------------------------------------- oracle
def seg_cost(sysm, trace, n):
    """Run n more accesses on a copy; return (cycles, energy)."""
    i0 = len(sysm.done)
    c0 = sysm.done[-1][0] if sysm.done else 0
    e0 = sysm.energy_now()
    sysm.run(trace, max_acc=n)
    if len(sysm.done) == i0:
        return 1, 0.0
    return sysm.done[-1][0] - c0, sysm.energy_now() - e0


def collect_trace(args):
    seed, explore = args
    rng = random.Random(seed * 7 + 1)
    trace = gen_trace(seed)
    sysm = cm.System(mode=2, man_cfg=cm.preset_cfg(0))
    X, Y, W, R = [], [], [], []
    cur = 0
    n_win = len(trace) // cm.WINDOW
    # window features depend only on the access sequence: compute them once
    tun = cm.Tuner()
    feats_list = [f for f in (tun.event(line, we, False) for we, line in trace) if f is not None]
    sysm.run(trace, max_acc=cm.WINDOW)
    for w in range(1, n_win - 1):
        feats = feats_list[w - 1]          # features of the window that just ended
        horizon = min(HORIZON * cm.WINDOW, len(trace) - sysm.tb_idx)
        if horizon < cm.WINDOW:
            break
        costs = {}
        for p in range(cm.N_PRESETS):
            c = sysm.clone()
            c.man_cfg = cm.preset_cfg(p)
            costs[p] = seg_cost(c, trace, horizon)
        cb, eb = costs[0]
        score = {p: costs[p][0] / max(cb, 1) + costs[p][1] / max(eb, 1e-9) for p in costs}
        best = min(score, key=lambda p: (round(score[p], 4), p))
        X.append([feats[f] for f in cm.FEATURES])
        Y.append(best)
        W.append(score[0] - score[best] + 0.02)
        R.append([score[p] - score[best] for p in range(cm.N_PRESETS)])
        # continue the trajectory
        r = rng.random()
        if r < explore:
            cur = rng.randrange(cm.N_PRESETS)
        elif r < 0.8:
            cur = best
        sysm.man_cfg = cm.preset_cfg(cur)
        sysm.run(trace, max_acc=cm.WINDOW)
    return X, Y, W, R


# ---------------------------------------------------------------- tree -> code
def tree_to_rules(clf):
    """Classifier: leaf = majority class. Regressor on per-preset regret:
    leaf = preset with the lowest mean regret (cost-sensitive tree)."""
    t = clf.tree_
    is_reg = isinstance(clf, DecisionTreeRegressor)

    def rec(node):
        if t.children_left[node] == -1:
            if is_reg:
                return {"leaf": int(np.argmin(t.value[node][:, 0]))}
            return {"leaf": int(clf.classes_[int(np.argmax(t.value[node][0]))])}
        f = cm.FEATURES[t.feature[node]]
        thr = int(np.floor(t.threshold[node]))   # x <= thr.5  <=>  x <= thr
        return {"f": f, "thr": thr, "le": rec(t.children_left[node]), "gt": rec(t.children_right[node])}

    return simplify(rec(0))


def simplify(n):
    if "leaf" in n:
        return n
    le, gt = simplify(n["le"]), simplify(n["gt"])
    if "leaf" in le and "leaf" in gt and le["leaf"] == gt["leaf"]:
        return le
    return {"f": n["f"], "thr": n["thr"], "le": le, "gt": gt}


def make_decide(rules):
    def decide(feats):
        n = rules
        while "leaf" not in n:
            n = n["le"] if feats[n["f"]] <= n["thr"] else n["gt"]
        return n["leaf"]
    return decide


def count_nodes(n):
    return 0 if "leaf" in n else 1 + count_nodes(n["le"]) + count_nodes(n["gt"])


def rules_to_verilog(rules, n_samples, depth):
    lines = []

    def emit(n, ind):
        sp = "    " * ind
        if "leaf" in n:
            lines.append(f"{sp}cfg_decide = 4'd{n['leaf']};   // {cm.PRESETS[n['leaf']][1]}")
            return
        lines.append(f"{sp}if ({n['f']} <= 6'd{n['thr']}) begin")
        emit(n["le"], ind + 1)
        lines.append(f"{sp}end else begin")
        emit(n["gt"], ind + 1)
        lines.append(f"{sp}end")

    emit(rules, 2)
    hdr = [
        "// ============================================================================",
        "// tuner_model.vh  --  GENERATED by scripts/ml/train_tuner.py, do not edit.",
        f"// Decision tree: depth {depth}, {count_nodes(rules)} comparators, trained on {n_samples} windows.",
        "// Inputs are per-window (32 accesses) counts from workload_tuner.v:",
        "//   m1/m2/m4 : shadow-directory misses with 1/2/4 ways",
        "//   seq, strd, newl : next-line / repeated-stride / new-line accesses",
        "//   wr, wmiss : writes, writes that miss in 4 ways",
        "// Output: preset id (see the preset ROM in workload_tuner.v)",
        "// ============================================================================",
        "function [3:0] cfg_decide;",
        "    input [5:0] m1, m2, m4, seq, strd, newl, wr, wmiss;",
        "    begin",
    ]
    return "\n".join(hdr + lines + ["    end", "endfunction", ""])


# ---------------------------------------------------------------- evaluation
def run_closed_loop(trace, decide):
    base = cm.System(mode=0).run(trace)
    auto = cm.System(mode=1, decide=decide).run(trace)
    cb, eb = base.done[-1][0], base.energy_now()
    ca, ea = auto.done[-1][0], auto.energy_now()
    return cb, eb, ca, ea, auto.tuner.changes


def eval_rules(args):
    rules, seed = args
    return run_closed_loop(gen_trace(seed), make_decide(rules))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--traces", type=int, default=160)
    ap.add_argument("--val", type=int, default=40)
    ap.add_argument("--seed", type=int, default=2026)
    ap.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 2) - 1))
    ap.add_argument("--explore", type=float, default=0.2)
    ap.add_argument("--recollect", action="store_true")
    args = ap.parse_args()

    seeds = [args.seed + i for i in range(args.traces)]
    vseeds = [args.seed + 100000 + i for i in range(args.val)]
    cache = os.path.join(HERE, f"train_data_{args.seed}_{args.traces}.npz")
    with Pool(args.jobs) as pool:
        if os.path.exists(cache) and not args.recollect:
            d = np.load(cache)
            X, Y, W, R = d["X"], d["Y"], d["W"], d["R"]
            print(f"Loaded oracle labels from {os.path.basename(cache)}")
        else:
            print(f"Collecting oracle labels from {len(seeds)} traces on {args.jobs} processes ...")
            res = pool.map(collect_trace, [(s, args.explore) for s in seeds])
            X = np.array([x for r in res for x in r[0]])
            Y = np.array([y for r in res for y in r[1]])
            W = np.array([w for r in res for w in r[2]])
            R = np.array([q for r in res for q in r[3]])
            np.savez_compressed(cache, X=X, Y=Y, W=W, R=R)
        print(f"  {len(X)} windows; label histogram:")
        for p in range(cm.N_PRESETS):
            k = int((Y == p).sum())
            if k:
                print(f"    preset {p:2d} {cm.PRESETS[p][1]:30s} {k:6d}")

        best = None
        for kind in ("cost", "class"):
          for depth in (4, 5, 6, 7, 8):
            for leaf in (10, 30, 60):
                if kind == "class":
                    clf = DecisionTreeClassifier(max_depth=depth, min_samples_leaf=leaf, random_state=0)
                    clf.fit(X, Y, sample_weight=W)
                else:
                    clf = DecisionTreeRegressor(max_depth=depth, min_samples_leaf=leaf, random_state=0)
                    clf.fit(X, R)
                rules = tree_to_rules(clf)
                ev = pool.map(eval_rules, [(rules, s) for s in vseeds])
                cb = sum(e[0] for e in ev); eb = sum(e[1] for e in ev)
                ca = sum(e[2] for e in ev); ea = sum(e[3] for e in ev)
                score = ca / cb + ea / eb
                print(f"  {kind:5s} depth {depth} leaf {leaf:2d}: {count_nodes(rules):3d} nodes, validation cycles "
                      f"{(ca / cb - 1) * 100:+6.2f}%, energy {(ea / eb - 1) * 100:+6.2f}%  (score {score:.4f})")
                if best is None or score < best[0] - 1e-4:
                    best = (score, depth, leaf, rules, kind)

    score, depth, leaf, rules, kind = best
    print(f"Selected {kind} tree, depth {depth}, min_samples_leaf {leaf}, {count_nodes(rules)} comparators")
    with open(os.path.join(ROOT, "rtl", "tuner_model.vh"), "w") as f:
        f.write(rules_to_verilog(rules, len(X), depth))
    with open(os.path.join(HERE, "tuner_model.json"), "w") as f:
        json.dump({"features": cm.FEATURES, "window": cm.WINDOW, "hyst": cm.HYST,
                   "presets": {k: [v[0], v[1]] for k, v in cm.PRESETS.items()},
                   "kind": kind, "depth": depth, "min_samples_leaf": leaf, "rules": rules,
                   "train_windows": int(len(X)), "train_traces": len(seeds)}, f, indent=1)
    print("Wrote rtl/tuner_model.vh and scripts/ml/tuner_model.json")


if __name__ == "__main__":
    main()
