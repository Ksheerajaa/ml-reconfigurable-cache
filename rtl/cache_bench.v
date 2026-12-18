`timescale 1ns / 1ps
// ============================================================================
// Module Name:   cache_bench
// Description:   On-board cache benchmark + memory test engine. Runs a fixed
//                program of access "steps" in an endless loop and measures
//                hit rate and per-access latency (cycles from request to
//                response) on the cache under test.
//
//   T1  Sequential read, 4 KB, 4 B stride        (STREAM-style streaming)
//   T2  Stride sweep 4/8/16/32 B over 4 KB        (spatial locality)
//   T3  Working-set sweep 128 B .. 4 KB, 16 B stride, warm-up pass then
//       measured pass                            (lmbench lat_mem_rd style:
//                                                 shows the jump past the
//                                                 1 KB cache capacity)
//   T4  1/4/5 lines mapping to the same set       (associativity / conflict)
//   T5  March C- over 2 KB (512 words)            (industry memory test:
//       {w0} up(r0,w1) up(r1,w0) dn(r0,w1) dn(r1,w0) {r0}  = 10N ops)
//
//   Before every measured run a FLUSH step reads 64 lines of an untouched
//   region (0x3000), which replaces all 4 ways of all 16 sets, so every test
//   starts from the same cache state. Every read is checked against its
//   expected data (memory init pattern or March value).
//
//   Memory map (16 KB model): 0x0000-0x0FFF read-only test data,
//   0x2000-0x27FF March region, 0x3000-0x33FF flush region.
// ============================================================================

module cache_bench #(
    parameter GAP_BITS = 20          // idle gap between loops (2^20 cyc ~ 10 ms)
)(
    input  wire                clk,
    input  wire                rst_n,
    input  wire                inject_err,

    output reg                 req_valid,
    output reg                 req_we,
    output reg  [31:0]         req_addr,
    output reg  [31:0]         req_wdata,
    input  wire                resp_valid,
    input  wire [31:0]         resp_rdata,
    input  wire                stall,
    input  wire                hit_pulse,
    input  wire                wb_pulse,

    // Measured results per slot (0..13):
    //   0 = T1, 1-4 = T2 stride 4/8/16/32, 5-10 = T3 128B..4KB, 11-13 = T4 1/4/5 lines
    output wire [14*7-1:0]     pct_flat,     // hit rate, %
    output wire [14*13-1:0]    lat100_flat,  // average latency x100, cycles
    output wire [14*6-1:0]     latint_flat,  // average latency, whole cycles
    output wire [5*14-1:0]     err_flat,     // read-back errors of last loop, T1..T5
    output reg  [13:0]         march_ops,    // ops issued by T5 in last loop
    output reg  [13:0]         march_wb,     // dirty write-backs during T5
    output reg  [13:0]         loop_count,   // completed loops (wraps at 9999)
    output reg                 results_valid // at least one loop completed
);

    localparam OP_R  = 2'd0, OP_W = 2'd1, OP_RW = 2'd2;
    localparam K_INIT = 2'd0, K_ZERO = 2'd1, K_ONES = 2'd2;
    localparam [3:0] NONE = 4'd15;
    localparam [5:0] LAST_STEP = 6'd43;

    // ------------------------------------------------------------------------
    // Step program (descriptor ROM)
    // ------------------------------------------------------------------------
    reg  [5:0]  step;
    reg  [2:0]  d_test;
    reg  [1:0]  d_op, d_rk, d_wk;
    reg  [13:0] d_base;
    reg  [3:0]  d_slog;
    reg  [11:0] d_count, d_wrap;
    reg         d_dir;
    reg  [3:0]  d_slot, d_shift;

    task D;
        input [2:0]  t;
        input [1:0]  op, rk, wk;
        input [13:0] base;
        input [3:0]  slog;
        input [11:0] count, wrap;
        input        dir;
        input [3:0]  slot, shift;
        begin
            d_test = t;  d_op = op;   d_rk = rk;      d_wk = wk;
            d_base = base; d_slog = slog; d_count = count; d_wrap = wrap;
            d_dir = dir; d_slot = slot; d_shift = shift;
        end
    endtask

    always @(*) begin
        // default: FLUSH (test 0 = unmeasured, still data-checked)
        D(3'd0, OP_R, K_INIT, K_ZERO, 14'h3000, 4'd4, 12'd64, 12'd64, 1'b0, NONE, 4'd0);
        case (step)
            // T1 sequential 4 KB, 4 B stride
            6'd1 : D(3'd1, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd2, 12'd1024, 12'd1024, 1'b0, 4'd0, 4'd10);
            // T2 stride sweep over 4 KB
            6'd3 : D(3'd2, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd2, 12'd1024, 12'd1024, 1'b0, 4'd1, 4'd10);
            6'd5 : D(3'd2, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd3, 12'd512,  12'd512,  1'b0, 4'd2, 4'd9);
            6'd7 : D(3'd2, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd256,  12'd256,  1'b0, 4'd3, 4'd8);
            6'd9 : D(3'd2, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd5, 12'd128,  12'd128,  1'b0, 4'd4, 4'd7);
            // T3 working-set sweep: warm-up pass, then measured pass
            6'd11: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd8,    12'd8,    1'b0, NONE, 4'd0);
            6'd12: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd8,    12'd8,    1'b0, 4'd5, 4'd3);
            6'd14: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd16,   12'd16,   1'b0, NONE, 4'd0);
            6'd15: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd16,   12'd16,   1'b0, 4'd6, 4'd4);
            6'd17: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd32,   12'd32,   1'b0, NONE, 4'd0);
            6'd18: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd32,   12'd32,   1'b0, 4'd7, 4'd5);
            6'd20: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd64,   12'd64,   1'b0, NONE, 4'd0);
            6'd21: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd64,   12'd64,   1'b0, 4'd8, 4'd6);
            6'd23: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd128,  12'd128,  1'b0, NONE, 4'd0);
            6'd24: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd128,  12'd128,  1'b0, 4'd9, 4'd7);
            6'd26: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd256,  12'd256,  1'b0, NONE, 4'd0);
            6'd27: D(3'd3, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd4, 12'd256,  12'd256,  1'b0, 4'd10, 4'd8);
            // T4 n lines in one set (256 B apart), warm-up then 64 round-robin reads
            6'd29: D(3'd4, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd8, 12'd1,    12'd1,    1'b0, NONE, 4'd0);
            6'd30: D(3'd4, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd8, 12'd64,   12'd1,    1'b0, 4'd11, 4'd6);
            6'd32: D(3'd4, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd8, 12'd4,    12'd4,    1'b0, NONE, 4'd0);
            6'd33: D(3'd4, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd8, 12'd64,   12'd4,    1'b0, 4'd12, 4'd6);
            6'd35: D(3'd4, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd8, 12'd5,    12'd5,    1'b0, NONE, 4'd0);
            6'd36: D(3'd4, OP_R, K_INIT, K_ZERO, 14'h0000, 4'd8, 12'd64,   12'd5,    1'b0, 4'd13, 4'd6);
            // T5 March C- over 512 words at 0x2000
            6'd38: D(3'd5, OP_W,  K_ZERO, K_ZERO, 14'h2000, 4'd2, 12'd512, 12'd512, 1'b0, NONE, 4'd0);
            6'd39: D(3'd5, OP_RW, K_ZERO, K_ZERO, 14'h2000, 4'd2, 12'd512, 12'd512, 1'b0, NONE, 4'd0);
            6'd40: D(3'd5, OP_RW, K_ONES, K_ZERO, 14'h2000, 4'd2, 12'd512, 12'd512, 1'b0, NONE, 4'd0);
            6'd41: D(3'd5, OP_RW, K_ZERO, K_ZERO, 14'h2000, 4'd2, 12'd512, 12'd512, 1'b1, NONE, 4'd0);
            6'd42: D(3'd5, OP_RW, K_ONES, K_ZERO, 14'h2000, 4'd2, 12'd512, 12'd512, 1'b1, NONE, 4'd0);
            6'd43: D(3'd5, OP_R,  K_ZERO, K_ZERO, 14'h2000, 4'd2, 12'd512, 12'd512, 1'b0, NONE, 4'd0);
            default: ; // FLUSH steps: 0,2,4,6,8,10,13,16,19,22,25,28,31,34,37
        endcase
    end

    // ------------------------------------------------------------------------
    // Address / data generation
    // ------------------------------------------------------------------------
    reg  [11:0] j;      // address index (wraps at d_wrap)
    reg  [11:0] cnt;    // accesses done in this step
    reg         sub;    // RW ops: 0 = read phase, 1 = write phase

    wire [11:0] jj       = d_dir ? (d_wrap - 12'd1 - j) : j;
    wire [31:0] cur_addr = {18'd0, d_base} + ({20'd0, jj} << d_slog);

    reg  [31:0] rexp;
    always @(*) begin
        case (d_rk)
            K_INIT:  rexp = {8'h5A, cur_addr[23:0]};   // main_memory init pattern
            K_ONES:  rexp = 32'hFFFF_FFFF;
            default: rexp = 32'h0000_0000;
        endcase
    end
    wire [31:0] wval     = (d_op == OP_W) ? ((d_wk == K_ONES) ? 32'hFFFF_FFFF : 32'h0) : ~rexp;
    wire        cur_we   = (d_op == OP_W) || ((d_op == OP_RW) && sub);
    wire        measured = (d_slot != NONE);

    // ------------------------------------------------------------------------
    // Main FSM
    // ------------------------------------------------------------------------
    localparam S_GAP = 3'd0, S_ISSUE = 3'd1, S_WAIT = 3'd2, S_NEXT = 3'd3,
               S_FIN1 = 3'd4, S_FIN2 = 3'd5, S_ENDSTEP = 3'd6, S_LOOPEND = 3'd7;

    reg [2:0]          state;
    reg [GAP_BITS-1:0] gap_cnt;
    reg [7:0]          latc;
    reg [11:0]         hits;
    reg [17:0]         cycles;
    reg [31:0]         prod_h, prod_c;

    reg [6:0]  pct_r    [0:13];
    reg [12:0] lat100_r [0:13];
    reg [5:0]  latint_r [0:13];
    reg [13:0] err_acc  [1:5];
    reg [13:0] err_disp [1:5];
    reg [13:0] ops_acc, wb_acc;

    // registered read-back check (keeps cache response path out of compare)
    reg        chk_valid;
    reg [2:0]  chk_test;
    reg [31:0] chk_data, chk_exp;

    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= S_GAP;
            step          <= 6'd0;
            gap_cnt       <= {GAP_BITS{1'b0}};
            j             <= 12'd0;
            cnt           <= 12'd0;
            sub           <= 1'b0;
            latc          <= 8'd0;
            hits          <= 12'd0;
            cycles        <= 18'd0;
            prod_h        <= 32'd0;
            prod_c        <= 32'd0;
            req_valid     <= 1'b0;
            req_we        <= 1'b0;
            req_addr      <= 32'd0;
            req_wdata     <= 32'd0;
            chk_valid     <= 1'b0;
            chk_test      <= 3'd0;
            chk_data      <= 32'd0;
            chk_exp       <= 32'd0;
            ops_acc       <= 14'd0;
            wb_acc        <= 14'd0;
            march_ops     <= 14'd0;
            march_wb      <= 14'd0;
            loop_count    <= 14'd0;
            results_valid <= 1'b0;
            for (i = 0; i < 14; i = i + 1) begin
                pct_r[i]    <= 7'd0;
                lat100_r[i] <= 13'd0;
                latint_r[i] <= 6'd0;
            end
            for (i = 1; i <= 5; i = i + 1) begin
                err_acc[i]  <= 14'd0;
                err_disp[i] <= 14'd0;
            end
        end else begin
            req_valid <= 1'b0;
            chk_valid <= 1'b0;

            // read-back check, stage 2
            if (chk_valid && (chk_data != chk_exp) && (chk_test != 3'd0) &&
                (err_acc[chk_test] != 14'd9999))
                err_acc[chk_test] <= err_acc[chk_test] + 1'b1;

            if (wb_pulse && (d_test == 3'd5) && (wb_acc != 14'd9999))
                wb_acc <= wb_acc + 1'b1;

            case (state)
                S_GAP: begin
                    gap_cnt <= gap_cnt + 1'b1;
                    if (&gap_cnt) begin
                        step  <= 6'd0;
                        j     <= 12'd0;
                        cnt   <= 12'd0;
                        sub   <= 1'b0;
                        hits  <= 12'd0;
                        cycles<= 18'd0;
                        state <= S_ISSUE;
                    end
                end

                S_ISSUE: begin
                    if (!stall) begin
                        req_valid <= 1'b1;
                        req_we    <= cur_we;
                        req_addr  <= cur_addr;
                        req_wdata <= cur_we ? wval : 32'd0;
                        latc      <= 8'd0;
                        if (d_test == 3'd5 && ops_acc != 14'd9999)
                            ops_acc <= ops_acc + 1'b1;
                        state     <= S_WAIT;
                    end
                end

                S_WAIT: begin
                    if (resp_valid) begin
                        if (measured) begin
                            cycles <= cycles + latc + 1'b1;
                            if (hit_pulse) hits <= hits + 1'b1;
                        end
                        if (!req_we) begin
                            chk_valid <= 1'b1;
                            chk_test  <= d_test;
                            chk_data  <= resp_rdata;
                            chk_exp   <= rexp ^ {31'd0, inject_err};
                        end
                        state <= S_NEXT;
                    end else begin
                        latc <= latc + 1'b1;
                    end
                end

                S_NEXT: begin
                    if (d_op == OP_RW && !sub) begin
                        sub   <= 1'b1;              // same address, write phase
                        state <= S_ISSUE;
                    end else begin
                        sub <= 1'b0;
                        cnt <= cnt + 1'b1;
                        j   <= (j == d_wrap - 12'd1) ? 12'd0 : j + 1'b1;
                        if (cnt == d_count - 12'd1)
                            state <= measured ? S_FIN1 : S_ENDSTEP;
                        else
                            state <= S_ISSUE;
                    end
                end

                S_FIN1: begin
                    prod_h <= hits   * 32'd100;
                    prod_c <= cycles * 32'd100;
                    state  <= S_FIN2;
                end

                S_FIN2: begin
                    pct_r[d_slot]    <= prod_h >> d_shift;
                    lat100_r[d_slot] <= prod_c >> d_shift;
                    latint_r[d_slot] <= cycles >> d_shift;
                    state            <= S_ENDSTEP;
                end

                S_ENDSTEP: begin
                    j      <= 12'd0;
                    cnt    <= 12'd0;
                    sub    <= 1'b0;
                    hits   <= 12'd0;
                    cycles <= 18'd0;
                    if (step == LAST_STEP) begin
                        state <= S_LOOPEND;
                    end else begin
                        step  <= step + 1'b1;
                        state <= S_ISSUE;
                    end
                end

                S_LOOPEND: begin
                    for (i = 1; i <= 5; i = i + 1) begin
                        err_disp[i] <= err_acc[i];
                        err_acc[i]  <= 14'd0;
                    end
                    march_ops     <= ops_acc;
                    march_wb      <= wb_acc;
                    ops_acc       <= 14'd0;
                    wb_acc        <= 14'd0;
                    loop_count    <= (loop_count == 14'd9999) ? 14'd0 : loop_count + 1'b1;
                    results_valid <= 1'b1;
                    gap_cnt       <= {GAP_BITS{1'b0}};
                    step          <= 6'd0;
                    state         <= S_GAP;
                end
            endcase
        end
    end

    genvar g;
    generate
        for (g = 0; g < 14; g = g + 1) begin : g_flat
            assign pct_flat   [g*7  +: 7]  = pct_r[g];
            assign lat100_flat[g*13 +: 13] = lat100_r[g];
            assign latint_flat[g*6  +: 6]  = latint_r[g];
        end
        for (g = 1; g <= 5; g = g + 1) begin : g_err
            assign err_flat[(g-1)*14 +: 14] = err_disp[g];
        end
    endgenerate

endmodule
