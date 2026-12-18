`timescale 1ns / 1ps
// ============================================================================
// Module Name:   top_mem_sys
// Description:   Top-Level Memory System Wrapper connecting:
//                1. CPU Request Interface
//                2. Run-time reconfigurable cache controller (cache_controller)
//                3. Configurable Multi-Cycle Main Memory Model (main_memory)
//                4. Workload-aware tuner (workload_tuner) that picks the cache
//                   configuration (ways, replacement, write policy, prefetch,
//                   bypass) for the application that is running
// ============================================================================

module top_mem_sys #(
    parameter ADDR_WIDTH  = 32,
    parameter DATA_WIDTH  = 32,
    parameter LINE_WORDS  = 4,
    parameter NUM_SETS    = 16,
    parameter WAYS        = 4,
    parameter MEM_LATENCY = 20,
    parameter MEM_SIZE_KB = 64
)(
    input  wire                  clk,
    input  wire                  rst_n,

    // CPU Interface
    input  wire                  req_valid,
    input  wire                  req_we,
    input  wire [ADDR_WIDTH-1:0] req_addr,
    input  wire [DATA_WIDTH-1:0] req_wdata,
    output wire                  resp_valid,
    output wire [DATA_WIDTH-1:0] resp_rdata,
    output wire                  stall,

    // Performance / Debug Signals
    output wire                  hit_pulse,
    output wire                  miss_pulse,
    output wire                  wb_pulse,

    // Tuner control / status
    input  wire [1:0]            tune_mode,     // 00 off (baseline), 01 auto, 10 manual (man_cfg)
    input  wire [8:0]            man_cfg,
    output wire [8:0]            cfg_active,    // configuration the cache is using
    output wire [3:0]            tune_preset,   // preset chosen by the tuner
    output wire [2:0]            active_ways,
    output wire [3:0]            way_power_en,  // per-way power-gate enable
    output wire [15:0]           tune_windows,
    output wire [15:0]           tune_changes,

    // Energy accounting / testbench helpers
    output wire                  mem_op_line,
    output wire                  mem_op_word,
    output wire                  mem_wait
);

    localparam LINE_WIDTH     = LINE_WORDS * DATA_WIDTH;
    localparam LINE_ADDR_BITS = ADDR_WIDTH - $clog2(LINE_WORDS * DATA_WIDTH / 8);

    // Cache <-> memory
    wire                  mem_req_valid;
    wire                  mem_req_we;
    wire                  mem_req_word;
    wire [ADDR_WIDTH-1:0] mem_req_addr;
    wire [LINE_WIDTH-1:0] mem_req_wdata;
    wire                  mem_resp_valid;
    wire [LINE_WIDTH-1:0] mem_resp_rdata;
    wire                  mem_busy;

    // Cache <-> tuner
    wire                      ev_valid, ev_we, ev_miss, ev_wb, ev_pf_hit;
    wire [LINE_ADDR_BITS-1:0] ev_line;
    wire [8:0]                tuner_cfg;

    cache_controller #(
        .ADDR_WIDTH (ADDR_WIDTH),
        .DATA_WIDTH (DATA_WIDTH),
        .LINE_WORDS (LINE_WORDS),
        .NUM_SETS   (NUM_SETS),
        .WAYS       (WAYS)
    ) u_cache_ctrl (
        .clk            (clk),
        .rst_n          (rst_n),
        .req_valid      (req_valid),
        .req_we         (req_we),
        .req_addr       (req_addr),
        .req_wdata      (req_wdata),
        .resp_valid     (resp_valid),
        .resp_rdata     (resp_rdata),
        .stall          (stall),
        .mem_req_valid  (mem_req_valid),
        .mem_req_we     (mem_req_we),
        .mem_req_word   (mem_req_word),
        .mem_req_addr   (mem_req_addr),
        .mem_req_wdata  (mem_req_wdata),
        .mem_resp_valid (mem_resp_valid),
        .mem_resp_rdata (mem_resp_rdata),
        .hit_pulse      (hit_pulse),
        .miss_pulse     (miss_pulse),
        .wb_pulse       (wb_pulse),
        .cfg            (tuner_cfg),
        .cfg_active     (cfg_active),
        .active_ways    (active_ways),
        .way_power_en   (way_power_en),
        .ev_valid       (ev_valid),
        .ev_we          (ev_we),
        .ev_miss        (ev_miss),
        .ev_wb          (ev_wb),
        .ev_pf_hit      (ev_pf_hit),
        .ev_line        (ev_line),
        .mem_op_line    (mem_op_line),
        .mem_op_word    (mem_op_word),
        .mem_wait       (mem_wait)
    );

    workload_tuner #(
        .LINE_ADDR_BITS (LINE_ADDR_BITS),
        .NUM_SETS       (NUM_SETS)
    ) u_tuner (
        .clk          (clk),
        .rst_n        (rst_n),
        .mode         (tune_mode),
        .man_cfg      (man_cfg),
        .ev_valid_i   (ev_valid),
        .ev_we_i      (ev_we),
        .ev_line_i    (ev_line),
        .cfg          (tuner_cfg),
        .preset       (tune_preset),
        .windows_seen (tune_windows),
        .cfg_changes  (tune_changes)
    );

    main_memory #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .DATA_WIDTH  (DATA_WIDTH),
        .LINE_WORDS  (LINE_WORDS),
        .MEM_LATENCY (MEM_LATENCY),
        .MEM_SIZE_KB (MEM_SIZE_KB)
    ) u_main_mem (
        .clk            (clk),
        .rst_n          (rst_n),
        .mem_req_valid  (mem_req_valid),
        .mem_req_we     (mem_req_we),
        .mem_req_word   (mem_req_word),
        .mem_req_addr   (mem_req_addr),
        .mem_req_wdata  (mem_req_wdata),
        .mem_resp_valid (mem_resp_valid),
        .mem_resp_rdata (mem_resp_rdata),
        .mem_busy       (mem_busy)
    );

endmodule
