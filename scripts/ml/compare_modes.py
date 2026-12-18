#!/usr/bin/env python3
"""
Compare XSIM results of the baseline cache (TUNE_MODE=0, sim/cache_metrics.csv)
with the auto-configured cache (TUNE_MODE=1, sim/cache_metrics_auto.csv):
cycles, energy and energy-delay product per workload.

If fixed-preset runs exist (TUNE_MODE=2, sim/cache_metrics_cfg<N>.csv, made by
run_xsim with the "presets" option), the best fixed preset per workload is
shown too: an upper bound that needs knowing the workload in advance.

Prints a table and writes sim/tuner_comparison.png.
"""
import csv
import glob
import os
import re
import sys

PROJ = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cache_model as cm  # noqa: E402

CFG_NAME = {v[0]: v[1] for v in cm.PRESETS.values()}


def load(path):
    with open(path, newline="") as f:
        return [r for r in csv.DictReader(f)]


def main():
    base_p = os.path.join(PROJ, "sim", "cache_metrics.csv")
    auto_p = os.path.join(PROJ, "sim", "cache_metrics_auto.csv")
    for p in (base_p, auto_p):
        if not os.path.isfile(p):
            sys.exit(f"[ERROR] {p} not found: run the simulation with TUNE_MODE=0 and TUNE_MODE=1 first")
    base, auto = load(base_p), load(auto_p)

    fixed = {}
    for p in glob.glob(os.path.join(PROJ, "sim", "cache_metrics_cfg*.csv")):
        cfg = int(re.search(r"cfg(\d+)\.csv$", p).group(1))
        if cfg in CFG_NAME:
            fixed[cfg] = load(p)

    def score(r, b):
        return int(r["Cycles"]) / int(b["Cycles"]) + float(r["Energy"]) / float(b["Energy"])

    print(f"{'Workload':22s} | {'cycles base':>11s} {'auto':>7s} {'chg':>7s} | {'energy base':>11s} {'auto':>8s} {'chg':>7s}"
          + (" | best fixed preset (cycles / energy chg)" if fixed else ""))
    print("-" * (78 + (42 if fixed else 0)))
    tc = [0, 0]
    te = [0.0, 0.0]
    tbest = [0, 0.0]
    rows = []
    for b, a in zip(base, auto):
        cb, ca = int(b["Cycles"]), int(a["Cycles"])
        eb, ea = float(b["Energy"]), float(a["Energy"])
        tc[0] += cb; tc[1] += ca; te[0] += eb; te[1] += ea
        line = (f"{b['Workload'][:22]:22s} | {cb:11d} {ca:7d} {100*(ca-cb)/cb:+6.1f}% | "
                f"{eb:11.0f} {ea:8.0f} {100*(ea-eb)/eb:+6.1f}%")
        best = None
        if fixed:
            i = base.index(b)
            cands = [(score(fixed[c][i], b), c) for c in fixed] + [(2.0, cm.preset_cfg(0))]
            s, c = min(cands)
            r = fixed[c][i] if c in fixed else b
            best = (int(r["Cycles"]), float(r["Energy"]))
            tbest[0] += best[0]; tbest[1] += best[1]
            line += f" | {CFG_NAME[c][:24]:24s} {100*(best[0]-cb)/cb:+6.1f}% / {100*(best[1]-eb)/eb:+6.1f}%"
        rows.append((b["Workload"], cb, ca, eb, ea, best))
        print(line)
    print("-" * (78 + (42 if fixed else 0)))
    line = (f"{'TOTAL':22s} | {tc[0]:11d} {tc[1]:7d} {100*(tc[1]-tc[0])/tc[0]:+6.1f}% | "
            f"{te[0]:11.0f} {te[1]:8.0f} {100*(te[1]-te[0])/te[0]:+6.1f}%")
    if fixed:
        line += (f" | per-workload best          {100*(tbest[0]-tc[0])/tc[0]:+6.1f}% / "
                 f"{100*(tbest[1]-te[0])/te[0]:+6.1f}%")
    print(line)
    edp_b, edp_a = tc[0] * te[0], tc[1] * te[1]
    print(f"Energy-delay product: {100*(edp_a-edp_b)/edp_b:+.1f}%")

    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
    except ImportError:
        print("[INFO] matplotlib not installed: skipping plot")
        return

    names = [r[0] for r in rows]
    x = range(len(rows))
    fig, axes = plt.subplots(1, 2, figsize=(14, 5.2), dpi=150)
    for ax, (title, ib, ia, ix) in zip(axes, [("Cycles (normalised to baseline)", 1, 2, 0),
                                              ("Energy (normalised to baseline)", 3, 4, 1)]):
        w = 0.38 if not fixed else 0.27
        ax.bar([i - w / (1 if not fixed else 1) for i in x] if fixed else [i - w / 2 for i in x],
               [1.0] * len(rows), w, label="baseline: 4-way PLRU write-back", color="#9aa5b1")
        ax.bar([i for i in x] if fixed else [i + w / 2 for i in x],
               [r[ia] / r[ib] for r in rows], w, label="auto (learned configuration)", color="#2f6fde")
        if fixed:
            ax.bar([i + w for i in x], [r[5][ix] / r[ib] for r in rows], w,
                   label="best fixed preset per workload", color="#f0a33a")
        ax.set_title(title)
        ax.set_xticks(list(x))
        ax.set_xticklabels(names, rotation=35, ha="right", fontsize=8)
        ax.axhline(1.0, color="#555", linewidth=0.8)
        ax.grid(axis="y", alpha=0.3)
    axes[0].legend(fontsize=8, loc="upper right")
    fig.suptitle(f"Reconfigurable cache, XSIM: total cycles {100*(tc[1]-tc[0])/tc[0]:+.1f}%, "
                 f"energy {100*(te[1]-te[0])/te[0]:+.1f}% (auto vs baseline)")
    fig.tight_layout()
    out = os.path.join(PROJ, "sim", "tuner_comparison.png")
    fig.savefig(out)
    print(f"Plot written to {out}")


if __name__ == "__main__":
    main()
