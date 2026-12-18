`timescale 1ns / 1ps
// ============================================================================
// Module Name:   zedboard_top
// Description:   ZedBoard (xc7z020clg484-1) PL-only demo top level.
//                Runs the cache memory system (top_mem_sys) with an on-board
//                benchmark / memory-test engine (cache_bench) and shows the
//                measured results on the on-board 128x32 OLED.
//
//   GCLK (Y9)   100 MHz PL oscillator
//   BTNC        reset (hold to reset; clears error history)
//
//   SW[2:0]  OLED screen:  0 summary         1 sequential read (STREAM)
//                          2 stride sweep    3 working-set sweep (lmbench)
//                          4 associativity   5 March C- memory test
//                          6,7 LIVE RECONFIGURATION DEMO (see below)
//   SW[3]    screens 0-5: inject error into the read-back checker (forces FAIL)
//            demo: hold the current application (no auto-advance)
//   SW[5:4]  cache tuner mode: 00 baseline (4-way PLRU write-back), 01 auto
//            (learned configuration), 10 manual (4-way + next-line prefetch)
//   SW[6]    OLED mirror left/right   SW[7]  OLED rotate 180 degrees
//
//   BTNR     demo: next application
//
//   LD0      heartbeat
//   LD1-LD5  test 1-5 status: solid = PASS, fast blink = FAIL
//            demo: LD1-LD4 = ways powered on (way_power_en), LD5 = tuner AUTO
//   LD6      cache miss activity      LD7  cache hit activity
//
//   Live demo (SW[2:0] = 6 or 7): the benchmark is stopped and demo_apps runs
//   8 applications in turn (about 5 s each). The OLED shows
//     line 1  application                  e.g. "3 AUDIO ECHO"
//     line 2  cache configuration in use   ways, replacement, write hit
//             (WB/WT) + miss (A = allocate, N = no-allocate), prefetch
//             (-- / NL next-line / ST stride), BY = bypass
//     line 3  hit rate, cycles per access
//     line 4  energy per access, tuner configuration changes so far
//   Flip SW[4] between 0 (baseline) and 1 (AUTO tuner) to compare live.
// ============================================================================

module zedboard_top #(
    parameter OLED_MS_CYCLES = 100000,  // 1 ms at 100 MHz
    parameter OLED_HALF_DIV  = 16,      // OLED SCLK = 100 MHz / 32
    parameter GAP_BITS       = 20,      // ~10 ms idle between benchmark loops
    parameter DEMO_PERIOD_BITS = 29,    // demo: 2^29 cycles (5.4 s) per application
    parameter DEMO_WIN_BITS    = 14     // demo: metrics over 16384 accesses
)(
    input  wire       GCLK,
    input  wire       BTNC,
    input  wire       BTNR,
    input  wire [7:0] SW,
    output wire [7:0] LD,

    output wire       OLED_DC,
    output wire       OLED_RES,
    output wire       OLED_SCLK,
    output wire       OLED_SDIN,
    output wire       OLED_VBAT,
    output wire       OLED_VDD
);

    wire clk = GCLK;

    // ------------------------------------------------------------------------
    // Reset: asynchronous assert, synchronous release
    // ------------------------------------------------------------------------
    reg [2:0] rst_sync = 3'b000;
    always @(posedge clk or posedge BTNC) begin
        if (BTNC) rst_sync <= 3'b000;
        else      rst_sync <= {rst_sync[1:0], 1'b1};
    end
    wire rst_n = rst_sync[2];

    // ------------------------------------------------------------------------
    // Switch synchronizers
    // ------------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) reg [7:0] sw_meta = 8'h00;
    (* ASYNC_REG = "TRUE" *) reg [7:0] sw_sync = 8'h00;
    always @(posedge clk) begin
        sw_meta <= SW;
        sw_sync <= sw_meta;
    end

    // ------------------------------------------------------------------------
    // Cache memory system + benchmark engine
    // ------------------------------------------------------------------------
    wire        req_valid, req_we, resp_valid, stall;
    wire [31:0] req_addr, req_wdata, resp_rdata;
    wire        hit_pulse, miss_pulse, wb_pulse;

    // Request source: benchmark (screens 0-5) or live demo (screens 6, 7).
    // The owner changes only while the cache is idle and no request is
    // being presented; the source that is not the owner is held in reset.
    wire        b_req_valid, b_req_we;
    wire [31:0] b_req_addr, b_req_wdata;
    wire        d_req_valid, d_req_we;
    wire [31:0] d_req_addr, d_req_wdata;
    wire        demo_sel = (sw_sync[2:0] >= 3'd6);
    reg         demo_own = 1'b0;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            demo_own <= 1'b0;
        else if ((demo_sel != demo_own) && !stall && !req_valid)
            demo_own <= demo_sel;
    end
    wire bench_rst_n = rst_n && !demo_own && !demo_sel;
    wire demo_rst_n  = rst_n &&  demo_own &&  demo_sel;

    assign req_valid = demo_own ? d_req_valid : b_req_valid;
    assign req_we    = demo_own ? d_req_we    : b_req_we;
    assign req_addr  = demo_own ? d_req_addr  : b_req_addr;
    assign req_wdata = demo_own ? d_req_wdata : b_req_wdata;

    wire [8:0]  cfg_active;
    wire [2:0]  active_ways;
    wire [3:0]  way_power_en;
    wire [15:0] tune_changes;
    wire        mem_op_line, mem_op_word;

    wire [14*7-1:0]  pct_flat;
    wire [14*13-1:0] lat100_flat;
    wire [14*6-1:0]  latint_flat;
    wire [5*14-1:0]  err_flat;
    wire [13:0]      march_ops, march_wb, loop_count;
    wire             results_valid;

    cache_bench #(
        .GAP_BITS (GAP_BITS)
    ) u_bench (
        .clk           (clk),
        .rst_n         (bench_rst_n),
        .inject_err    (sw_sync[3]),
        .req_valid     (b_req_valid),
        .req_we        (b_req_we),
        .req_addr      (b_req_addr),
        .req_wdata     (b_req_wdata),
        .resp_valid    (resp_valid),
        .resp_rdata    (resp_rdata),
        .stall         (stall),
        .hit_pulse     (hit_pulse),
        .wb_pulse      (wb_pulse),
        .pct_flat      (pct_flat),
        .lat100_flat   (lat100_flat),
        .latint_flat   (latint_flat),
        .err_flat      (err_flat),
        .march_ops     (march_ops),
        .march_wb      (march_wb),
        .loop_count    (loop_count),
        .results_valid (results_valid)
    );

    // ------------------------------------------------------------------------
    // Live reconfiguration demo
    // ------------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) reg [1:0] btnr_sync = 2'b00;
    reg        btnr_q = 1'b0;
    reg [19:0] btnr_db = 20'd0;          // ~10 ms lock-out after a press
    reg        next_app = 1'b0;
    always @(posedge clk) begin
        btnr_sync <= {btnr_sync[0], BTNR};
        btnr_q    <= btnr_sync[1];
        next_app  <= 1'b0;
        if (btnr_db != 20'd0)
            btnr_db <= btnr_db - 1'b1;
        else if (btnr_sync[1] && !btnr_q) begin
            next_app <= 1'b1;
            btnr_db  <= 20'hFFFFF;
        end
    end

    wire [2:0]  demo_app;
    wire [13:0] demo_hit, demo_cyc, demo_e;
    wire        demo_valid;

    demo_apps #(
        .PERIOD_BITS (DEMO_PERIOD_BITS),
        .WIN_BITS    (DEMO_WIN_BITS)
    ) u_demo (
        .clk           (clk),
        .rst_n         (demo_rst_n),
        .hold          (sw_sync[3]),
        .next_app      (next_app),
        .tune_mode     (sw_sync[5:4]),
        .req_valid     (d_req_valid),
        .req_we        (d_req_we),
        .req_addr      (d_req_addr),
        .req_wdata     (d_req_wdata),
        .resp_valid    (resp_valid),
        .stall         (stall),
        .hit_pulse     (hit_pulse),
        .active_ways   (active_ways),
        .mem_op_line   (mem_op_line),
        .mem_op_word   (mem_op_word),
        .app           (demo_app),
        .hit_pct       (demo_hit),
        .cyc100        (demo_cyc),
        .e100          (demo_e),
        .metrics_valid (demo_valid)
    );

    // 32 KB memory model: bench map (0x0000-0x3FFF) + demo region
    // (0x4000-0x7FFF), maps to block RAM
    top_mem_sys #(
        .ADDR_WIDTH  (32),
        .DATA_WIDTH  (32),
        .LINE_WORDS  (4),
        .NUM_SETS    (16),
        .WAYS        (4),
        .MEM_LATENCY (20),
        .MEM_SIZE_KB (32)
    ) u_mem_sys (
        .clk        (clk),
        .rst_n      (rst_n),
        .req_valid  (req_valid),
        .req_we     (req_we),
        .req_addr   (req_addr),
        .req_wdata  (req_wdata),
        .resp_valid (resp_valid),
        .resp_rdata (resp_rdata),
        .stall      (stall),
        .hit_pulse  (hit_pulse),
        .miss_pulse (miss_pulse),
        .wb_pulse   (wb_pulse),
        .tune_mode   (sw_sync[5:4]),
        .man_cfg     (9'b0_01_0_0_00_10),
        .cfg_active  (cfg_active),
        .tune_preset (),
        .active_ways (active_ways),
        .way_power_en (way_power_en),
        .tune_windows(),
        .tune_changes(tune_changes),
        .mem_op_line (mem_op_line),
        .mem_op_word (mem_op_word),
        .mem_wait    ()
    );

    // ------------------------------------------------------------------------
    // Result selection per OLED screen
    // ------------------------------------------------------------------------
    function [13:0] pct;    input integer s; pct    = {7'd0, pct_flat[s*7 +: 7]};     endfunction
    function [13:0] lat100; input integer s; lat100 = {1'b0, lat100_flat[s*13 +: 13]}; endfunction
    function [13:0] latint; input integer s; latint = {8'd0, latint_flat[s*6 +: 6]};  endfunction
    function [13:0] errs;   input integer t; errs   = err_flat[(t-1)*14 +: 14];       endfunction

    reg  [4:0]  test_pass;
    reg  [2:0]  npass;
    reg  [15:0] err_total;
    integer t;
    // (signals indexed directly, not via functions, so always @(*) sees them)
    always @(*) begin
        npass     = 3'd0;
        err_total = 16'd0;
        for (t = 0; t < 5; t = t + 1) begin
            test_pass[t] = results_valid && (err_flat[t*14 +: 14] == 14'd0);
            npass        = npass + test_pass[t];
            err_total    = err_total + err_flat[t*14 +: 14];
        end
    end

    wire [2:0] screen = (sw_sync[2:0] > 3'd5) ? 3'd6 : sw_sync[2:0];

    // Demo text lines: application name and decoded cache configuration
    reg [127:0] app_name;
    always @(*) begin
        case (demo_app)
            3'd0:     app_name = "1 VIDEO STREAM  ";
            3'd1:     app_name = "2 DSP FIR FILTER";
            3'd2:     app_name = "3 MOTOR CONTROL ";
            3'd3:     app_name = "4 CAN GATEWAY   ";
            3'd4:     app_name = "5 JPEG DECODE   ";
            3'd5:     app_name = "6 IMAGE ROTATE  ";
            3'd6:     app_name = "7 CAMERA CAPTURE";
            default:  app_name = "8 AI NEURAL NET ";
        endcase
    end
    wire [15:0] t_ways = (cfg_active[1:0] == 2'd0) ? "1W" : (cfg_active[1:0] == 2'd1) ? "2W" : "4W";
    wire [23:0] t_repl = (cfg_active[3:2] == 2'd0) ? "LRU" : (cfg_active[3:2] == 2'd1) ? "FIF" :
                         (cfg_active[3:2] == 2'd2) ? "RND" : "BIP";
    wire [15:0] t_wr   = cfg_active[4] ? "WT" : "WB";
    wire [7:0]  t_al   = cfg_active[5] ? "N" : "A";
    wire [15:0] t_pf   = (cfg_active[7:6] == 2'd0) ? "--" : (cfg_active[7:6] == 2'd2) ? "ST" : "NL";
    wire [15:0] t_by   = cfg_active[8] ? "BY" : "  ";
    wire [127:0] cfg_text = {t_ways, " ", t_repl, " ", t_wr, t_al, " ", t_pf, " ", t_by};
    reg  [255:0] dyn_text;
    always @(posedge clk) dyn_text <= {app_name, cfg_text};

    reg [83:0] vals;
    reg [5:0]  fx;
    reg        scr_pass;
    always @(posedge clk) begin
        vals     <= 84'd0;
        fx       <= 6'd0;
        scr_pass <= 1'b0;
        case (screen)
            3'd1: begin
                vals[0*14 +: 14] <= pct(0);
                vals[1*14 +: 14] <= lat100(0);
                vals[2*14 +: 14] <= errs(1);
                fx               <= 6'b000010;
                scr_pass         <= test_pass[0];
            end
            3'd2: begin
                vals[0*14 +: 14] <= pct(1);
                vals[1*14 +: 14] <= pct(2);
                vals[2*14 +: 14] <= pct(3);
                vals[3*14 +: 14] <= pct(4);
                vals[4*14 +: 14] <= lat100(3);
                fx               <= 6'b010000;
                scr_pass         <= test_pass[1];
            end
            3'd3: begin
                vals[0*14 +: 14] <= latint(5);
                vals[1*14 +: 14] <= latint(6);
                vals[2*14 +: 14] <= latint(7);
                vals[3*14 +: 14] <= latint(8);
                vals[4*14 +: 14] <= latint(9);
                vals[5*14 +: 14] <= latint(10);
                scr_pass         <= test_pass[2];
            end
            3'd4: begin
                vals[0*14 +: 14] <= pct(11);
                vals[1*14 +: 14] <= pct(12);
                vals[2*14 +: 14] <= pct(13);
                scr_pass         <= test_pass[3];
            end
            3'd5: begin
                vals[0*14 +: 14] <= march_ops;
                vals[1*14 +: 14] <= errs(5);
                vals[2*14 +: 14] <= march_wb;
                scr_pass         <= test_pass[4];
            end
            3'd6: begin
                vals[0*14 +: 14] <= demo_hit;
                vals[1*14 +: 14] <= demo_cyc;
                vals[2*14 +: 14] <= demo_e;
                vals[3*14 +: 14] <= (tune_changes > 16'd9999) ? 14'd9999 : tune_changes[13:0];
                fx               <= 6'b000110;
                scr_pass         <= demo_valid;
            end
            default: begin
                vals[0*14 +: 14] <= {11'd0, npass};
                vals[1*14 +: 14] <= loop_count;
                vals[2*14 +: 14] <= (err_total > 16'd999) ? 14'd999 : err_total[13:0];
                scr_pass         <= (npass == 3'd5);
            end
        endcase
    end

    // ------------------------------------------------------------------------
    // OLED
    // ------------------------------------------------------------------------
    wire [8:0] pix_idx;
    wire [7:0] pix_byte;

    oled_text u_text (
        .clk      (clk),
        .screen   (screen),
        .dyn      (dyn_text),
        .vals     (vals),
        .fx       (fx),
        .pass     (scr_pass),
        .pix_idx  (pix_idx),
        .pix_byte (pix_byte)
    );

    oled_ctrl #(
        .MS_CYCLES (OLED_MS_CYCLES),
        .HALF_DIV  (OLED_HALF_DIV)
    ) u_oled (
        .clk       (clk),
        .rst_n     (rst_n),
        .rot180    (sw_sync[7]),
        .mirror    (sw_sync[6]),
        .pix_idx   (pix_idx),
        .pix_byte  (pix_byte),
        .oled_sclk (OLED_SCLK),
        .oled_sdin (OLED_SDIN),
        .oled_dc   (OLED_DC),
        .oled_res  (OLED_RES),
        .oled_vbat (OLED_VBAT),
        .oled_vdd  (OLED_VDD)
    );

    // ------------------------------------------------------------------------
    // LEDs
    // ------------------------------------------------------------------------
    reg [26:0] hb_cnt = 27'd0;
    always @(posedge clk) hb_cnt <= hb_cnt + 1'b1;

    localparam STRETCH_BITS = 22;       // ~42 ms so single-cycle events are visible
    reg [STRETCH_BITS-1:0] hit_led_cnt, miss_led_cnt;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hit_led_cnt  <= 0;
            miss_led_cnt <= 0;
        end else begin
            hit_led_cnt  <= hit_pulse  ? {STRETCH_BITS{1'b1}} : (hit_led_cnt  != 0 ? hit_led_cnt  - 1'b1 : 0);
            miss_led_cnt <= miss_pulse ? {STRETCH_BITS{1'b1}} : (miss_led_cnt != 0 ? miss_led_cnt - 1'b1 : 0);
        end
    end

    reg [7:0] led_reg = 8'h00;
    integer k;
    always @(posedge clk) begin
        led_reg[0] <= hb_cnt[26];
        for (k = 0; k < 5; k = k + 1)
            led_reg[k+1] <= results_valid && (test_pass[k] ? 1'b1 : hb_cnt[23]);
        if (demo_own) begin
            led_reg[4:1] <= way_power_en;
            led_reg[5]   <= (sw_sync[5:4] == 2'b01);
        end
        led_reg[6] <= (miss_led_cnt != 0);
        led_reg[7] <= (hit_led_cnt  != 0);
    end
    assign LD = led_reg;

endmodule
