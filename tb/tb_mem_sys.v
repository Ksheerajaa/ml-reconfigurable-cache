`timescale 1ns / 1ps
// ============================================================================
// Module Name:   tb_mem_sys
// Description:   Cycle-accurate self-checking testbench for the reconfigurable
//                cache subsystem (cache_controller + workload_tuner + memory).
//
//   - Golden reference model: every read is checked ($fatal on mismatch)
//   - Per-access latency bounds (time spent waiting on background memory work
//     or on a configuration flush is excluded):
//         hit <= 2, clean miss <= 25, dirty miss <= 48 cycles
//   - Per phase: accesses, hits, misses, write-backs, wall-clock cycles
//     (AMAT = cycles / accesses, including every stall), and energy:
//         E = 1.0 x (ways probed) + 40 x (line transfers) + 12 x (word writes)
//             + 0.02 x (active ways x cycles)           [arbitrary units]
//     The same constants are used by scripts/ml/cache_model.py.
//   - Plusargs:
//         TUNE_MODE=<0|1|2>  0 = baseline (preset 0), 1 = auto, 2 = manual
//         MAN_CFG=<n>        9-bit configuration word for TUNE_MODE=2
//         TRACE=1            dump every access to sim/workload_trace.csv
//     Output: sim/cache_metrics.csv (mode 0), sim/cache_metrics_auto.csv
//     (mode 1), sim/cache_metrics_cfg<n>.csv (mode 2)
// ============================================================================

module tb_mem_sys;

    localparam ADDR_WIDTH  = 32;
    localparam DATA_WIDTH  = 32;
    localparam LINE_WORDS  = 4;
    localparam NUM_SETS    = 16;
    localparam WAYS        = 4;
    localparam MEM_LATENCY = 20;
    localparam MEM_SIZE_KB = 64;
    localparam NPH         = 11;

    // Energy model constants (keep equal to scripts/ml/cache_model.py)
    localparam real E_PROBE = 1.0;
    localparam real E_LINE  = 40.0;
    localparam real E_WORD  = 12.0;
    localparam real E_LEAK  = 0.02;

    // ------------------------------------------------------------------------
    // Signals
    // ------------------------------------------------------------------------
    reg                   clk;
    reg                   rst_n;
    reg                   req_valid;
    reg                   req_we;
    reg  [ADDR_WIDTH-1:0] req_addr;
    reg  [DATA_WIDTH-1:0] req_wdata;
    wire                  resp_valid;
    wire [DATA_WIDTH-1:0] resp_rdata;
    wire                  stall;
    wire                  hit_pulse, miss_pulse, wb_pulse;

    reg  [1:0]            tune_mode;
    reg  [8:0]            man_cfg;
    wire [8:0]            cfg_active;
    wire [3:0]            tune_preset;
    wire [2:0]            active_ways;
    wire [15:0]           tune_windows, tune_changes;
    wire                  mem_op_line, mem_op_word, mem_wait;

    integer tune_mode_arg, man_cfg_arg, trace_arg, seed;

    reg [DATA_WIDTH-1:0] golden_mem [0:16383];

    // ------------------------------------------------------------------------
    // Counters
    // ------------------------------------------------------------------------
    integer global_cycles;
    integer accesses_cnt, hits_cnt, misses_cnt, wb_cnt, phase_tx_cnt;
    integer phase_start;
    integer line_ops, word_ops, probe_cnt, wayc_cnt;   // energy event counters
    integer preset_hist [0:15];

    integer csv_file, trace_file, wl_file;

    reg [8*32-1:0] phase_names [0:NPH-1];
    integer        res_accesses[0:NPH-1];
    integer        res_hits    [0:NPH-1];
    integer        res_misses  [0:NPH-1];
    integer        res_wb      [0:NPH-1];
    integer        res_cycles  [0:NPH-1];
    real           res_hitrate [0:NPH-1];
    real           res_amat    [0:NPH-1];
    real           res_energy  [0:NPH-1];

    // ------------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------------
    top_mem_sys #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .DATA_WIDTH  (DATA_WIDTH),
        .LINE_WORDS  (LINE_WORDS),
        .NUM_SETS    (NUM_SETS),
        .WAYS        (WAYS),
        .MEM_LATENCY (MEM_LATENCY),
        .MEM_SIZE_KB (MEM_SIZE_KB)
    ) dut (
        .clk          (clk),
        .rst_n        (rst_n),
        .req_valid    (req_valid),
        .req_we       (req_we),
        .req_addr     (req_addr),
        .req_wdata    (req_wdata),
        .resp_valid   (resp_valid),
        .resp_rdata   (resp_rdata),
        .stall        (stall),
        .hit_pulse    (hit_pulse),
        .miss_pulse   (miss_pulse),
        .wb_pulse     (wb_pulse),
        .tune_mode    (tune_mode),
        .man_cfg      (man_cfg),
        .cfg_active   (cfg_active),
        .tune_preset  (tune_preset),
        .active_ways  (active_ways),
        .tune_windows (tune_windows),
        .tune_changes (tune_changes),
        .mem_op_line  (mem_op_line),
        .mem_op_word  (mem_op_word),
        .mem_wait     (mem_wait)
    );

    // Waveform probes
    wire [2:0] cache_state    = dut.u_cache_ctrl.state;
    wire       mem_req_valid  = dut.mem_req_valid;
    wire       mem_req_we     = dut.mem_req_we;
    wire       mem_resp_valid = dut.mem_resp_valid;

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // Global cycle counter and per-cycle energy events
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            global_cycles <= 0;
        end else begin
            global_cycles <= global_cycles + 1;
            line_ops  = line_ops + mem_op_line;
            word_ops  = word_ops + mem_op_word;
            wayc_cnt  = wayc_cnt + active_ways;
        end
    end

    // ------------------------------------------------------------------------
    // Tasks
    // ------------------------------------------------------------------------
    task reset_phase_counters;
    begin
        accesses_cnt = 0;
        hits_cnt     = 0;
        misses_cnt   = 0;
        wb_cnt       = 0;
        phase_tx_cnt = 0;
        line_ops     = 0;
        word_ops     = 0;
        probe_cnt    = 0;
        wayc_cnt     = 0;
        phase_start  = global_cycles;
    end
    endtask

    task check_timing_bounds(
        input [8*8-1:0]        op_type,
        input [ADDR_WIDTH-1:0] addr,
        input integer          delta,
        input                  was_hit,
        input                  was_miss,
        input                  was_wb
    );
    integer lim;
    begin
        lim = was_hit ? 2 : (was_miss && was_wb) ? 48 : 25;
        if (delta > lim) begin
            $display("\n[FATAL TIMING ERROR] %0s 0x%08h: %0d cycles (max %0d, hit=%0d miss=%0d wb=%0d cfg=%b)",
                     op_type, addr, delta, lim, was_hit, was_miss, was_wb, cfg_active);
            $fatal(1, "Architectural latency bound violated.");
        end
    end
    endtask

    task log_tx(
        input [8*32-1:0]       pname,
        input integer          tx_num,
        input [ADDR_WIDTH-1:0] addr,
        input [8*8-1:0]        op_type,
        input                  was_hit,
        input                  was_miss,
        input                  was_wb,
        input integer          c_start,
        input integer          c_end,
        input integer          delta
    );
    reg [8*12-1:0] status_str;
    begin
        status_str = was_hit ? "HIT" : (was_miss && was_wb) ? "DIRTY_MISS" : "CLEAN_MISS";
        if (trace_file)
            $fwrite(trace_file, "%0s,%0d,0x%08h,%0s,%0s,%0d,%0d,%0d\n",
                    pname, tx_num, addr, op_type, status_str, c_start, c_end, delta);
    end
    endtask

    // One CPU access (read or write) with checking
    task cpu_access(
        input                   we,
        input  [ADDR_WIDTH-1:0] addr,
        input  [DATA_WIDTH-1:0] wdata,
        input  integer          p_idx
    );
    integer t_start, t_end, delta, waitc;
    reg was_hit, was_miss, was_wb;
    reg [DATA_WIDTH-1:0] data, expected;
    begin
        @(posedge clk);
        t_start = global_cycles;
        waitc   = 0;
        while (stall) begin
            if (mem_wait) waitc = waitc + 1;
            @(posedge clk);
        end

        was_hit  = 1'b0;
        was_miss = 1'b0;
        was_wb   = 1'b0;
        if (wl_file) $fwrite(wl_file, "%0d,%0d,%0d\n", p_idx, we, addr);

        req_valid <= 1'b1;
        req_we    <= we;
        req_addr  <= addr;
        req_wdata <= wdata;
        if (we) golden_mem[addr[15:2]] = wdata;

        @(posedge clk);
        req_valid <= 1'b0;
        req_we    <= 1'b0;

        while (!resp_valid) begin
            if (hit_pulse)  was_hit  = 1'b1;
            if (miss_pulse) was_miss = 1'b1;
            if (wb_pulse)   was_wb   = 1'b1;
            if (mem_wait)   waitc    = waitc + 1;
            @(posedge clk);
        end
        if (hit_pulse)  was_hit  = 1'b1;
        if (miss_pulse) was_miss = 1'b1;
        if (wb_pulse)   was_wb   = 1'b1;
        data      = resp_rdata;
        probe_cnt = probe_cnt + active_ways;
        preset_hist[tune_preset] = preset_hist[tune_preset] + 1;

        t_end = global_cycles;
        delta = t_end - t_start;

        accesses_cnt = accesses_cnt + 1;
        if (was_hit)  hits_cnt   = hits_cnt + 1;
        if (was_miss) misses_cnt = misses_cnt + 1;
        if (was_wb)   wb_cnt     = wb_cnt + 1;

        if (!we) begin
            expected = golden_mem[addr[15:2]];
            if (data !== expected) begin
                $display("\n[ASSERTION FAILURE] Read mismatch at %0t: addr 0x%08h expected 0x%08h got 0x%08h (cfg %b)",
                         $time, addr, expected, data, cfg_active);
                $fatal(1, "Golden memory mismatch detected! Aborting simulation.");
            end
        end

        check_timing_bounds(we ? "WRITE" : "READ", addr, delta - waitc, was_hit, was_miss, was_wb);

        if (phase_tx_cnt < 10)
            log_tx(phase_names[p_idx], phase_tx_cnt + 1, addr, we ? "WRITE" : "READ",
                   was_hit, was_miss, was_wb, t_start, t_end, delta);
        phase_tx_cnt = phase_tx_cnt + 1;
    end
    endtask

    task cpu_write(input [ADDR_WIDTH-1:0] addr, input [DATA_WIDTH-1:0] data, input integer p);
        cpu_access(1'b1, addr, data, p);
    endtask

    task cpu_read(input [ADDR_WIDTH-1:0] addr, input integer p);
        cpu_access(1'b0, addr, 32'd0, p);
    endtask

    task record_phase(input integer p);
    begin
        res_accesses[p] = accesses_cnt;
        res_hits[p]     = hits_cnt;
        res_misses[p]   = misses_cnt;
        res_wb[p]       = wb_cnt;
        res_cycles[p]   = global_cycles - phase_start;
        res_hitrate[p]  = (hits_cnt * 100.0) / accesses_cnt;
        res_amat[p]     = (res_cycles[p] * 1.0) / accesses_cnt;
        res_energy[p]   = E_PROBE * probe_cnt + E_LINE * line_ops + E_WORD * word_ops + E_LEAK * wayc_cnt;
        if (csv_file)
            $fwrite(csv_file, "%0s,%0d,%0d,%0d,%0d,%0.2f,%0.2f,%0d,%0.1f\n",
                    phase_names[p], res_accesses[p], res_hits[p], res_misses[p], res_wb[p],
                    res_hitrate[p], res_amat[p], res_cycles[p], res_energy[p]);
        $display("    Phase %0d: %0d acc, %0d hits, %0d misses, %0d WBs, hit %0.2f%%, AMAT %0.2f, cycles %0d, energy %0.1f, cfg %b",
                 p + 1, res_accesses[p], res_hits[p], res_misses[p], res_wb[p], res_hitrate[p],
                 res_amat[p], res_cycles[p], res_energy[p], cfg_active);
    end
    endtask

    task start_phase(input integer p, input [8*32-1:0] name);
    begin
        phase_names[p] = name;
        reset_phase_counters();
        $display("\n>>> Phase %0d: %0s", p + 1, name);
    end
    endtask

    // ------------------------------------------------------------------------
    // Stimulus
    // ------------------------------------------------------------------------
    integer w, i, r;
    reg [8*40-1:0] csv_name;
    reg [ADDR_WIDTH-1:0] a;

    initial begin
        for (w = 0; w < 16384; w = w + 1)
            golden_mem[w] = 32'h5A00_0000 | ((w * 4) & 32'h00FF_FFFF);
        for (w = 0; w < 16; w = w + 1)
            preset_hist[w] = 0;
        line_ops = 0; word_ops = 0; wayc_cnt = 0; probe_cnt = 0;

        $dumpfile("sim/cache_waves.vcd");
        $dumpvars(0, clk, rst_n, req_valid, req_we, req_addr, req_wdata,
                     resp_valid, resp_rdata, stall, hit_pulse, miss_pulse, wb_pulse,
                     cache_state, mem_req_valid, mem_req_we, mem_resp_valid, cfg_active);

        if (!$value$plusargs("TUNE_MODE=%d", tune_mode_arg)) tune_mode_arg = 0;
        if (!$value$plusargs("MAN_CFG=%d", man_cfg_arg))     man_cfg_arg   = 2;
        if (!$value$plusargs("TRACE=%d", trace_arg))         trace_arg     = 0;
        tune_mode = tune_mode_arg[1:0];
        man_cfg   = man_cfg_arg[8:0];
        seed      = 12345;

        req_valid = 1'b0;
        req_we    = 1'b0;
        req_addr  = 32'd0;
        req_wdata = 32'd0;
        rst_n = 1'b0;
        #25;
        rst_n = 1'b1;
        #20;

        $display("\n================================================================================");
        $display("   RECONFIGURABLE CACHE VERIFICATION  (tuner mode %0d: %0s, man_cfg %b)", tune_mode,
                 (tune_mode == 2'd1) ? "AUTO" : (tune_mode == 2'd2) ? "MANUAL" : "BASELINE", man_cfg);
        $display("================================================================================");

        if (tune_mode == 2'd1)
            csv_file = $fopen("sim/cache_metrics_auto.csv", "w");
        else if (tune_mode == 2'd2) begin
            $sformat(csv_name, "sim/cache_metrics_cfg%0d.csv", man_cfg);
            csv_file = $fopen(csv_name, "w");
        end
        else
            csv_file = $fopen("sim/cache_metrics.csv", "w");
        trace_file = $fopen((tune_mode == 2'd0) ? "sim/tx_trace.csv" : "sim/tx_trace_tuned.csv", "w");
        wl_file    = trace_arg ? $fopen("sim/workload_trace.csv", "w") : 0;
        if (csv_file)
            $fwrite(csv_file, "Workload,Accesses,Hits,Misses,Writebacks,HitRatePct,AMAT,Cycles,Energy\n");
        if (trace_file)
            $fwrite(trace_file, "Phase,TxNum,Address,OpType,Status,CycleStart,CycleEnd,DeltaCycles\n");
        if (wl_file)
            $fwrite(wl_file, "phase,we,addr\n");

        // PHASE 1: sequential sweep, 64 writes then 64 reads (256 B)
        start_phase(0, "Sequential Sweep");
        for (i = 0; i < 64; i = i + 1) cpu_write(i * 4, 32'h1100_0000 + i, 0);
        for (i = 0; i < 64; i = i + 1) cpu_read(i * 4, 0);
        record_phase(0);

        // PHASE 2: strided sweep (16 B line stride, 256 B set aliasing)
        start_phase(1, "Strided Sweep");
        for (i = 0; i < 16; i = i + 1) cpu_write(32'h1000 + i * 16, 32'h2200_0000 + i, 1);
        for (i = 0; i < 16; i = i + 1) cpu_read(32'h1000 + i * 16, 1);
        for (i = 0; i < 8; i = i + 1) begin
            cpu_write(32'h2000 + i * 16, 32'h3300_0000 + i, 1);
            cpu_write(32'h2100 + i * 16, 32'h4400_0000 + i, 1);
        end
        for (i = 0; i < 8; i = i + 1) begin
            cpu_read(32'h2000 + i * 16, 1);
            cpu_read(32'h2100 + i * 16, 1);
        end
        record_phase(1);

        // PHASE 3: conflict / thrashing, 3 tags on set 0
        start_phase(2, "Conflict / Thrashing");
        for (i = 0; i < 10; i = i + 1) begin
            cpu_write(32'h0000, 32'hA000_0000 + i, 2);
            cpu_write(32'h0100, 32'hB000_0000 + i, 2);
            cpu_write(32'h0200, 32'hC000_0000 + i, 2);
        end
        cpu_read(32'h0000, 2);
        cpu_read(32'h0100, 2);
        cpu_read(32'h0200, 2);
        record_phase(2);

        $dumpoff;

        // PHASE 4: random access over 4 KB, 30% writes (fixed seed)
        start_phase(3, "Random Access");
        for (i = 0; i < 500; i = i + 1) begin
            r = $random(seed);
            a = ((r & 32'h7FFF_FFFF) % 1024) * 4;
            r = $random(seed);
            if (((r & 32'h7FFF_FFFF) % 100) < 30) cpu_write(a, 32'h7700_0000 + i, 3);
            else                                  cpu_read(a, 3);
        end
        record_phase(3);

        // PHASE 5: streaming scan, 512 sequential reads over 2 KB (no reuse)
        start_phase(4, "Streaming Scan");
        for (i = 0; i < 512; i = i + 1) cpu_read(32'h4000 + i * 4, 4);
        record_phase(4);

        // PHASE 6: aliased arrays c[i] = a[i] + b[i], 3 x 256 B on the same sets, 4 passes
        start_phase(5, "Aliased Arrays");
        for (w = 0; w < 4; w = w + 1)
            for (i = 0; i < 64; i = i + 1) begin
                cpu_read(32'h8000 + i * 4, 5);
                cpu_read(32'h8100 + i * 4, 5);
                cpu_write(32'h8200 + i * 4, 32'h6600_0000 + (w << 8) + i, 5);
            end
        for (i = 0; i < 64; i = i + 1) cpu_read(32'h8200 + i * 4, 5);
        record_phase(5);

        // PHASE 7: small hot loop, 128 B (8 lines) read 12 times: fits in 1 way
        start_phase(6, "Small Loop");
        for (w = 0; w < 12; w = w + 1)
            for (i = 0; i < 32; i = i + 1) cpu_read(32'h9000 + i * 4, 6);
        record_phase(6);

        // PHASE 8: strided scan, one word every 64 B over 16 KB (stride prefetch)
        start_phase(7, "Stride-64B Scan");
        for (i = 0; i < 256; i = i + 1) cpu_read(32'hA000 + i * 64, 7);
        record_phase(7);

        // PHASE 9: memset, 512 sequential writes over 2 KB (write stream)
        start_phase(8, "Memset Stream");
        for (i = 0; i < 512; i = i + 1) cpu_write(32'hE000 + i * 4, 32'h8800_0000 + i, 8);
        record_phase(8);

        // PHASE 10: hot table reads + sparse scattered writes (log / histogram)
        start_phase(9, "Table + Sparse Writes");
        for (i = 0; i < 384; i = i + 1) begin
            cpu_read(32'h0400 + (i % 64) * 4, 9);
            if ((i % 2) == 1) begin
                r = $random(seed);
                cpu_write(32'h4000 + ((r & 32'h7FFF_FFFF) % 1024) * 16, 32'h9900_0000 + i, 9);
            end
        end
        record_phase(9);

        // PHASE 11: cyclic loop over 1.5 KB (6 lines per set) x 4: LRU thrashes
        start_phase(10, "Large Cyclic Loop");
        for (w = 0; w < 4; w = w + 1)
            for (i = 0; i < 96; i = i + 1) cpu_read(32'hC000 + i * 16, 10);
        record_phase(10);

        if (csv_file)   $fclose(csv_file);
        if (trace_file) $fclose(trace_file);
        if (wl_file)    $fclose(wl_file);

        // Summary
        $display("\n=============================================================================================================");
        $display("                                     CACHE PERFORMANCE SUMMARY REPORT");
        $display("=============================================================================================================");
        $display("%-25s | %8s | %6s | %6s | %5s | %8s | %7s | %8s | %10s",
                 "Workload", "Accesses", "Hits", "Misses", "WBs", "Hit %", "AMAT", "Cycles", "Energy");
        $display("--------------------------+----------+--------+--------+-------+----------+---------+----------+-----------");
        for (i = 0; i < NPH; i = i + 1)
            $display("%-25s | %8d | %6d | %6d | %5d | %7.2f%% | %7.2f | %8d | %10.1f",
                     phase_names[i], res_accesses[i], res_hits[i], res_misses[i], res_wb[i],
                     res_hitrate[i], res_amat[i], res_cycles[i], res_energy[i]);
        $display("=============================================================================================================");
        $display("Tuner: mode %0d, %0d windows, %0d configuration changes", tune_mode, tune_windows, tune_changes);
        if (tune_mode == 2'd1)
            for (i = 0; i < 16; i = i + 1)
                if (preset_hist[i] > 0) $display("  preset %0d used for %0d accesses", i, preset_hist[i]);
        $display("ALL %0d TEST PHASES PASSED WITH ZERO GOLDEN MODEL MISMATCHES & ZERO TIMING VIOLATIONS!", NPH);
        $display("=============================================================================================================\n");

        #50;
        $finish;
    end

endmodule
