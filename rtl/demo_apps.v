`timescale 1ns / 1ps
// ============================================================================
// Module Name:   demo_apps
// Description:   Live reconfiguration demo for the ZedBoard. Runs one of 8
//                synthetic "applications" (access patterns) on the cache
//                without pause and measures, over windows of 2^WIN_BITS
//                accesses, the hit rate, cycles per access and energy per
//                access (same event energy model as the testbench:
//                E = 1 x ways probed + 40 x line transfers + 12 x word writes
//                    + 0.02 x powered ways per cycle).
//
//   app  name (OLED)     field      what it imitates and its access pattern
//                                   (demo region 0x4000-0x7FFF)
//   0    VIDEO STREAM    media      plays video: reads each frame once, in order
//                                   (4 B sequential reads over 16 KB, no reuse)
//   1    DSP FIR FILTER  DSP        digital filter: the same coefficients and
//                                   samples again and again (reads, 512 B loop)
//   2    MOTOR CONTROL   robotics   motor control loop: tiny working set
//                                   (reads, 128 B loop)
//   3    CAN GATEWAY     automotive CAN-bus gateway: messages with random IDs,
//                                   mailboxes read and updated (random words in
//                                   8 KB, 3/8 writes)
//   4    JPEG DECODE     imaging    random look-ups in a small decode table plus
//                                   writing the output pixels (512 B table reads
//                                   + writes, 64 B step)
//   5    IMAGE ROTATE    graphics   reads down an image column: rows 256 B apart
//                                   all land in the same cache set (5 lines,
//                                   round robin)
//   6    CAMERA CAPTURE  vision     camera writes incoming frames to memory
//                                   (writes, 16 B step over 16 KB)
//   7    AI NEURAL NET   AI         walks layer weights twice the cache size
//                                   (reads looping over 2 KB, 16 B step)
//
//   Each pattern was checked with the cycle-exact Python model (scripts/ml).
//   The app advances every 2^PERIOD_BITS cycles unless hold = 1; next_app
//   (one-cycle pulse) advances it at once. Metrics restart on an app change
//   or a tuner-mode change.
// ============================================================================

module demo_apps #(
    parameter PERIOD_BITS = 29,     // 2^29 cycles = 5.4 s at 100 MHz
    parameter WIN_BITS    = 14      // metrics window: 16384 accesses
)(
    input  wire        clk,
    input  wire        rst_n,       // low = idle (not the cache owner)
    input  wire        hold,
    input  wire        next_app,
    input  wire [1:0]  tune_mode,

    output reg         req_valid,
    output reg         req_we,
    output reg  [31:0] req_addr,
    output wire [31:0] req_wdata,
    input  wire        resp_valid,
    input  wire        stall,

    // cache events for the metrics
    input  wire        hit_pulse,
    input  wire [2:0]  active_ways,
    input  wire        mem_op_line,
    input  wire        mem_op_word,

    output reg  [2:0]  app,
    output reg  [13:0] hit_pct,     // 0..100
    output reg  [13:0] cyc100,      // cycles per access x 100
    output reg  [13:0] e100,        // energy per access x 100
    output reg         metrics_valid
);

    localparam [31:0] BASE = 32'h0000_4000;

    // ------------------------------------------------------------------------
    // App sequencing
    // ------------------------------------------------------------------------
    reg [PERIOD_BITS-1:0] period_cnt;
    reg [1:0]             mode_q;
    wire app_step = next_app || (!hold && (&period_cnt));

    // ------------------------------------------------------------------------
    // Address generator
    // ------------------------------------------------------------------------
    reg [31:0] i;               // access index in the current app
    reg [15:0] s;               // LFSR state
    wire       fb     = s[0] ^ s[2] ^ s[3] ^ s[5];
    wire [15:0] s_nxt = {fb, s[15:1]};

    // i mod 5 and i / 5 kept as counters for the set-conflict app
    reg [2:0]  m5;
    reg [1:0]  d5;              // (i / 5) mod 4

    reg        gen_we;
    reg [31:0] gen_off;
    reg        gen_step_s;      // this access advances the LFSR
    always @(*) begin
        gen_we     = 1'b0;
        gen_off    = 32'd0;
        gen_step_s = 1'b0;
        case (app)
            3'd0: gen_off = (i << 2) & 32'h3FFF;
            3'd1: gen_off = (i << 2) & 32'h01FF;
            3'd2: gen_off = (i << 2) & 32'h007F;
            3'd3: begin
                gen_step_s = 1'b1;
                gen_off    = ({16'd0, s_nxt} << 2) & 32'h1FFF;
                gen_we     = (s_nxt[2:0] < 3'd3);
            end
            3'd4: begin
                if (i[1:0] == 2'd3) begin
                    gen_we  = 1'b1;
                    gen_off = 32'h2000 + (((i >> 2) << 6) & 32'h1FFF);
                end else begin
                    gen_step_s = 1'b1;
                    gen_off    = ({16'd0, s_nxt} << 2) & 32'h01FF;
                end
            end
            3'd5: gen_off = {21'd0, m5, 8'd0} + {28'd0, d5, 2'b00};
            3'd6: begin gen_we = 1'b1; gen_off = (i << 4) & 32'h3FFF; end
            default: gen_off = (i << 4) & 32'h07FF;
        endcase
    end

    assign req_wdata = i ^ 32'hC0DE_0000;

    // ------------------------------------------------------------------------
    // Metrics
    // ------------------------------------------------------------------------
    reg [WIN_BITS-1:0] acc_cnt;
    reg [WIN_BITS:0]   hit_cnt;
    reg [31:0]         cyc_cnt;
    reg [31:0]         e_sum;     // energy x 100 (probe 100, line 4000, word 1200, leak 2/way/cycle)
    reg                restart;

    wire [31:0] e_cyc = {29'd0, active_ways} << 1;                    // leakage, every cycle
    wire [31:0] e_acc = resp_valid ? ({29'd0, active_ways} * 32'd100) : 32'd0;
    wire [31:0] e_mem = (mem_op_line ? 32'd4000 : 32'd0) + (mem_op_word ? 32'd1200 : 32'd0);

    // window results (combinational from the counters, latched at the end)
    wire [WIN_BITS+7:0] hit_x100 = hit_cnt * 7'd100;
    wire [38:0]         cyc_x100 = cyc_cnt * 7'd100;
    wire [31:0] w_hit = hit_x100 >> WIN_BITS;
    wire [31:0] w_cyc = cyc_x100 >> WIN_BITS;
    wire [31:0] w_e   = e_sum   >> WIN_BITS;

    reg phase;                  // 0 = issue, 1 = wait for the response

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            period_cnt    <= {PERIOD_BITS{1'b0}};
            mode_q        <= 2'b00;
            app           <= 3'd0;
            i             <= 32'd0;
            s             <= 16'hACE1;
            m5            <= 3'd0;
            d5            <= 2'd0;
            req_valid     <= 1'b0;
            req_we        <= 1'b0;
            req_addr      <= BASE;
            phase         <= 1'b0;
            acc_cnt       <= {WIN_BITS{1'b0}};
            hit_cnt       <= {(WIN_BITS+1){1'b0}};
            cyc_cnt       <= 32'd0;
            e_sum         <= 32'd0;
            restart       <= 1'b1;
            hit_pct       <= 14'd0;
            cyc100        <= 14'd0;
            e100          <= 14'd0;
            metrics_valid <= 1'b0;
        end else begin
            period_cnt <= app_step ? {PERIOD_BITS{1'b0}} : period_cnt + 1'b1;
            mode_q     <= tune_mode;
            req_valid  <= 1'b0;

            if (app_step) begin
                app <= app + 1'b1;
                i   <= 32'd0;
                m5  <= 3'd0;
                d5  <= 2'd0;
            end

            // request / response handshake (one access at a time)
            if (!phase) begin
                if (!stall && !app_step) begin
                    req_valid <= 1'b1;
                    req_we    <= gen_we;
                    req_addr  <= BASE + gen_off;
                    phase     <= 1'b1;
                    if (gen_step_s) s <= s_nxt;
                end
            end else if (resp_valid) begin
                phase <= 1'b0;
                if (!app_step) begin
                    i <= i + 1'b1;
                    if (m5 == 3'd4) begin m5 <= 3'd0; d5 <= d5 + 1'b1; end
                    else            m5 <= m5 + 1'b1;
                end
            end

            // metrics
            if (app_step || (tune_mode != mode_q)) begin
                restart       <= 1'b1;
                metrics_valid <= 1'b0;
                acc_cnt       <= {WIN_BITS{1'b0}};
                hit_cnt       <= {(WIN_BITS+1){1'b0}};
                cyc_cnt       <= 32'd0;
                e_sum         <= 32'd0;
            end else begin
                cyc_cnt <= cyc_cnt + 1'b1;
                e_sum   <= e_sum + e_cyc + e_acc + e_mem;
                if (hit_pulse) hit_cnt <= hit_cnt + 1'b1;
                if (resp_valid) begin
                    acc_cnt <= acc_cnt + 1'b1;
                    if (&acc_cnt) begin
                        // window complete: the first one after a change is
                        // dropped (it holds the reconfiguration transient)
                        if (!restart) begin
                            hit_pct       <= (w_hit > 32'd100)  ? 14'd100  : w_hit[13:0];
                            cyc100        <= (w_cyc > 32'd9999) ? 14'd9999 : w_cyc[13:0];
                            e100          <= (w_e   > 32'd9999) ? 14'd9999 : w_e[13:0];
                            metrics_valid <= 1'b1;
                        end
                        restart <= 1'b0;
                        hit_cnt <= {(WIN_BITS+1){1'b0}};
                        cyc_cnt <= 32'd0;
                        e_sum   <= 32'd0;
                    end
                end
            end
        end
    end

endmodule
