# Run-Time Reconfigurable Cache Controller with a Learned Workload Tuner (Verilog)

[![Vivado](https://img.shields.io/badge/AMD%20Vivado-2024.2-blue.svg)](https://www.xilinx.com/products/design-tools/vivado.html)
[![Language](https://img.shields.io/badge/Language-Verilog%20HDL-green.svg)]()
[![Simulation](https://img.shields.io/badge/Simulation-Self--Checking%20XSIM-success.svg)]()
[![Target FPGA](https://img.shields.io/badge/Target%20FPGA-Artix--7%20XC7A35T-orange.svg)]()
[![License](https://img.shields.io/badge/License-MIT-lightgrey.svg)]()

A synthesizable cache controller whose **associativity, replacement policy, write policy, prefetching and allocation policy change at run time**, plus a hardware **workload tuner** that watches the running application and picks the configuration with a **decision tree trained offline** on a cycle-exact model of this cache. The goal is lower run time *and* lower energy for whatever program the ASIC is running, with no software changes.

On the testbench's 11 workloads (XSIM), the tuner cuts total cycles by **16.5%**, energy by **21.5%** and energy-delay product by **34.4%** compared with a fixed 4-way LRU write-back cache. On the ZedBoard demo (8 example applications, board testbench) it cuts time by **36.9%** and energy by **52.6%**. The design meets **100 MHz** after place and route.

**Paper:** [paper/reconfig_cache_ieee.pdf](paper/reconfig_cache_ieee.pdf) (IEEE conference format)

**Authors:** Ksheeraja, Keshav Adya, Shrirang Pai (Dept. of Electronics and Telecommunication Engineering, RV College of Engineering)

---

## Architecture

```
            req / resp                     ev_* (one event per access)
  CPU  <-------------------> cache_controller ----------------------------> workload_tuner
                              4 phys. ways x 16 sets x 16 B   <---- cfg[8:0] ----  UMON shadow tags
                              runtime cfg, stream buffer,                         window features
                              read buffer, posted writes,                          decision tree (ML)
                              way flush on shrink                                  hysteresis, preset ROM
                                   |
                                   | line read / line write / word write
                                   v
                              main_memory (20-cycle latency, one request at a time)
```

### Run-time configuration (`cfg[8:0]`)

| Field | Bits | Values | Effect |
| :--- | :---: | :--- | :--- |
| Associativity | `[1:0]` | 1, 2 or 4 ways | Disabled ways are not probed and are **power-gated** (`way_power_en[3:0]`: in an ASIC this drives each way's SRAM power switch / clock gate, removing its dynamic and leakage energy; the energy model charges leakage only for powered ways). When ways are switched off, a `FLUSH` walk writes back their dirty lines and invalidates them first, so no data is lost. |
| Replacement | `[3:2]` | tree-PLRU, FIFO, random (LFSR), BIP | BIP inserts new lines at the LRU position (1 in 8 at MRU) so looping working sets larger than the cache keep part of themselves resident. |
| Write hit | `[4]` | write-back, write-through | Write-through words are **posted** (CPU gets its response at once). |
| Write miss | `[5]` | write-allocate, no-write-allocate | No-write-allocate posts the word to memory and does not pollute the cache. |
| Prefetch | `[7:6]` | off, next-line, stride | Prefetched lines go into a one-line **stream buffer**; a miss found there is served in 2 cycles. Stride is confirmed by two equal miss-to-miss deltas. |
| Bypass | `[8]` | on / off | Read misses are not installed (streaming data does not evict useful lines); the last line read is kept in a one-line **read buffer**. |

The configuration is applied by the controller while idle, between CPU requests. A request that arrives during a way flush is held and served after it.

### FSM (`rtl/cache_controller.v`)

`IDLE → COMPARE_TAG → (WRITEBACK) → ALLOCATE → IDLE`, plus `IDLE → FLUSH ⇄ FLUSH_WAIT → IDLE` for a way-count reduction. The tag compare is done in the cycle the request is accepted and registered, so `COMPARE_TAG` starts from flip-flops (needed for 100 MHz after routing). A hit takes 2 cycles, a clean miss ≤ 25, a dirty miss ≤ 48 (checked by the testbench for every access). Line data sits in a 64 × 128-bit LUT-RAM with one write and two read ports.

---

## The tuner (the ML component)

`rtl/workload_tuner.v` re-decides every **32 accesses**:

1. **Features** (8 counts per window, computed in hardware):
   * **UMON shadow directory**: a 4-way true-LRU tag directory (8-bit partial tags) that sees every access. The LRU stack position of each hit tells, in one pass, how many misses the program *would* have with 1, 2 and 4 ways (`m1`, `m2`, `m4`), whatever configuration is running.
   * `seq` next-line accesses, `strd` accesses repeating the last line stride, `newl` accesses to a new line, `wr` writes, `wmiss` writes that miss even with 4 ways.
2. **Decision tree** (`rtl/tuner_model.vh`, generated): 46 comparators on these counts → one of 14 presets. It runs one cycle after the window ends, from registered features.
3. **Hysteresis**: a new preset is applied after it wins 2 windows in a row (a way flush is not free).
4. **Way sizing / power gating**: the shadow directory gives, every window, the extra misses 1 way or 2 ways would have had (`m1 − m4`, `m2 − m4`). These are smoothed over about 8 windows. For a PLRU preset the way count is capped: it shrinks when the smaller size would cost at most 0.75 extra misses per window, and grows when the current size costs more than 2 (or one window shows 8 or more). The gap between the two thresholds keeps a workload that sits near one threshold from switching back and forth. Ways above the cap are flushed and power-gated (`way_power_en`). Without this step the tree alone almost never switched ways off.
5. **Preset ROM** → `cfg`:

| Id | Preset | Id | Preset |
| :---: | :--- | :---: | :--- |
| 0 | 4-way PLRU write-back (baseline) | 7 | 4-way stride prefetch |
| 1 | 2-way PLRU | 8 | 1-way write-through + no-write-allocate, next-line, bypass |
| 2 | 1-way (direct-mapped) | 9 | 4-way random replacement |
| 3 | 4-way BIP | 10 | 4-way FIFO |
| 4 | 2-way BIP | 11 | 2-way next-line prefetch |
| 5 | 4-way next-line prefetch | 12 | 4-way no-write-allocate |
| 6 | 1-way next-line + bypass | 13 | 1-way stride prefetch |

`tune_mode`: `00` baseline (preset 0) · `01` auto · `10` manual (`man_cfg`). On the ZedBoard it is **SW[5:4]** (manual = 4-way next-line prefetch).

### How it is trained (`scripts/ml/`)

1. **`cache_model.py`** is a cycle-level Python model of the cache, memory, tuner and the testbench's CPU driver. **`validate_model.py`** checks it against XSIM: cycle counts match **exactly** for every workload, for all 14 presets and for auto mode (energy differs by at most one memory transfer at a phase boundary).
2. **`train_tuner.py`** generates 400 synthetic programs, each chaining 3–6 phases from 12 families (sequential, streaming, strided, small loops, large cyclic loops, aliased arrays, set conflicts, random with writes, memset, memcpy, table look-ups with sparse writes, hot/cold mixes) with random sizes, strides, addresses and write ratios.
3. At every window boundary the **oracle** copies the complete system state, runs the next 3 windows once per preset and scores `cost = cycles / cycles_baseline + energy / energy_baseline`. The trajectory then continues with the oracle's choice (or a random preset, for exploration), so states right after a reconfiguration are seen too. 20,514 labelled windows.
4. A **cost-sensitive tree** (regression on each preset's regret, leaf = preset with the lowest mean regret) and a plain classifier are trained for several depths. The one with the best closed-loop result on 80 **held-out** programs is kept: depth 8, 46 comparators, **−16.0% cycles and −17.4% energy** on the held-out programs.

The testbench workloads are not used for training or model selection.

### Energy model

There is no silicon power data for this design, so energy is an event model with assumed weights, used identically by the testbench and the Python model:

`E = 1.0 × (ways probed per access) + 40 × (line transfers) + 12 × (word writes) + 0.02 × (active ways × cycles)`

The weights say a DRAM line transfer costs about 40 cache probes and that idle ways leak. Change `E_*` in `tb/tb_mem_sys.v` and `scripts/ml/cache_model.py` together, then retrain.

---

## Results (XSIM, Vivado 2024.2)

`scripts/run_xsim.bat presets` runs the testbench in baseline mode, auto mode and with every fixed preset; `scripts/ml/compare_modes.py` makes the table and plot. All runs pass the golden-memory check (every read compared) and the per-access latency bounds.

| Workload | Cycles base → auto | Change | Energy change | Best fixed preset for this workload (cycles / energy) |
| :--- | :---: | :---: | :---: | :--- |
| Sequential Sweep | 735 → 735 | +0.0% | +0.0% | 1w direct-mapped: +8.7% / −34.9% |
| Strided Sweep | 896 → 1,156 | +29.0% | +36.1% | baseline |
| Conflict / Thrashing | 187 → 557 | +197.9% | +74.8% | baseline |
| Random Access | 13,710 → 10,924 | **−20.3%** | **−32.2%** | 4w no-write-allocate: −27.5% / −39.6% |
| Streaming Scan | 4,902 → 3,186 | **−35.0%** | **−12.8%** | 1w next-line + bypass: −39.3% / −32.6% |
| Aliased Arrays | 3,552 → 3,717 | +4.6% | +11.1% | baseline |
| Small Loop | 1,328 → 1,273 | −4.1% | +1.8% | 2w next-line prefetch: −5.8% / −40.0% |
| Stride-64B Scan | 6,488 → 5,894 | **−9.2%** | −1.4% | 1w stride prefetch: −8.8% / −10.5% |
| Memset Stream | 6,024 → 7,311 | +21.4% | +12.0% | baseline |
| Table + Sparse Writes | 10,770 → 5,652 | **−47.5%** | **−72.7%** | 4w no-write-allocate: −54.8% / −71.2% |
| Large Cyclic Loop | 10,678 → 9,084 | **−14.9%** | **−10.0%** | 2w next-line prefetch: −18.9% / −18.2% |
| **Total (4,181 accesses)** | **59,270 → 49,489** | **−16.5%** | **−21.5%** | per-workload best: −24.0% / −30.8% |

Energy-delay product: **−34.4%**. The "best fixed preset" column needs to know each workload in advance; the tuner reaches about 69% of that cycle gain and 70% of that energy gain without being told anything. The losses are on phases that start right after a different workload: the tuner still runs the previous phase's configuration for the 2–3 windows its features and hysteresis need, and when the previous phase had switched ways off (Small Loop, Aliased Arrays, Memset), the new phase misses until the way cap grows back. With way sizing the energy saving goes from −18.8% to −21.5% at about the same cycle saving (without it: −16.9% cycles, −18.8% energy, EDP −32.5%).

![Tuner comparison](sim/tuner_comparison.png)

### Cost and timing (Vivado 2024.2, out of context, XC7A35T-1, 100 MHz, after place & route)

| Block | LUTs (of which LUT-RAM) | FFs | BRAM | WNS (setup) | WHS (hold) | Power (total / dynamic) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cache_controller`, 4-way reconfigurable (1 KB) | 4,083 (344) | 2,370 | 0 | **+0.598 ns** | +0.091 ns | 98 mW / 29 mW |
| `top_mem_sys` (cache + `workload_tuner` + 64 KB memory) | 3,674 (344) | 3,448 | 16 | **+0.399 ns** | +0.139 ns | 90 mW / 20 mW |

Reports: `reports/impl_2026-12-04/` (reproduce them with `vivado -mode batch -source reports/impl_2026-12-04/impl.tcl -tclargs <out_dir> cache_controller`, and again with `top_mem_sys`). Earlier numbers in this README came from synthesis estimates only; after routing the first v2 cache missed 100 MHz by 0.45 ns (tag-array read, compare and data-RAM write in one cycle), fixed by the registered tag compare above with no change in cycle counts.

Earlier synthesis-only estimates, before routing (kept for comparison):

| Block | LUTs (of which LUT-RAM) | FFs | WNS (synth) |
| :--- | ---: | ---: | ---: |
| original 2-way cache (512 B) | 2,179 | 5,217 | +2.51 ns |
| `cache_controller`, 4-way reconfigurable (1 KB) | 3,717 (344) | 2,352 | +0.56 ns |
| `workload_tuner` (UMON directory, features, tree) | 726 | 929 | +2.88 ns |

---

## Verification

* `tb/tb_mem_sys.v`: 11 workloads (4,181 accesses), golden memory model, latency bounds per access (time spent waiting for a background prefetch, a posted write or a flush is excluded from the bound but counted in AMAT and cycles). Plusargs: `TUNE_MODE=0|1|2`, `MAN_CFG=<n>`, `TRACE=1` (dumps every access to `sim/workload_trace.csv`).
* All 14 presets, write-through + write-allocate, and auto mode (9 reconfigurations, including way flushes with dirty data) pass.
* `tb/tb_zedboard_top.v`: board top level with the on-board benchmark (sequential, stride sweep, working-set sweep showing the jump past 1 KB, 1/4/5 lines in one set, March C- memory test, error injection): **ALL CHECKS PASSED**.
* `scripts/ml/validate_model.py`: Python model vs XSIM, cycle-exact.

---

## Directory Structure

```
├── rtl/
│   ├── cache_controller.v     # reconfigurable cache (ways, replacement, write policy, prefetch, bypass, flush)
│   ├── workload_tuner.v       # UMON shadow directory, window features, tree, hysteresis, preset ROM
│   ├── tuner_model.vh         # GENERATED decision tree (scripts/ml/train_tuner.py)
│   ├── main_memory.v          # 20-cycle memory: line read/write and word write
│   ├── top_mem_sys.v          # cache + tuner + memory
│   ├── cache_bench.v, oled_*.v, zedboard_top.v   # ZedBoard demo
├── tb/
│   ├── tb_mem_sys.v           # 11-workload self-checking testbench with energy accounting
│   └── tb_zedboard_top.v      # board-level testbench
├── scripts/
│   ├── run_xsim.bat / .sh     # simulate baseline + auto (+ "presets"), plots, model check
│   ├── run_vivado.bat / .sh / .tcl, run_zedboard.*, program_zedboard.tcl, sim_waves.tcl, plot_results.py
│   └── ml/
│       ├── cache_model.py     # cycle-exact Python model of cache + memory + tuner + CPU driver
│       ├── validate_model.py  # model vs XSIM check
│       ├── train_tuner.py     # trace generator, oracle, tree training, writes tuner_model.vh
│       ├── tuner_model.json   # trained tree (readable)
│       ├── train_data_*.npz   # cached oracle labels (delete or use --recollect to regenerate)
│       └── compare_modes.py   # baseline vs auto (vs best fixed preset) table + plot
├── docs/previous_decision_unit_plan.md   # earlier plan, kept for reference
├── paper/                     # IEEE paper: reconfig_cache_ieee.pdf, LaTeX source (.tex) and its figure
├── reports/                   # implementation reports (impl_2026-12-04/ = latest post-route, zedboard/ = board build)
├── bitstream/zedboard_top.bit # ready-to-program ZedBoard bitstream
├── sim/                       # metrics CSVs, plots, workload trace (logs and waveforms are regenerated, not committed)
├── requirements.txt           # Python packages for scripts/ and scripts/ml/
└── LICENSE
```

---

## Quickstart

Prerequisites: AMD Vivado (tested with 2024.2) on the `PATH`, Python 3.8+ with `numpy`, `matplotlib`, `scikit-learn` (`pip install -r requirements.txt`). The `.bat`/`.sh` scripts change to the repository root themselves; run the Python scripts from the repository root.

Simulate baseline and auto mode, plot, check the model:
```cmd
.\scripts\run_xsim.bat
```
Also run every fixed preset (about 4 minutes more):
```cmd
.\scripts\run_xsim.bat presets
```
Retrain the tuner (about 5 minutes on 12 cores), then re-run the simulation:
```cmd
python scripts\ml\train_tuner.py --traces 400 --val 80
```
Full Vivado flow (simulation, out-of-context synthesis, place and route, reports):
```cmd
.\scripts\run_vivado.bat
```
ZedBoard bitstream: `.\scripts\run_zedboard.bat` (add `-tclargs -skip_sim` to skip the simulation step; add `-proj_dir <folder>` to build elsewhere while the project is open in the GUI).

---

## On the ZedBoard

Bitstream: `bitstream/zedboard_top.bit` (XC7Z020, 100 MHz, WNS +0.268 ns after routing, 4,968 LUTs, 9 BRAM tiles; reports in `reports/zedboard/`). The design is PL only: no Zynq software is needed.

**Hardware check (2026-12-04, ZedBoard):** `PASS 5/5`, error injection turns every test to FAIL, and the live demo's cycles and energy per access matched simulation within about 1% on all 8 apps, in both baseline and AUTO mode (e.g. VIDEO STREAM: board CY 5.75 / E 11.12, simulation 5.74 / 11.11).

### Programming

1. Boot-mode jumpers JP7–JP11 all to GND (JTAG). VADJ jumper J18 at 1.8 V (the buttons and switches are LVCMOS18).
2. Connect the PROG micro-USB (J17), power on.
3. Program: `vivado -mode batch -source scripts/program_zedboard.tcl`, or Hardware Manager → Open target → Program device → `bitstream/zedboard_top.bit`.
4. LD0 starts blinking (heartbeat). **BTNC** is reset.

### Is it working? (SW[2:0] = 0..5, benchmark mode)

The on-board benchmark checks every read against the expected data, so this is a real hardware test of the cache:

* All switches down: OLED shows `PASS 5/5 ERR 0` and the loop counter counts up. LD1–LD5 solid = tests 1–5 pass (fast blink = fail).
* SW[2:0] = 1..5 show each test (stream hit rate and latency, stride sweep, working-set sweep with the latency jump past 1 KB, associativity, March C- memory test).
* SW[3] up = error injection: all tests must turn to FAIL and LD1–LD5 blink. Back down: PASS again. This proves the checker is live.

### Live reconfiguration demo (SW[2:0] = 6 or 7)

The benchmark stops and 8 example applications run in turn, about 5 s each (a full cycle takes about 45 s). They are synthetic access patterns generated in hardware (`rtl/demo_apps.v`), each shaped like the named application:

| # | Application (OLED) | Field | What it does with memory | What the tuner does, in plain words | Simulated time / energy vs fixed cache |
| :---: | :--- | :--- | :--- | :--- | :--- |
| 1 | VIDEO STREAM | Media | reads each frame once, front to back | data is never reused: switch off 3 of 4 ways, fetch the next data ahead of time | −32% / −24% |
| 2 | DSP FIR FILTER | DSP | same coefficients and samples over and over | it all fits in half the cache: switch off 2 ways | 0% / −50% |
| 3 | MOTOR CONTROL | Robotics / EV | tiny control loop | fits in a quarter of the cache: switch off 3 ways | 0% / −75% |
| 4 | CAN GATEWAY | Automotive | messages with random IDs, mailboxes read and updated | random writes would push useful data out: writes go straight to memory | −27% / −41% |
| 5 | JPEG DECODE | Imaging | small decode table + writing output pixels | keep the table, send pixel writes straight to memory | −63% / −73% |
| 6 | IMAGE ROTATE | Graphics | reads down an image column; every row lands in the same cache slot | least-recently-used always evicts the line needed next: switch to random replacement | −46% / −48% |
| 7 | CAMERA CAPTURE | Vision | writes incoming frames, never reads them back | do not cache the writes, 1 way | −52% / −85% |
| 8 | AI NEURAL NET | AI | walks layer weights twice the cache size | they can never fit: keep 1 way, fetch ahead | −7% / −9% |

Over all 8 apps (board testbench): **−36.9% cycles, −52.6% energy**.

OLED: line 1 = application, line 2 = configuration in use (`4W`/`2W`/`1W` ways; `LRU`/`FIF`/`RND`/`BIP` replacement; `WB`/`WT` + `A`/`N` = write-back/through + allocate/no-allocate; `--`/`NL`/`ST` prefetch; `BY` bypass), line 3 = hit rate and cycles per access, line 4 = energy per access and the number of configuration changes. LD1–LD4 = ways powered on, LD5 = tuner in AUTO, LD6/LD7 = miss/hit activity.

Suggested demo script:
1. SW[2:0] = 6, SW[4] = 0 (baseline): the configuration stays `4W LRU WBA --`, all four way LEDs on. Note cycles and energy per app.
2. SW[4] = 1 (AUTO): within a fraction of a second line 2 changes per application, the way LEDs drop to 1 or 2 on streaming and loop apps, and cycles/energy per access fall.
3. SW[3] = 1 holds the current application; **BTNR** steps to the next one. Flip SW[4] on a held app to compare baseline and AUTO side by side.
4. SW[2:0] back to 0: the benchmark restarts and must show PASS 5/5 again.

---

## Known limits

* Training programs are synthetic. For a specific ASIC, record traces of its real software (same `(we, addr)` format as `sim/workload_trace.csv`), add them to the generator in `train_tuner.py`, and retrain.
* Energy weights are assumptions (see above), not measured silicon numbers.
* Window size (32), hysteresis (2 windows), way-sizing thresholds (0.75 / 2 extra misses per window, smoothing over about 8 windows) and the preset list are design choices; a preset is a fixed combination, so the tree picks among 14 combinations rather than setting each knob separately.
* Very short phases (under about 100 accesses) end before the tuner has adapted; a short phase that starts right after the ways were reduced runs slower until the cap grows back (one window).

## Citation

If you use this work, please cite the paper in `paper/`:

```
Ksheeraja, K. Adya, S. Pai, "A Run-Time Reconfigurable Cache Controller with a Learned Hardware
Workload Tuner for Joint Performance and Energy Optimization," RV College of Engineering, 2026.
```

## License
This project is open-source and available under the [MIT License](LICENSE).
