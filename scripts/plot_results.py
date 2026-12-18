#!/usr/bin/env python3
"""
Cache Performance & Waveform Visualization Generator
Generates:
  1. sim/amat_comparison.png: Hit Rate (%) and AMAT (cycles) with theoretical vs. measured annotations.
  2. sim/waveform_snapshot.png: Digital timing diagram parsed from sim/cache_waves.vcd zooming into:
     - 1 Cache Hit (1–2 cycles turnaround)
     - 1 Dirty Eviction Miss (~45 cycles turnaround)
"""

import os
import sys
import csv
import matplotlib.pyplot as plt
import matplotlib.ticker as ticker
import numpy as np

def parse_vcd_signals(vcd_path, target_names):
    """
    Parses specific scalar signals from a VCD file and returns time series dict:
    {signal_name: [(time_ps, val), ...]}
    """
    symbol_map = {} # symbol -> name
    data = {}       # name -> [(time_ps, val)]
    
    with open(vcd_path, 'r', encoding='utf-8', errors='ignore') as f:
        # 1. Parse header definitions
        for line in f:
            line = line.strip()
            if line.startswith('$var'):
                parts = line.split()
                if len(parts) >= 5:
                    var_name = parts[4]
                    var_sym = parts[3]
                    if var_name in target_names:
                        symbol_map[var_sym] = var_name
                        data[var_name] = []
            elif line.startswith('$enddefinitions'):
                break
                
        # 2. Parse value change records
        current_time = 0
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith('#'):
                current_time = int(line[1:])
            elif line.startswith('b'):
                # Vector assignment e.g. 'b01 -'
                parts = line.split()
                if len(parts) == 2 and parts[1] in symbol_map:
                    name = symbol_map[parts[1]]
                    val_str = parts[0][1:]
                    try:
                        val_int = int(val_str, 2)
                    except ValueError:
                        val_int = 0
                    data[name].append((current_time, val_int))
            else:
                # Scalar assignment e.g. '1!', '0#'
                val_char = line[0]
                sym = line[1:]
                if sym in symbol_map:
                    name = symbol_map[sym]
                    val_int = 1 if val_char == '1' else 0
                    data[name].append((current_time, val_int))
                    
    return data

def sample_signal_at_times(times, raw_points, default_val=0):
    """
    Reconstructs continuous waveform value at specified time sample points.
    """
    if not raw_points:
        return np.full_like(times, default_val, dtype=float)
    
    p_times = np.array([p[0] for p in raw_points])
    p_vals  = np.array([p[1] for p in raw_points])
    
    # Step-function interpolation
    indices = np.searchsorted(p_times, times, side='right') - 1
    sampled = np.where(indices >= 0, p_vals[np.clip(indices, 0, len(p_vals)-1)], default_val)
    return sampled

def plot_amat_comparison(proj_dir):
    csv_path = os.path.join(proj_dir, "sim", "cache_metrics.csv")
    if not os.path.isfile(csv_path):
        print(f"[ERROR] Could not find metrics CSV at {csv_path}")
        return
        
    workloads = []
    hit_rates = []
    amats     = []
    with open(csv_path, 'r', encoding='utf-8') as f:
        reader = csv.DictReader(f)
        for row in reader:
            workloads.append(row['Workload'])
            hit_rates.append(float(row['HitRatePct']))
            amats.append(float(row['AMAT']))
            
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(14, 6), dpi=300)
    fig.patch.set_facecolor('#0f172a')
    
    x_positions = range(len(workloads))
    bar_width = 0.52
    
    hit_colors = ['#10b981', '#06b6d4', '#f43f5e', '#8b5cf6']
    amat_colors = ['#3b82f6', '#0ea5e9', '#ef4444', '#a855f7']
    
    # --- Subplot 1: Hit Rate ---
    ax1.set_facecolor('#1e293b')
    bars1 = ax1.bar(x_positions, hit_rates, width=bar_width, color=hit_colors, edgecolor='#ffffff', linewidth=1.2, zorder=3)
    ax1.axhline(75.0, color='#fbbf24', linestyle='--', linewidth=1.5, alpha=0.9, label='75% Locality Target', zorder=4)
    
    ax1.set_title('Cache Hit Rate by Workload', fontsize=13, fontweight='bold', color='#f8fafc', pad=15)
    ax1.set_ylabel('Hit Rate (%)', fontsize=11, fontweight='semibold', color='#cbd5e1')
    ax1.set_xticks(x_positions)
    ax1.set_xticklabels(workloads, rotation=15, ha='right', fontsize=9.5, color='#e2e8f0')
    ax1.set_ylim(0, 105)
    ax1.yaxis.set_major_formatter(ticker.PercentFormatter(xmax=100))
    ax1.tick_params(colors='#94a3b8')
    ax1.grid(color='#334155', linestyle=':', linewidth=0.8, alpha=0.7, zorder=0)
    ax1.legend(loc='upper right', facecolor='#0f172a', edgecolor='#475569', labelcolor='#e2e8f0', fontsize=9)
    
    for bar, val in zip(bars1, hit_rates):
        h = bar.get_height()
        ax1.annotate(f"{val:.1f}%",
                     xy=(bar.get_x() + bar.get_width() / 2, h),
                     xytext=(0, 5), textcoords="offset points",
                     ha='center', va='bottom', fontsize=9.5, fontweight='bold', color='#ffffff',
                     bbox=dict(boxstyle="round,pad=0.2", fc="#0f172a", ec="#475569", lw=0.8))
                     
    # --- Subplot 2: AMAT with Theoretical Overlays ---
    ax2.set_facecolor('#1e293b')
    bars2 = ax2.bar(x_positions, amats, width=bar_width, color=amat_colors, edgecolor='#ffffff', linewidth=1.2, zorder=3)
    
    # Theoretical bounds markers
    # Sequential: 4.5–5.0 cycles
    ax2.plot([-0.25, 0.25], [4.5, 4.5], color='#38bdf8', linestyle=':', linewidth=2, zorder=5)
    ax2.plot([-0.25, 0.25], [5.0, 5.0], color='#38bdf8', linestyle=':', linewidth=2, zorder=5)
    ax2.annotate('Theory: 4.5–5.0 cyc', xy=(0, 5.3), xytext=(0, 20), textcoords='offset points',
                 ha='center', fontsize=8, color='#38bdf8', fontweight='bold',
                 arrowprops=dict(arrowstyle='->', color='#38bdf8', lw=1.2))
                 
    # Conflict/Thrashing: 44.0–46.0 cycles
    ax2.plot([1.75, 2.25], [44.0, 44.0], color='#fb7185', linestyle=':', linewidth=2, zorder=5)
    ax2.plot([1.75, 2.25], [46.0, 46.0], color='#fb7185', linestyle=':', linewidth=2, zorder=5)
    ax2.annotate('Theory: 44–46 cyc', xy=(2, 46.0), xytext=(0, 18), textcoords='offset points',
                 ha='center', fontsize=8, color='#fb7185', fontweight='bold',
                 arrowprops=dict(arrowstyle='->', color='#fb7185', lw=1.2))
                 
    ax2.set_title('Average Memory Access Time (AMAT)', fontsize=13, fontweight='bold', color='#f8fafc', pad=15)
    ax2.set_ylabel('Cycles per Access', fontsize=11, fontweight='semibold', color='#cbd5e1')
    ax2.set_xticks(x_positions)
    ax2.set_xticklabels(workloads, rotation=15, ha='right', fontsize=9.5, color='#e2e8f0')
    ax2.set_ylim(0, 58)
    ax2.tick_params(colors='#94a3b8')
    ax2.grid(color='#334155', linestyle=':', linewidth=0.8, alpha=0.7, zorder=0)
    
    for bar, val in zip(bars2, amats):
        h = bar.get_height()
        ax2.annotate(f"{val:.2f} cyc",
                     xy=(bar.get_x() + bar.get_width() / 2, h),
                     xytext=(0, 5), textcoords="offset points",
                     ha='center', va='bottom', fontsize=9.5, fontweight='bold', color='#ffffff',
                     bbox=dict(boxstyle="round,pad=0.2", fc="#0f172a", ec="#475569", lw=0.8))
                     
    fig.suptitle('Parameterized 2-Way Cache Subsystem Performance (MEM_LATENCY = 20 Cycles)',
                 fontsize=14, fontweight='heavy', color='#ffffff', y=0.98)
                 
    plt.tight_layout(rect=[0, 0.03, 1, 0.93])
    out_path = os.path.join(proj_dir, "sim", "amat_comparison.png")
    plt.savefig(out_path, dpi=300, facecolor=fig.get_facecolor(), edgecolor='none')
    plt.close()
    print(f"[SUCCESS] Updated performance plot saved to: {out_path}")

def plot_waveform_snapshots(proj_dir):
    vcd_path = os.path.join(proj_dir, "sim", "cache_waves.vcd")
    if not os.path.isfile(vcd_path):
        print(f"[WARNING] VCD file not found at {vcd_path}, skipping waveform snapshot.")
        return
        
    target_signals = [
        'clk', 'req_valid', 'stall', 'hit_pulse', 'miss_pulse',
        'wb_pulse', 'resp_valid', 'cache_state', 'mem_req_valid', 'mem_resp_valid'
    ]
    
    print("[INFO] Parsing VCD waveform database...")
    vcd_data = parse_vcd_signals(vcd_path, target_signals)
    
    # State string map
    state_names = {0: 'IDLE', 1: 'COMPARE_TAG', 2: 'WRITEBACK', 3: 'ALLOCATE'}
    
    fig, (ax_hit, ax_miss) = plt.subplots(2, 1, figsize=(15, 9), dpi=300)
    fig.patch.set_facecolor('#0f172a')
    
    # -------------------------------------------------------------------------
    # Panel 1: Cache Hit (Zoom into 280 ns to 330 ns)
    # -------------------------------------------------------------------------
    t_start_hit = 280000 # 280 ns
    t_end_hit   = 330000 # 330 ns
    t_samples_hit = np.linspace(t_start_hit, t_end_hit, 2500)
    t_ns_hit = (t_samples_hit - t_start_hit) / 1000.0 # relative ns
    
    hit_signals = ['clk', 'req_valid', 'stall', 'cache_state', 'hit_pulse', 'resp_valid']
    sig_colors_hit = ['#94a3b8', '#38bdf8', '#f59e0b', '#a855f7', '#10b981', '#4ade80']
    
    ax_hit.set_facecolor('#1e293b')
    ax_hit.set_title('A. Cache Hit Timing Diagram (Sequential Sweep: 1–2 Cycle Turnaround)',
                     fontsize=12, fontweight='bold', color='#38bdf8', loc='left', pad=10)
                     
    for idx, (sig_name, color) in enumerate(zip(hit_signals, sig_colors_hit)):
        y_base = (len(hit_signals) - 1 - idx) * 1.5
        sig_data = sample_signal_at_times(t_samples_hit, vcd_data.get(sig_name, []))
        
        if sig_name == 'cache_state':
            # Step waveform
            y_norm = sig_data / 3.0
            ax_hit.step(t_ns_hit, y_base + y_norm * 0.9, where='post', color=color, linewidth=1.6)
            ax_hit.fill_between(t_ns_hit, y_base, y_base + y_norm * 0.9, step='post', color=color, alpha=0.25)
            # Annotate states
            last_st = -1
            for t_idx in range(0, len(t_samples_hit), 80):
                st = int(sig_data[t_idx])
                if st != last_st:
                    last_st = st
                    ax_hit.text(t_ns_hit[t_idx] + 0.3, y_base + 0.45, state_names.get(st, ''),
                                fontsize=8, color='#e2e8f0', fontweight='bold', va='center')
        else:
            ax_hit.step(t_ns_hit, y_base + sig_data * 0.9, where='post', color=color, linewidth=1.6)
            ax_hit.fill_between(t_ns_hit, y_base, y_base + sig_data * 0.9, step='post', color=color, alpha=0.25)
            
        ax_hit.text(-1.2, y_base + 0.45, sig_name, fontsize=9.5, fontweight='semibold',
                    color='#cbd5e1', ha='right', va='center')
                    
    ax_hit.set_xlim(-0.5, 50.5)
    ax_hit.set_ylim(-0.5, len(hit_signals) * 1.5)
    ax_hit.set_xlabel('Time (ns) [Clock Period = 10 ns]', fontsize=9.5, color='#94a3b8')
    ax_hit.get_yaxis().set_visible(False)
    ax_hit.tick_params(colors='#94a3b8')
    ax_hit.grid(color='#334155', linestyle=':', linewidth=0.7, alpha=0.7)
    
    # Hit Annotation Box
    ax_hit.annotate('Hit Response\n(delta = 2 cycles)', xy=(20.0, 0.45), xytext=(24.0, 1.8),
                    color='#4ade80', fontsize=8.5, fontweight='bold',
                    arrowprops=dict(arrowstyle='->', color='#4ade80', lw=1.2),
                    bbox=dict(boxstyle='round,pad=0.3', fc='#0f172a', ec='#4ade80', lw=0.9))
                    
    # -------------------------------------------------------------------------
    # Panel 2: Dirty Eviction Miss (Zoom into 11,870 ns to 12,360 ns: ~47 cycles)
    # -------------------------------------------------------------------------
    t_start_miss = 11870000 # 11870 ns
    t_end_miss   = 12360000 # 12360 ns
    t_samples_miss = np.linspace(t_start_miss, t_end_miss, 5000)
    t_ns_miss = (t_samples_miss - t_start_miss) / 1000.0 # relative ns
    
    miss_signals = [
        'clk', 'req_valid', 'stall', 'cache_state',
        'miss_pulse', 'wb_pulse', 'mem_req_valid', 'mem_resp_valid', 'resp_valid'
    ]
    sig_colors_miss = [
        '#94a3b8', '#38bdf8', '#f59e0b', '#a855f7',
        '#ef4444', '#f97316', '#06b6d4', '#22c55e', '#4ade80'
    ]
    
    ax_miss.set_facecolor('#1e293b')
    ax_miss.set_title('B. Dirty Eviction Miss Timing Diagram (Conflict/Thrashing: ~45-Cycle Turnaround with DRAM)',
                      fontsize=12, fontweight='bold', color='#fb7185', loc='left', pad=10)
                      
    for idx, (sig_name, color) in enumerate(zip(miss_signals, sig_colors_miss)):
        y_base = (len(miss_signals) - 1 - idx) * 1.4
        sig_data = sample_signal_at_times(t_samples_miss, vcd_data.get(sig_name, []))
        
        if sig_name == 'cache_state':
            y_norm = sig_data / 3.0
            ax_miss.step(t_ns_miss, y_base + y_norm * 0.85, where='post', color=color, linewidth=1.5)
            ax_miss.fill_between(t_ns_miss, y_base, y_base + y_norm * 0.85, step='post', color=color, alpha=0.25)
            # Label state regions
            ax_miss.text(3.0,   y_base + 0.42, 'IDLE', fontsize=7.5, color='#e2e8f0', fontweight='bold', va='center')
            ax_miss.text(18.0,  y_base + 0.42, 'COMPARE', fontsize=7.5, color='#e2e8f0', fontweight='bold', va='center')
            ax_miss.text(110.0, y_base + 0.65, 'WRITEBACK (20 cyc)', fontsize=7.5, color='#e2e8f0', fontweight='bold', va='center')
            ax_miss.text(330.0, y_base + 0.85, 'ALLOCATE (20 cyc)', fontsize=7.5, color='#e2e8f0', fontweight='bold', va='center')
            ax_miss.text(465.0, y_base + 0.42, 'IDLE', fontsize=7.5, color='#e2e8f0', fontweight='bold', va='center')
        else:
            ax_miss.step(t_ns_miss, y_base + sig_data * 0.85, where='post', color=color, linewidth=1.5)
            ax_miss.fill_between(t_ns_miss, y_base, y_base + sig_data * 0.85, step='post', color=color, alpha=0.25)
            
        ax_miss.text(-8.0, y_base + 0.42, sig_name, fontsize=9, fontweight='semibold',
                     color='#cbd5e1', ha='right', va='center')
                     
    ax_miss.set_xlim(-5.0, 505.0)
    ax_miss.set_ylim(-0.5, len(miss_signals) * 1.4)
    ax_miss.set_xlabel('Time (ns) [Clock Period = 10 ns; Total Transaction = ~450 ns / 45 Cycles]', fontsize=9.5, color='#94a3b8')
    ax_miss.get_yaxis().set_visible(False)
    ax_miss.tick_params(colors='#94a3b8')
    ax_miss.grid(color='#334155', linestyle=':', linewidth=0.7, alpha=0.7)
    
    # Annotations on miss phases
    ax_miss.axvspan(15.0, 245.0, color='#f97316', alpha=0.08, label='DRAM Writeback Phase')
    ax_miss.axvspan(245.0, 465.0, color='#06b6d4', alpha=0.08, label='DRAM Allocate Phase')
    
    ax_miss.annotate('wb_pulse\n(DRAM write complete)', xy=(245.0, 4.2), xytext=(210.0, 5.8),
                     color='#f97316', fontsize=8, fontweight='bold',
                     arrowprops=dict(arrowstyle='->', color='#f97316', lw=1.2),
                     bbox=dict(boxstyle='round,pad=0.25', fc='#0f172a', ec='#f97316', lw=0.8))
                     
    ax_miss.annotate('resp_valid\n(Read allocated & returned)', xy=(465.0, 0.42), xytext=(410.0, 2.0),
                     color='#4ade80', fontsize=8, fontweight='bold',
                     arrowprops=dict(arrowstyle='->', color='#4ade80', lw=1.2),
                     bbox=dict(boxstyle='round,pad=0.25', fc='#0f172a', ec='#4ade80', lw=0.8))
                     
    plt.tight_layout(rect=[0, 0.02, 1, 0.98])
    out_waves = os.path.join(proj_dir, "sim", "waveform_snapshot.png")
    plt.savefig(out_waves, dpi=300, facecolor=fig.get_facecolor(), edgecolor='none')
    plt.close()
    print(f"[SUCCESS] Waveform timing snapshot saved to: {out_waves}")

def main():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    proj_dir = os.path.dirname(script_dir)
    
    print("[STEP] Generating updated AMAT comparison plot...")
    plot_amat_comparison(proj_dir)
    
    print("[STEP] Generating waveform timing diagram from VCD...")
    plot_waveform_snapshots(proj_dir)
    
    print("[DONE] All visualization artifacts generated successfully.")

if __name__ == "__main__":
    main()
