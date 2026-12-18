`timescale 1ns / 1ps
// ============================================================================
// Module Name:   workload_tuner
// Description:   Workload-aware cache configuration engine ("ML" component).
//
//   Watches every completed CPU access (event port of cache_controller) and,
//   at the end of every WINDOW-access window, chooses the cache configuration
//   (associativity, replacement policy, write policy, prefetch, bypass) that
//   suits the running application.
//
//   1. Feature extraction (per window, all counts 0..WINDOW):
//      * UMON shadow directory: 4-way true-LRU tag directory (8-bit partial
//        tags) that sees the same accesses. The LRU stack position of each hit
//        gives, in one pass, the misses the application WOULD have with 1, 2
//        and 4 ways (m1, m2, m4), whatever configuration is running.
//      * seq   : accesses that move to the next line (streaming)
//      * strd  : accesses that repeat the previous line-to-line stride (> 1)
//      * newl  : accesses that touch a different line from the previous one
//      * wr    : writes;  wmiss : writes that miss even in 4 ways
//   2. Classifier: a decision tree trained offline (scripts/ml/train_tuner.py)
//      on synthetic application traces. Labels come from an oracle that runs
//      every preset through a cycle/energy model of this cache and picks the
//      one with the lowest (cycles + energy) cost. The tree is compiled into
//      rtl/tuner_model.vh as comparators on the features above.
//      The tree runs one cycle after the window end, from registered features.
//   3. Hysteresis: a new preset is applied only after the tree picks it for
//      HYST windows in a row (switching costs a flush when ways shrink).
//   4. Preset ROM: preset id -> 9-bit cache configuration word.
//   5. Way sizing (power gating): the extra misses 1 way / 2 ways would have
//      had in each window (x1 = m1 - m4, x2 = m2 - m4) are smoothed,
//      E = E - E/8 + 2x (1/16-miss units). For a PLRU preset the way count is
//      capped: shrink when the smaller size's smoothed extra misses are
//      <= WS_LO, grow when the current size's exceed WS_HI or one window shows
//      >= WS_FAST. The gap between WS_LO and WS_HI stops a workload that sits
//      near one threshold from flip-flopping. Ways above the cap are flushed and
//      power-gated by the cache (way_power_en). The UMON keeps measuring all
//      4 ways, so a growing working set is seen while ways are off.
//
//   mode: 2'b00 OFF    -> preset 0 (4-way PLRU write-back, the baseline)
//         2'b01 AUTO   -> learned preset
//         2'b10 MANUAL -> man_cfg
//         2'b11 AUTO
// ============================================================================

module workload_tuner #(
    parameter LINE_ADDR_BITS = 28,
    parameter NUM_SETS       = 16,
    parameter WINDOW         = 32,   // accesses per decision window
    parameter HYST           = 2,    // windows a new choice must persist
    parameter WS_LO          = 12,   // way sizing: shrink at <= 0.75 extra misses / window (x16)
    parameter WS_HI          = 32,   // way sizing: grow at > 2.0 extra misses / window (x16)
    parameter WS_FAST        = 8     // way sizing: grow at once on >= 8 extra misses in a window
)(
    input  wire                      clk,
    input  wire                      rst_n,
    input  wire [1:0]                mode,
    input  wire [8:0]                man_cfg,

    // Event port from cache_controller (registered here, one cycle late)
    input  wire                      ev_valid_i,
    input  wire                      ev_we_i,
    input  wire [LINE_ADDR_BITS-1:0] ev_line_i,

    // Configuration to the cache
    output reg  [8:0]                cfg,
    output reg  [3:0]                preset,        // preset id in use (AUTO)

    // Observability
    output reg  [15:0]               windows_seen,
    output reg  [15:0]               cfg_changes
);

    localparam SET_BITS = $clog2(NUM_SETS);
    localparam PT_BITS  = 8;                    // partial tag width
    localparam CB       = $clog2(WINDOW) + 1;   // feature counter width

    `include "tuner_model.vh"

    // ------------------------------------------------------------------------
    // Preset ROM  {bypass, pf[1:0], nwa, wt, repl[1:0], ways[1:0]}
    // ------------------------------------------------------------------------
    function [8:0] preset_cfg;
        input [3:0] id;
        begin
            case (id)
                4'd0:  preset_cfg = 9'b0_00_0_0_00_10;  // 4w PLRU  WB             (baseline)
                4'd1:  preset_cfg = 9'b0_00_0_0_00_01;  // 2w PLRU  WB
                4'd2:  preset_cfg = 9'b0_00_0_0_00_00;  // 1w (direct mapped)
                4'd3:  preset_cfg = 9'b0_00_0_0_11_10;  // 4w BIP   WB             (thrash-resistant)
                4'd4:  preset_cfg = 9'b0_00_0_0_11_01;  // 2w BIP   WB
                4'd5:  preset_cfg = 9'b0_01_0_0_00_10;  // 4w PLRU  next-line prefetch
                4'd6:  preset_cfg = 9'b1_01_0_0_00_00;  // 1w next-line prefetch + bypass (streaming)
                4'd7:  preset_cfg = 9'b0_10_0_0_00_10;  // 4w PLRU  stride prefetch
                4'd8:  preset_cfg = 9'b1_01_1_1_00_00;  // 1w WT+NWA next-line + bypass (stream in/out)
                4'd9:  preset_cfg = 9'b0_00_0_0_10_10;  // 4w random
                4'd10: preset_cfg = 9'b0_00_0_0_01_10;  // 4w FIFO
                4'd11: preset_cfg = 9'b0_01_0_0_00_01;  // 2w PLRU  next-line prefetch
                4'd12: preset_cfg = 9'b0_00_1_0_00_10;  // 4w PLRU  no-write-allocate (sparse writes)
                4'd13: preset_cfg = 9'b0_10_0_0_00_00;  // 1w stride prefetch
                default: preset_cfg = 9'b0_00_0_0_00_10;
            endcase
        end
    endfunction

    // ------------------------------------------------------------------------
    // Input register
    // ------------------------------------------------------------------------
    reg                      ev_valid, ev_we;
    reg [LINE_ADDR_BITS-1:0] ev_line;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ev_valid <= 1'b0;
            ev_we    <= 1'b0;
            ev_line  <= {LINE_ADDR_BITS{1'b0}};
        end else begin
            ev_valid <= ev_valid_i;
            ev_we    <= ev_we_i;
            ev_line  <= ev_line_i;
        end
    end

    // ------------------------------------------------------------------------
    // UMON shadow directory: 4-way true LRU, ages are a permutation of 0..3
    // ------------------------------------------------------------------------
    reg [PT_BITS-1:0] s_tag   [0:NUM_SETS-1][0:3];
    reg               s_valid [0:NUM_SETS-1][0:3];
    reg [1:0]         s_age   [0:NUM_SETS-1][0:3];

    wire [SET_BITS-1:0] e_set = ev_line[SET_BITS-1:0];
    wire [PT_BITS-1:0]  e_tag = ev_line[SET_BITS +: PT_BITS];

    wire [3:0] s_hv;
    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : g_sh
            assign s_hv[g] = s_valid[e_set][g] && (s_tag[e_set][g] == e_tag);
        end
    endgenerate
    wire       s_hit  = |s_hv;
    wire [1:0] s_hway = s_hv[3] ? 2'd3 : s_hv[2] ? 2'd2 : s_hv[1] ? 2'd1 : 2'd0;
    wire [1:0] s_pos  = s_age[e_set][s_hway];                   // LRU stack position of a hit
    wire [1:0] s_vway = (s_age[e_set][0] == 2'd3) ? 2'd0 :
                        (s_age[e_set][1] == 2'd3) ? 2'd1 :
                        (s_age[e_set][2] == 2'd3) ? 2'd2 : 2'd3;
    wire [1:0] s_way  = s_hit ? s_hway : s_vway;
    wire [1:0] s_ref  = s_hit ? s_pos  : 2'd3;                  // ages below this move up

    // ------------------------------------------------------------------------
    // Window feature counters
    // ------------------------------------------------------------------------
    reg [CB-1:0] n_acc;
    reg [CB-1:0] c_h0, c_h01, c_h4, c_seq, c_strd, c_newl, c_wr, c_wmiss;
    reg [LINE_ADDR_BITS-1:0] prev_line;
    reg [7:0]                prev_delta;

    wire [LINE_ADDR_BITS-1:0] d_full = ev_line - prev_line;
    wire new_line  = (ev_line != prev_line);
    wire is_seq    = new_line && (d_full == 1);
    wire d_small   = (&d_full[LINE_ADDR_BITS-1:7]) | ~(|d_full[LINE_ADDR_BITS-1:7]);
    wire is_strd   = new_line && !is_seq && d_small && (d_full[7:0] == prev_delta);

    // counts including the current event
    wire [CB-1:0] h0_n    = c_h0    + (s_hit && s_pos == 2'd0);
    wire [CB-1:0] h01_n   = c_h01   + (s_hit && s_pos <= 2'd1);
    wire [CB-1:0] h4_n    = c_h4    + s_hit;
    wire [CB-1:0] seq_n   = c_seq   + is_seq;
    wire [CB-1:0] strd_n  = c_strd  + is_strd;
    wire [CB-1:0] newl_n  = c_newl  + new_line;
    wire [CB-1:0] wr_n    = c_wr    + ev_we;
    wire [CB-1:0] wmiss_n = c_wmiss + (ev_we && !s_hit);

    wire win_end = ev_valid && (n_acc == WINDOW - 1);

    // features: misses with 1 / 2 / 4 ways
    wire [CB-1:0] f_m1 = WINDOW - h0_n;
    wire [CB-1:0] f_m2 = WINDOW - h01_n;
    wire [CB-1:0] f_m4 = WINDOW - h4_n;

    // Features are registered at the window end; the tree is evaluated in the
    // next cycle from these registers (keeps it off the shadow-update path).
    reg           dec_valid;
    reg  [CB-1:0] q_m1, q_m2, q_m4, q_seq, q_strd, q_newl, q_wr, q_wmiss;
    wire [3:0]    pick = cfg_decide(q_m1, q_m2, q_m4, q_seq, q_strd, q_newl, q_wr, q_wmiss);

    // ------------------------------------------------------------------------
    // Decision, hysteresis and output configuration
    // ------------------------------------------------------------------------
    reg [3:0] cand;
    reg [3:0] cand_cnt;
    wire      auto = mode[0];

    // way cap: 0 = 1 way, 1 = 2 ways, 2 = 4 ways
    reg  [1:0] wcap;
    reg  [9:0] e1, e2;                  // smoothed extra misses, 1/16 units
    wire [CB-1:0] x1 = q_m1 - q_m4;
    wire [CB-1:0] x2 = q_m2 - q_m4;
    wire [11:0] e1_s = {2'b00, e1} - {5'd0, e1[9:3]} + {{(11-CB){1'b0}}, x1, 1'b0};
    wire [11:0] e2_s = {2'b00, e2} - {5'd0, e2[9:3]} + {{(11-CB){1'b0}}, x2, 1'b0};
    wire [9:0]  e1_n = (e1_s > 12'd1023) ? 10'd1023 : e1_s[9:0];
    wire [9:0]  e2_n = (e2_s > 12'd1023) ? 10'd1023 : e2_s[9:0];
    wire g1 = (e1_n > WS_HI) || (x1 >= WS_FAST);   // 1 way is not enough
    wire g2 = (e2_n > WS_HI) || (x2 >= WS_FAST);   // 2 ways are not enough
    wire s1 = (e1_n <= WS_LO);
    wire s2 = (e2_n <= WS_LO);
    reg  [1:0] cap_n;
    always @(*) begin
        cap_n = wcap;
        case (wcap)
            2'd0:    if (g1) cap_n = g2 ? 2'd2 : 2'd1;
            2'd1:    if (g2) cap_n = 2'd2; else if (s1) cap_n = 2'd0;
            default: if (s1) cap_n = 2'd0; else if (s2) cap_n = 2'd1;
        endcase
    end

    wire [8:0] p_cfg  = preset_cfg(preset);
    wire [1:0] p_ways = (p_cfg[1:0] == 2'd3) ? 2'd2 : p_cfg[1:0];
    wire [8:0] a_cfg  = (p_cfg[3:2] == 2'b00) ?
                        {p_cfg[8:2], (wcap < p_ways) ? wcap : p_ways} : p_cfg;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            cfg <= 9'b0_00_0_0_00_10;
        else
            cfg <= auto ? a_cfg : (mode == 2'b10) ? man_cfg : preset_cfg(4'd0);
    end

    // Decision + hysteresis (one cycle after the window end)
    reg p_chg, w_chg;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            preset      <= 4'd0;
            cand        <= 4'd0;
            cand_cnt    <= 4'd0;
            wcap        <= 2'd2;
            e1          <= 10'd512;
            e2          <= 10'd512;
            cfg_changes <= 16'd0;
        end else if (dec_valid && auto) begin
            p_chg = 1'b0;
            w_chg = 1'b0;
            // preset (tree output)
            if (pick == preset) begin
                cand_cnt <= 4'd0;
            end else if ((pick == cand) && (cand_cnt + 1'b1 >= HYST)) begin
                preset   <= pick;
                cand_cnt <= 4'd0;
                p_chg    = 1'b1;
            end else if (pick == cand) begin
                cand_cnt <= cand_cnt + 1'b1;
            end else begin
                cand     <= pick;
                cand_cnt <= 4'd1;
                if (HYST <= 1) begin
                    preset   <= pick;
                    cand_cnt <= 4'd0;
                    p_chg    = 1'b1;
                end
            end
            // way cap (UMON, smoothed)
            e1    <= e1_n;
            e2    <= e2_n;
            wcap  <= cap_n;
            w_chg = (cap_n != wcap);
            cfg_changes <= cfg_changes + p_chg + w_chg;
        end
    end

    integer i, j;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dec_valid    <= 1'b0;
            q_m1 <= {CB{1'b0}}; q_m2 <= {CB{1'b0}}; q_m4 <= {CB{1'b0}}; q_seq <= {CB{1'b0}};
            q_strd <= {CB{1'b0}}; q_newl <= {CB{1'b0}}; q_wr <= {CB{1'b0}}; q_wmiss <= {CB{1'b0}};
            n_acc        <= {CB{1'b0}};
            c_h0         <= {CB{1'b0}};
            c_h01        <= {CB{1'b0}};
            c_h4         <= {CB{1'b0}};
            c_seq        <= {CB{1'b0}};
            c_strd       <= {CB{1'b0}};
            c_newl       <= {CB{1'b0}};
            c_wr         <= {CB{1'b0}};
            c_wmiss      <= {CB{1'b0}};
            prev_line    <= {LINE_ADDR_BITS{1'b0}};
            prev_delta   <= 8'd0;
            windows_seen <= 16'd0;
            for (i = 0; i < NUM_SETS; i = i + 1)
                for (j = 0; j < 4; j = j + 1) begin
                    s_tag[i][j]   <= {PT_BITS{1'b0}};
                    s_valid[i][j] <= 1'b0;
                    s_age[i][j]   <= j[1:0];
                end
        end else begin
          dec_valid <= ev_valid && win_end;
          if (ev_valid) begin
            // ---------------- shadow directory update ----------------
            for (j = 0; j < 4; j = j + 1) begin
                if (j[1:0] == s_way)
                    s_age[e_set][j] <= 2'd0;
                else if (s_age[e_set][j] < s_ref)
                    s_age[e_set][j] <= s_age[e_set][j] + 1'b1;
            end
            if (!s_hit) begin
                s_tag[e_set][s_vway]   <= e_tag;
                s_valid[e_set][s_vway] <= 1'b1;
            end

            prev_line <= ev_line;
            if (new_line) prev_delta <= d_full[7:0];

            // ---------------- window bookkeeping ----------------
            if (win_end) begin
                n_acc   <= {CB{1'b0}};
                c_h0    <= {CB{1'b0}};
                c_h01   <= {CB{1'b0}};
                c_h4    <= {CB{1'b0}};
                c_seq   <= {CB{1'b0}};
                c_strd  <= {CB{1'b0}};
                c_newl  <= {CB{1'b0}};
                c_wr    <= {CB{1'b0}};
                c_wmiss <= {CB{1'b0}};
                windows_seen <= windows_seen + 1'b1;
                q_m1 <= f_m1;   q_m2 <= f_m2;     q_m4 <= f_m4;   q_seq <= seq_n;
                q_strd <= strd_n; q_newl <= newl_n; q_wr <= wr_n; q_wmiss <= wmiss_n;
            end else begin
                n_acc   <= n_acc + 1'b1;
                c_h0    <= h0_n;
                c_h01   <= h01_n;
                c_h4    <= h4_n;
                c_seq   <= seq_n;
                c_strd  <= strd_n;
                c_newl  <= newl_n;
                c_wr    <= wr_n;
                c_wmiss <= wmiss_n;
            end
          end
        end
    end

endmodule
