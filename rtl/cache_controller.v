`timescale 1ns / 1ps
// ============================================================================
// Module Name:   cache_controller
// Description:   Run-time reconfigurable set-associative cache controller
//                (4 physical ways x NUM_SETS sets x LINE_WORDS-word lines)
//
//   Run-time configuration (cfg input, applied by the controller while idle):
//     cfg[1:0] ways   : 0 = 1 way (direct-mapped), 1 = 2 ways, 2/3 = 4 ways.
//                       Disabled ways are not probed and are power-gated
//                       (way_power_en, saves dynamic + leakage energy). When the
//                       way count shrinks, the FLUSH state first writes back
//                       dirty lines of the ways being switched off and
//                       invalidates them, so no data is ever lost.
//     cfg[3:2] repl   : 0 = tree-PLRU, 1 = FIFO, 2 = random (LFSR),
//                       3 = BIP (PLRU, new lines inserted as LRU, 1 in 8 MRU)
//     cfg[4]   wt     : 0 = write-back, 1 = write-through
//     cfg[5]   nwa    : 0 = write-allocate, 1 = no-write-allocate
//     cfg[7:6] pf     : 0 = off, 1 = next-line, 2 = stride, 3 = next-line
//                       Prefetches go into a one-line stream buffer; a read
//                       miss that finds its line there is served in 2 cycles.
//     cfg[8]   bypass : read misses are not allocated (streaming data does
//                       not evict useful lines)
//   A one-line read buffer (lb) keeps the last line that was read but not
//   installed (bypass, or prefetched line whose victim is dirty), so the
//   remaining words of that line are still served in 2 cycles.
//
//   Word writes to memory (write-through hits, no-write-allocate misses) are
//   posted: the CPU gets its response at once and the write drains in the
//   background (a one-entry write buffer). Any later memory access waits for
//   it, so memory order is kept.
//
//   FSM: IDLE -> COMPARE_TAG -> (WRITEBACK) -> ALLOCATE -> IDLE
//        IDLE -> FLUSH <-> FLUSH_WAIT -> IDLE          (way count reduced)
//   Event port (ev_*): one pulse per completed access, for the tuner.
//   Memory-op pulses (mem_op_*): for energy accounting.
// ============================================================================

module cache_controller #(
    parameter ADDR_WIDTH  = 32,
    parameter DATA_WIDTH  = 32,
    parameter LINE_WORDS  = 4,
    parameter NUM_SETS    = 16,
    parameter WAYS        = 4      // physical ways (the design is fixed at 4)
)(
    input  wire                               clk,
    input  wire                               rst_n,

    // CPU Request Interface
    input  wire                               req_valid,
    input  wire                               req_we,
    input  wire [ADDR_WIDTH-1:0]              req_addr,
    input  wire [DATA_WIDTH-1:0]              req_wdata,
    output wire                               resp_valid,
    output wire [DATA_WIDTH-1:0]              resp_rdata,
    output wire                               stall,

    // Main Memory Interface (line read/write, or single-word write)
    output reg                                mem_req_valid,
    output reg                                mem_req_we,
    output reg                                mem_req_word,   // 1 = word write of mem_req_wdata[DATA_WIDTH-1:0]
    output reg  [ADDR_WIDTH-1:0]              mem_req_addr,
    output wire [(LINE_WORDS*DATA_WIDTH)-1:0] mem_req_wdata,  // write-back line or {0, word}
    input  wire                               mem_resp_valid,
    input  wire [(LINE_WORDS*DATA_WIDTH)-1:0] mem_resp_rdata,

    // Performance & Verification Debug Pulses
    output wire                               hit_pulse,
    output wire                               miss_pulse,
    output wire                               wb_pulse,

    // Run-time configuration
    input  wire [8:0]                         cfg,
    output reg  [8:0]                         cfg_active,     // configuration in use
    output wire [2:0]                         active_ways,    // 1, 2 or 4
    output wire [3:0]                         way_power_en,   // per-way power / clock-gate enable

    // Per-access event port (valid in the same cycle as resp_valid)
    output wire                               ev_valid,
    output wire                               ev_we,
    output wire                               ev_miss,
    output wire                               ev_wb,
    output wire                               ev_pf_hit,
    output wire [ADDR_WIDTH-$clog2(LINE_WORDS*DATA_WIDTH/8)-1:0] ev_line,

    // Energy accounting pulses and a wait indicator for the testbench
    output wire                               mem_op_line,    // a line read / line write finished
    output wire                               mem_op_word,    // a word write finished
    output wire                               mem_wait        // waiting on background memory work
);

    // ------------------------------------------------------------------------
    // Geometric / Derived Parameters
    // ------------------------------------------------------------------------
    localparam BYTES_PER_WORD   = DATA_WIDTH / 8;
    localparam BYTE_OFFSET_BITS = $clog2(BYTES_PER_WORD);
    localparam WORD_OFFSET_BITS = $clog2(LINE_WORDS);
    localparam OFFSET_BITS      = BYTE_OFFSET_BITS + WORD_OFFSET_BITS;
    localparam SET_BITS         = $clog2(NUM_SETS);
    localparam TAG_BITS         = ADDR_WIDTH - SET_BITS - OFFSET_BITS;
    localparam LINE_WIDTH       = LINE_WORDS * DATA_WIDTH;
    localparam LINE_ADDR_BITS   = ADDR_WIDTH - OFFSET_BITS;
    localparam PF_TAG_CHK       = (TAG_BITS < 8) ? TAG_BITS : 8;
    localparam [8:0] CFG_RESET  = 9'b0_00_0_0_00_10;   // 4 ways, PLRU, WB, WA, no prefetch

    // ------------------------------------------------------------------------
    // FSM State Encoding
    // ------------------------------------------------------------------------
    localparam [2:0]
        IDLE        = 3'd0,
        COMPARE_TAG = 3'd1,
        WRITEBACK   = 3'd2,
        ALLOCATE    = 3'd3,
        FLUSH       = 3'd4,
        FLUSH_WAIT  = 3'd5;

    reg [2:0] state;

    // ------------------------------------------------------------------------
    // Storage
    // ------------------------------------------------------------------------
    reg [TAG_BITS-1:0]   tag_array   [0:NUM_SETS-1][0:3];
    reg [LINE_WIDTH-1:0] data_mem    [0:NUM_SETS*4-1];   // line data, index {set, way} (LUT-RAM)
    reg                  valid_array [0:NUM_SETS-1][0:3];
    reg                  dirty_array [0:NUM_SETS-1][0:3];
    reg [2:0]            plru        [0:NUM_SETS-1];   // tree-PLRU bits {b2,b1,b0}
    reg [1:0]            fifo_ptr    [0:NUM_SETS-1];

    // ------------------------------------------------------------------------
    // Request latches and status
    // ------------------------------------------------------------------------
    reg [ADDR_WIDTH-1:0] req_addr_reg;
    reg [DATA_WIDTH-1:0] req_wdata_reg;
    reg                  req_we_reg;
    reg [1:0]            victim_way_reg;
    reg                  alloc_install;   // ALLOCATE installs the line (0 = bypass read)
    reg                  cur_miss, cur_wb;
    reg [2:0]            bip_cnt;
    reg [7:0]            lfsr;
    reg                  wr_busy;         // posted word write in flight

    // Prefetch engine / stream buffer
    reg                      pf_busy, pf_buf_valid;
    reg [LINE_ADDR_BITS-1:0] pf_line;
    reg [LINE_WIDTH-1:0]     pf_buf_data;
    reg                      buf_match_q;   // latched request line == pf_line
    reg                      buf_fill_q;    // install buffer line in the next cycle
    reg [LINE_ADDR_BITS-1:0] last_miss_line;
    reg [7:0]                last_delta;    // last miss-to-miss line delta (small, signed)
    reg                      lb_valid, lb_match_q;
    reg [LINE_ADDR_BITS-1:0] lb_line;
    reg [LINE_WIDTH-1:0]     lb_data;

    // A request that arrives in the cycle the controller leaves IDLE on its own
    // (to flush ways) is kept here and served after the flush.
    reg                  pend_valid, pend_we;
    reg [ADDR_WIDTH-1:0] pend_addr;
    reg [DATA_WIDTH-1:0] pend_wdata;

    // Flush engine
    reg [SET_BITS-1:0]   fl_set;
    reg [1:0]            fl_way;
    reg [8:0]            cfg_pending;

    // ------------------------------------------------------------------------
    // Active configuration decode
    // ------------------------------------------------------------------------
    wire [1:0] c_ways   = cfg_active[1:0];
    wire [1:0] c_repl   = cfg_active[3:2];
    wire       c_wt     = cfg_active[4];
    wire       c_nwa    = cfg_active[5];
    wire [1:0] c_pf     = cfg_active[7:6];
    wire       c_bypass = cfg_active[8];

    wire [3:0] way_mask = (c_ways == 2'd0) ? 4'b0001 :
                          (c_ways == 2'd1) ? 4'b0011 : 4'b1111;
    assign active_ways  = (c_ways == 2'd0) ? 3'd1 : (c_ways == 2'd1) ? 3'd2 : 3'd4;
    // Power gating: a way is powered only while it is active. A way being
    // switched off stays powered through FLUSH (cfg_active changes only after
    // its dirty lines are written back and it is invalidated), so it holds no
    // live data once gated. In an ASIC this drives the way's SRAM power switch
    // / clock gate; on the FPGA it is a status signal.
    assign way_power_en = way_mask;

    wire [3:0] new_mask = (cfg_pending[1:0] == 2'd0) ? 4'b0001 :
                          (cfg_pending[1:0] == 2'd1) ? 4'b0011 : 4'b1111;
    wire [3:0] cfg_mask = (cfg[1:0] == 2'd0) ? 4'b0001 :
                          (cfg[1:0] == 2'd1) ? 4'b0011 : 4'b1111;
    wire       cfg_change = (cfg != cfg_active);
    wire       shrink     = |(way_mask & ~cfg_mask);
    wire       mem_free   = !pf_busy && !wr_busy;

    // ------------------------------------------------------------------------
    // Address breakdown
    // ------------------------------------------------------------------------
    wire [TAG_BITS-1:0]         req_tag      = req_addr_reg[ADDR_WIDTH-1 : OFFSET_BITS + SET_BITS];
    wire [SET_BITS-1:0]         req_set      = req_addr_reg[OFFSET_BITS + SET_BITS - 1 : OFFSET_BITS];
    wire [WORD_OFFSET_BITS-1:0] req_word_off = req_addr_reg[OFFSET_BITS - 1 : BYTE_OFFSET_BITS];
    wire [LINE_ADDR_BITS-1:0]   req_line     = req_addr_reg[ADDR_WIDTH-1 : OFFSET_BITS];

    assign stall = (state != IDLE);

    // ------------------------------------------------------------------------
    // Hit detection (active ways only)
    //   The set lookup and tag compare are done in the cycle the request is
    //   accepted (IDLE) and registered (tag_match_q), so COMPARE_TAG starts from
    //   flip-flops (timing). Tags / valid bits of a set cannot change between
    //   acceptance and COMPARE_TAG, except for the stream-buffer install that
    //   happens in that same IDLE cycle, which is forwarded below. way_mask
    //   only changes in IDLE when no request is accepted.
    // ------------------------------------------------------------------------
    wire [ADDR_WIDTH-1:0] acc_addr = pend_valid ? pend_addr : req_addr;   // request accepted in IDLE
    wire [TAG_BITS-1:0]   acc_tag  = acc_addr[ADDR_WIDTH-1 : OFFSET_BITS + SET_BITS];
    wire [SET_BITS-1:0]   acc_set  = acc_addr[OFFSET_BITS + SET_BITS - 1 : OFFSET_BITS];
    wire [3:0] acc_match;
    reg  [3:0] tag_match_q;
    genvar gw;
    generate
        for (gw = 0; gw < 4; gw = gw + 1) begin : g_hit
            assign acc_match[gw] =
                (buf_fill_q && (acc_set == req_set) && (victim_way_reg == gw)) ?
                    (req_tag == acc_tag) :
                    (valid_array[acc_set][gw] && (tag_array[acc_set][gw] == acc_tag));
        end
    endgenerate
    wire [3:0] hit_vec = way_mask & tag_match_q;
    wire       cache_hit = |hit_vec;
    wire [1:0] hit_way   = hit_vec[3] ? 2'd3 : hit_vec[2] ? 2'd2 : hit_vec[1] ? 2'd1 : 2'd0;

    // line data read ports (see the data storage section below)
    wire [SET_BITS+1:0]  hit_idx = {req_set, hit_way};
    wire [SET_BITS+1:0]  wb_idx  = ((state == FLUSH) || (state == FLUSH_WAIT)) ?
                                   {fl_set, fl_way} : {req_set, victim_way_reg};
    wire [LINE_WIDTH-1:0] hit_line = data_mem[hit_idx];
    wire [LINE_WIDTH-1:0] wb_line  = data_mem[wb_idx];

    // ------------------------------------------------------------------------
    // Victim selection among the active ways (invalid ways first)
    // ------------------------------------------------------------------------
    wire [3:0] inv_vec = way_mask & ~{valid_array[req_set][3], valid_array[req_set][2],
                                      valid_array[req_set][1], valid_array[req_set][0]};
    wire [2:0] pl      = plru[req_set];
    wire [1:0] plru_v4 = pl[0] ? (pl[2] ? 2'd3 : 2'd2) : (pl[1] ? 2'd1 : 2'd0);
    wire [1:0] plru_v  = (c_ways == 2'd0) ? 2'd0 :
                         (c_ways == 2'd1) ? {1'b0, pl[1]} : plru_v4;
    wire [1:0] wmask2  = (c_ways == 2'd0) ? 2'd0 : (c_ways == 2'd1) ? 2'd1 : 2'd3;
    wire [1:0] fifo_v  = fifo_ptr[req_set] & wmask2;
    wire [1:0] rand_v  = lfsr[1:0] & wmask2;
    wire [1:0] pol_v   = (c_repl == 2'd1) ? fifo_v : (c_repl == 2'd2) ? rand_v : plru_v;
    wire [1:0] victim_select = inv_vec[0] ? 2'd0 : inv_vec[1] ? 2'd1 :
                               inv_vec[2] ? 2'd2 : inv_vec[3] ? 2'd3 : pol_v;
    wire victim_dirty = valid_array[req_set][victim_select] && dirty_array[req_set][victim_select];

    // PLRU bits after touching way w: b0 selects the half (1 = victim in ways
    // 2/3), b1 / b2 the way inside each half; the bits on w's path are set to
    // point away from w.
    function [2:0] plru_touch;
        input [2:0] b;
        input [1:0] w;
        begin
            if (w[1] == 1'b0) plru_touch = {b[2], ~w[0], 1'b1};
            else              plru_touch = {~w[0], b[1], 1'b0};
        end
    endfunction

    // ------------------------------------------------------------------------
    // COMPARE_TAG outcome
    // ------------------------------------------------------------------------
    wire in_cmp   = (state == COMPARE_TAG);
    wire wt_hit   = cache_hit && req_we_reg && c_wt;           // needs the memory port
    wire hit_go   = cache_hit && !(wt_hit && !mem_free);
    wire lb_hit   = lb_valid && lb_match_q;
    wire pfb_hit  = !pf_busy && pf_buf_valid && buf_match_q && !lb_hit;
    wire buf_hit  = in_cmp && !cache_hit && !req_we_reg && (lb_hit || pfb_hit);
    wire cmp_miss = in_cmp && !cache_hit && mem_free && !buf_hit;
    wire cmp_wait = in_cmp && !hit_go && !buf_hit && !cmp_miss;
    wire nwa_post = cmp_miss && req_we_reg && c_nwa;          // posted word write, no allocate

    // Prefetch target: next line, or line + confirmed stride
    wire [LINE_ADDR_BITS-1:0] delta_full = req_line - last_miss_line;
    wire delta_small = (&delta_full[LINE_ADDR_BITS-1:7]) | ~(|delta_full[LINE_ADDR_BITS-1:7]);
    wire stride_ok   = delta_small && (delta_full[7:0] == last_delta) && (last_delta != 8'd0);
    wire [LINE_ADDR_BITS-1:0] pf_target =
        (c_pf == 2'd2) ? (req_line + {{(LINE_ADDR_BITS-8){last_delta[7]}}, last_delta})
                       : (req_line + 1'b1);
    wire pf_want = (c_pf == 2'd1) || (c_pf == 2'd3) || ((c_pf == 2'd2) && stride_ok);

    wire [SET_BITS-1:0]   tgt_set = pf_target[SET_BITS-1:0];
    wire [PF_TAG_CHK-1:0] tgt_tag = pf_target[SET_BITS +: PF_TAG_CHK];
    reg  tgt_present;
    integer k;
    always @(*) begin
        tgt_present = 1'b0;
        for (k = 0; k < 4; k = k + 1)
            if (way_mask[k] && valid_array[tgt_set][k] &&
                (tag_array[tgt_set][k][PF_TAG_CHK-1:0] == tgt_tag))
                tgt_present = 1'b1;
    end
    wire pf_can_issue = pf_want && mem_free && !tgt_present;

    // ------------------------------------------------------------------------
    // Responses
    // ------------------------------------------------------------------------
    wire hit_done   = in_cmp && hit_go;
    wire alloc_done = (state == ALLOCATE) && mem_resp_valid;

    assign resp_valid = hit_done | buf_hit | nwa_post | alloc_done;
    assign resp_rdata = (in_cmp && cache_hit) ?
                            hit_line[req_word_off * DATA_WIDTH +: DATA_WIDTH] :
                        in_cmp ? (lb_hit ? lb_data[req_word_off * DATA_WIDTH +: DATA_WIDTH]
                                         : pf_buf_data[req_word_off * DATA_WIDTH +: DATA_WIDTH]) :
                                 mem_resp_rdata[req_word_off * DATA_WIDTH +: DATA_WIDTH];

    assign hit_pulse  = hit_done || buf_hit;
    assign miss_pulse = cmp_miss;
    assign wb_pulse   = (state == WRITEBACK) && mem_resp_valid;

    assign ev_valid  = resp_valid;
    assign ev_we     = req_we_reg;
    assign ev_miss   = in_cmp ? nwa_post : cur_miss;
    assign ev_wb     = cur_wb;
    assign ev_pf_hit = buf_hit && pfb_hit;
    assign ev_line   = req_line;

    assign mem_op_line = mem_resp_valid && !wr_busy;
    assign mem_op_word = mem_resp_valid &&  wr_busy;
    assign mem_wait    = cmp_wait || (state == FLUSH) || (state == FLUSH_WAIT);

    // ------------------------------------------------------------------------
    // Line data storage: one write port, two asynchronous read ports, kept in
    // its own reset-free process so it maps to distributed (LUT) RAM.
    //   read 1: hit line (CPU read data, read-modify-write for write hits)
    //   read 2: line leaving the cache (write-back / flush), indexed by
    //           registered values only, so it drives mem_req_wdata directly
    // ------------------------------------------------------------------------

    assign mem_req_wdata = mem_req_word ? {{(LINE_WIDTH-DATA_WIDTH){1'b0}}, req_wdata_reg} : wb_line;

    // Line merged with the write word (fill data for allocate / write hit)
    reg [LINE_WIDTH-1:0] fill_data, hit_merged;
    always @(*) begin
        fill_data  = mem_resp_rdata;
        hit_merged = hit_line;
        if (req_we_reg)
            fill_data[req_word_off * DATA_WIDTH +: DATA_WIDTH] = req_wdata_reg;
        hit_merged[req_word_off * DATA_WIDTH +: DATA_WIDTH] = req_wdata_reg;
    end

    wire d_we_hit  = in_cmp && hit_go && req_we_reg;
    wire d_we_fill = (state == ALLOCATE) && mem_resp_valid && alloc_install;
    wire d_we_buf  = (state == IDLE) && buf_fill_q;
    wire                  d_we    = d_we_hit || d_we_fill || d_we_buf;
    wire [SET_BITS+1:0]   d_idx   = d_we_hit ? hit_idx : {req_set, victim_way_reg};
    wire [LINE_WIDTH-1:0] d_wdata = d_we_hit ? hit_merged : d_we_fill ? fill_data : pf_buf_data;

    always @(posedge clk) begin
        if (d_we)
            data_mem[d_idx] <= d_wdata;
    end

    // Flush walk
    wire fl_target = ~new_mask[fl_way] & way_mask[fl_way];
    wire fl_dirty  = valid_array[fl_set][fl_way] && dirty_array[fl_set][fl_way];
    wire fl_last   = (fl_set == NUM_SETS - 1) && (fl_way == 2'd3);

    integer s, w;

    // ------------------------------------------------------------------------
    // FSM and data path
    // ------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= IDLE;
            mem_req_valid  <= 1'b0;
            mem_req_we     <= 1'b0;
            mem_req_word   <= 1'b0;
            mem_req_addr   <= {ADDR_WIDTH{1'b0}};
            req_addr_reg   <= {ADDR_WIDTH{1'b0}};
            req_wdata_reg  <= {DATA_WIDTH{1'b0}};
            req_we_reg     <= 1'b0;
            tag_match_q    <= 4'd0;
            victim_way_reg <= 2'd0;
            alloc_install  <= 1'b1;
            cur_miss       <= 1'b0;
            cur_wb         <= 1'b0;
            bip_cnt        <= 3'd0;
            lfsr           <= 8'hA5;
            wr_busy        <= 1'b0;
            pf_busy        <= 1'b0;
            pf_buf_valid   <= 1'b0;
            pf_line        <= {LINE_ADDR_BITS{1'b0}};
            pf_buf_data    <= {LINE_WIDTH{1'b0}};
            buf_match_q    <= 1'b0;
            buf_fill_q     <= 1'b0;
            last_miss_line <= {LINE_ADDR_BITS{1'b0}};
            last_delta     <= 8'd0;
            lb_valid       <= 1'b0;
            lb_match_q     <= 1'b0;
            lb_line        <= {LINE_ADDR_BITS{1'b0}};
            lb_data        <= {LINE_WIDTH{1'b0}};
            pend_valid     <= 1'b0;
            pend_we        <= 1'b0;
            pend_addr      <= {ADDR_WIDTH{1'b0}};
            pend_wdata     <= {DATA_WIDTH{1'b0}};
            fl_set         <= {SET_BITS{1'b0}};
            fl_way         <= 2'd0;
            cfg_active     <= CFG_RESET;
            cfg_pending    <= CFG_RESET;
            for (s = 0; s < NUM_SETS; s = s + 1) begin
                plru[s]     <= 3'b000;
                fifo_ptr[s] <= 2'd0;
                for (w = 0; w < 4; w = w + 1) begin
                    valid_array[s][w] <= 1'b0;
                    dirty_array[s][w] <= 1'b0;
                    tag_array[s][w]   <= {TAG_BITS{1'b0}};
                end
            end
        end else begin
            lfsr       <= {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
            buf_fill_q <= 1'b0;

            // Background memory work finishing
            if (mem_resp_valid && pf_busy) begin
                pf_busy      <= 1'b0;
                pf_buf_valid <= 1'b1;
                pf_buf_data  <= mem_resp_rdata;
            end
            if (mem_resp_valid && wr_busy)
                wr_busy <= 1'b0;

            // Keep a request that arrives during a flush
            if (req_valid && ((state == FLUSH) || (state == FLUSH_WAIT))) begin
                pend_valid <= 1'b1;
                pend_we    <= req_we;
                pend_addr  <= req_addr;
                pend_wdata <= req_wdata;
            end

            case (state)
                // ------------------------------------------------------------
                IDLE: begin
                    mem_req_valid <= 1'b0;

                    // Install the stream-buffer line hit in the previous cycle
                    if (buf_fill_q) begin
                        tag_array[req_set][victim_way_reg]   <= req_tag;
                        valid_array[req_set][victim_way_reg] <= 1'b1;
                        dirty_array[req_set][victim_way_reg] <= 1'b0;
                        if ((c_repl != 2'd3) || (bip_cnt == 3'd0))
                            plru[req_set] <= plru_touch(plru[req_set], victim_way_reg);
                        if (c_repl == 2'd1)
                            fifo_ptr[req_set] <= (fifo_ptr[req_set] + 1'b1) & wmask2;
                        bip_cnt <= bip_cnt + 1'b1;
                    end

                    if (req_valid || pend_valid) begin
                        req_addr_reg  <= pend_valid ? pend_addr  : req_addr;
                        req_wdata_reg <= pend_valid ? pend_wdata : req_wdata;
                        req_we_reg    <= pend_valid ? pend_we    : req_we;
                        tag_match_q   <= acc_match;
                        buf_match_q   <= ((pend_valid ? pend_addr : req_addr) >> OFFSET_BITS) == pf_line;
                        lb_match_q    <= ((pend_valid ? pend_addr : req_addr) >> OFFSET_BITS) == lb_line;
                        pend_valid    <= 1'b0;
                        cur_miss      <= 1'b0;
                        cur_wb        <= 1'b0;
                        state         <= COMPARE_TAG;
                    end else if (cfg_change && mem_free && !buf_fill_q) begin
                        pf_buf_valid <= 1'b0;      // drop the buffers on any change
                        lb_valid     <= 1'b0;
                        if (shrink) begin
                            cfg_pending <= cfg;
                            fl_set      <= {SET_BITS{1'b0}};
                            fl_way      <= 2'd0;
                            state       <= FLUSH;
                        end else begin
                            cfg_active  <= cfg;
                        end
                    end
                end

                // ------------------------------------------------------------
                COMPARE_TAG: begin
                    if (hit_go) begin
                        plru[req_set] <= plru_touch(plru[req_set], hit_way);
                        if (req_we_reg) begin
                            if (c_wt) begin
                                // write-through: post the word write to memory
                                mem_req_valid <= 1'b1;
                                mem_req_we    <= 1'b1;
                                mem_req_word  <= 1'b1;
                                mem_req_addr  <= req_addr_reg;
                                wr_busy       <= 1'b1;
                            end else begin
                                dirty_array[req_set][hit_way] <= 1'b1;
                            end
                        end
                        state <= IDLE;
                    end else if (buf_hit && lb_hit) begin
                        state <= IDLE;              // served from the read buffer
                    end else if (buf_hit) begin
                        // Read served from the stream buffer; move the line into
                        // the cache next cycle, or into the read buffer when
                        // bypassing / the victim is dirty
                        pf_buf_valid   <= 1'b0;
                        victim_way_reg <= victim_select;
                        buf_fill_q     <= !c_bypass && !victim_dirty;
                        if (c_bypass || victim_dirty) begin
                            lb_valid <= 1'b1;
                            lb_line  <= req_line;
                            lb_data  <= pf_buf_data;
                        end
                        last_miss_line <= req_line;
                        last_delta     <= delta_full[7:0];
                        if (pf_can_issue) begin
                            mem_req_valid <= 1'b1;
                            mem_req_we    <= 1'b0;
                            mem_req_word  <= 1'b0;
                            mem_req_addr  <= {pf_target, {OFFSET_BITS{1'b0}}};
                            pf_line       <= pf_target;
                            pf_busy       <= 1'b1;
                        end
                        state <= IDLE;
                    end else if (cmp_miss) begin
                        pf_buf_valid <= 1'b0;          // any other miss drops the buffers
                        lb_valid     <= 1'b0;
                        cur_miss     <= 1'b1;
                        mem_req_valid <= 1'b1;
                        if (nwa_post) begin
                            // no-write-allocate: post the word write, respond now
                            mem_req_we    <= 1'b1;
                            mem_req_word  <= 1'b1;
                            mem_req_addr  <= req_addr_reg;
                            wr_busy       <= 1'b1;
                            state         <= IDLE;
                        end else if (!req_we_reg && c_bypass) begin
                            // bypass read: fetch the line, do not install it
                            alloc_install <= 1'b0;
                            mem_req_we    <= 1'b0;
                            mem_req_word  <= 1'b0;
                            mem_req_addr  <= {req_tag, req_set, {OFFSET_BITS{1'b0}}};
                            state         <= ALLOCATE;
                        end else begin
                            alloc_install  <= 1'b1;
                            victim_way_reg <= victim_select;
                            mem_req_word   <= 1'b0;
                            if (victim_dirty) begin
                                cur_wb        <= 1'b1;
                                mem_req_we    <= 1'b1;
                                mem_req_addr  <= {tag_array[req_set][victim_select], req_set, {OFFSET_BITS{1'b0}}};
                                state         <= WRITEBACK;
                            end else begin
                                mem_req_we    <= 1'b0;
                                mem_req_addr  <= {req_tag, req_set, {OFFSET_BITS{1'b0}}};
                                state         <= ALLOCATE;
                            end
                        end
                    end
                    // else: wait for background memory work (cmp_wait)
                end

                // ------------------------------------------------------------
                WRITEBACK: begin
                    mem_req_valid <= 1'b0;
                    if (mem_resp_valid) begin
                        dirty_array[req_set][victim_way_reg] <= 1'b0;
                        mem_req_valid <= 1'b1;
                        mem_req_we    <= 1'b0;
                        mem_req_addr  <= {req_tag, req_set, {OFFSET_BITS{1'b0}}};
                        state         <= ALLOCATE;
                    end
                end

                // ------------------------------------------------------------
                ALLOCATE: begin
                    mem_req_valid <= 1'b0;
                    if (mem_resp_valid) begin
                        if (alloc_install) begin
                            tag_array[req_set][victim_way_reg]   <= req_tag;
                            valid_array[req_set][victim_way_reg] <= 1'b1;
                            dirty_array[req_set][victim_way_reg] <= req_we_reg && !c_wt;
                            if ((c_repl != 2'd3) || (bip_cnt == 3'd0))
                                plru[req_set] <= plru_touch(plru[req_set], victim_way_reg);
                            if (c_repl == 2'd1)
                                fifo_ptr[req_set] <= (fifo_ptr[req_set] + 1'b1) & wmask2;
                            bip_cnt <= bip_cnt + 1'b1;
                        end else begin
                            lb_valid <= 1'b1;       // bypassed line -> read buffer
                            lb_line  <= req_line;
                            lb_data  <= mem_resp_rdata;
                        end
                        last_miss_line <= req_line;
                        last_delta     <= delta_full[7:0];

                        if (req_we_reg && c_wt) begin
                            // write-allocate + write-through: line installed clean,
                            // the word is posted to memory
                            mem_req_valid <= 1'b1;
                            mem_req_we    <= 1'b1;
                            mem_req_word  <= 1'b1;
                            mem_req_addr  <= req_addr_reg;
                            wr_busy       <= 1'b1;
                        end else if (pf_can_issue) begin
                            mem_req_valid <= 1'b1;
                            mem_req_we    <= 1'b0;
                            mem_req_word  <= 1'b0;
                            mem_req_addr  <= {pf_target, {OFFSET_BITS{1'b0}}};
                            pf_line       <= pf_target;
                            pf_busy       <= 1'b1;
                        end
                        state <= IDLE;
                    end
                end

                // ------------------------------------------------------------
                // FLUSH: walk every (set, way) being switched off; write back
                // dirty lines, invalidate, then apply the new configuration.
                // ------------------------------------------------------------
                FLUSH: begin
                    mem_req_valid <= 1'b0;
                    if (fl_target && fl_dirty) begin
                        mem_req_valid <= 1'b1;
                        mem_req_we    <= 1'b1;
                        mem_req_word  <= 1'b0;
                        mem_req_addr  <= {tag_array[fl_set][fl_way], fl_set, {OFFSET_BITS{1'b0}}};
                        state         <= FLUSH_WAIT;
                    end else begin
                        if (fl_target) valid_array[fl_set][fl_way] <= 1'b0;
                        if (fl_last) begin
                            cfg_active <= cfg_pending;
                            state      <= IDLE;
                        end else begin
                            fl_way <= fl_way + 1'b1;
                            if (fl_way == 2'd3) fl_set <= fl_set + 1'b1;
                        end
                    end
                end

                FLUSH_WAIT: begin
                    mem_req_valid <= 1'b0;
                    if (mem_resp_valid) begin
                        dirty_array[fl_set][fl_way] <= 1'b0;
                        state <= FLUSH;   // re-visits this slot (now clean), then moves on
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
