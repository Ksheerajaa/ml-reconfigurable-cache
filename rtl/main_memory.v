`timescale 1ns / 1ps
// ============================================================================
// Module Name:   main_memory
// Description:   Behavioral DRAM model with configurable latency
//                - Transfers full cache line (LINE_WORDS * DATA_WIDTH) per transaction
//                - Single-word writes (mem_req_word = 1) for write-through and
//                  no-write-allocate: data in mem_req_wdata[DATA_WIDTH-1:0]
//                - Parameterized MEM_LATENCY (default: 20 clock cycles)
//                - Deterministically pre-initialized for self-checking verification
// ============================================================================

module main_memory #(
    parameter ADDR_WIDTH  = 32,
    parameter DATA_WIDTH  = 32,
    parameter LINE_WORDS  = 4,
    parameter MEM_LATENCY = 20,
    parameter MEM_SIZE_KB = 64
)(
    input  wire                               clk,
    input  wire                               rst_n,

    // Memory Request Interface
    input  wire                               mem_req_valid,
    input  wire                               mem_req_we,
    input  wire                               mem_req_word,
    input  wire [ADDR_WIDTH-1:0]              mem_req_addr,
    input  wire [(LINE_WORDS*DATA_WIDTH)-1:0] mem_req_wdata,

    // Memory Response Interface
    output reg                                mem_resp_valid,
    output reg  [(LINE_WORDS*DATA_WIDTH)-1:0] mem_resp_rdata,
    output wire                               mem_busy
);

    localparam BYTES_PER_WORD   = DATA_WIDTH / 8;
    localparam OFFSET_BITS      = $clog2(LINE_WORDS * BYTES_PER_WORD); // 4 bits
    localparam LINE_WIDTH       = LINE_WORDS * DATA_WIDTH;             // 128 bits
    localparam NUM_LINES        = (MEM_SIZE_KB * 1024) / (LINE_WORDS * BYTES_PER_WORD); // 4096 lines
    localparam LINE_ADDR_BITS   = $clog2(NUM_LINES);                   // 12 bits

    reg [LINE_WIDTH-1:0] mem_array [0:NUM_LINES-1];

    reg                    busy;
    reg [ADDR_WIDTH-1:0]   latched_addr;
    reg                    latched_we;
    reg                    latched_word;
    reg [LINE_WIDTH-1:0]   latched_wdata;
    reg [31:0]             latency_cnt;

    assign mem_busy = busy;

    wire [LINE_ADDR_BITS-1:0] line_idx = latched_addr[OFFSET_BITS +: LINE_ADDR_BITS];
    wire [$clog2(LINE_WORDS)-1:0] word_idx = latched_addr[$clog2(BYTES_PER_WORD) +: $clog2(LINE_WORDS)];

    // Deterministic memory initialization matching testbench golden model:
    // word at byte address A holds 0x5A000000 | (A & 0x00FFFFFF).
    // Each line is built with shifts and assigned whole: Vivado synthesis
    // ignores part-select writes indexed by a loop variable in an initial
    // block ([Synth 8-311]), which left the hardware memory uninitialized.
    function [LINE_WIDTH-1:0] init_line;
        input integer line;
        integer w;
        begin
            init_line = {LINE_WIDTH{1'b0}};
            for (w = LINE_WORDS - 1; w >= 0; w = w - 1)
                init_line = (init_line << DATA_WIDTH) |
                            (32'h5A00_0000 | (((line * LINE_WORDS + w) * 4) & 32'h00FF_FFFF));
        end
    endfunction

    integer i;
    initial begin
        for (i = 0; i < NUM_LINES; i = i + 1)
            mem_array[i] = init_line(i);
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy           <= 1'b0;
            mem_resp_valid <= 1'b0;
            latency_cnt    <= 32'd0;
            latched_addr   <= {ADDR_WIDTH{1'b0}};
            latched_we     <= 1'b0;
            latched_word   <= 1'b0;
            latched_wdata  <= {LINE_WIDTH{1'b0}};
        end else begin
            mem_resp_valid <= 1'b0;

            if (!busy) begin
                if (mem_req_valid) begin
                    busy           <= 1'b1;
                    latched_addr   <= mem_req_addr;
                    latched_we     <= mem_req_we;
                    latched_word   <= mem_req_word;
                    latched_wdata  <= mem_req_wdata;
                    if (MEM_LATENCY > 1)
                        latency_cnt <= MEM_LATENCY - 1;
                    else
                        latency_cnt <= 32'd0;
                end
            end else begin
                if (latency_cnt > 0) begin
                    latency_cnt <= latency_cnt - 1;
                end else begin
                    busy           <= 1'b0;
                    mem_resp_valid <= 1'b1;
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // Memory array access: kept in its own process with no reset so Vivado can
    // infer block/distributed RAM (an async reset in the same process blocks
    // RAM inference: [Synth 8-3391]). Same cycle as mem_resp_valid is raised.
    // ------------------------------------------------------------------------
    wire mem_done = busy && (latency_cnt == 0);

    initial mem_resp_rdata = {LINE_WIDTH{1'b0}};

    always @(posedge clk) begin
        if (mem_done) begin
            if (latched_we && latched_word)
                mem_array[line_idx][word_idx * DATA_WIDTH +: DATA_WIDTH] <= latched_wdata[DATA_WIDTH-1:0];
            else if (latched_we)
                mem_array[line_idx] <= latched_wdata;
            else
                mem_resp_rdata <= mem_array[line_idx];
        end
    end

endmodule
