`timescale 1ns / 1ps
// ============================================================================
// Module Name:   oled_ctrl
// Description:   Driver for the ZedBoard on-board 128x32 OLED (SSD1306
//                controller, UG-2832HSWEG04 panel), 4-wire SPI, no CS.
//
//   Power-up follows Digilent's PmodOLED/OLED driver (OledDriver.c):
//     VDD on, 1 ms, RES high, 1 ms, 0xAE, RES pulse low 1 ms, 1 ms,
//     0x8D 0x14 (charge pump), 0xD9 0xF1 (pre-charge), 0xA6,
//     VBAT on, 100 ms, 0xAF (display on)
//   VDD / VBAT controls are active low (0 = supply on), RES is active low.
//
//   Then it refreshes forever: orientation commands, horizontal addressing
//   (0x20 0x00, columns 0-127, pages 0-3) and 512 data bytes. Each byte is
//   requested through pix_idx (page = idx[8:7], column = idx[6:0]) and must
//   be valid on pix_byte a few cycles later (it is sampled one byte later).
//
//   SPI: mode 3 (SCLK idles high, data sampled on rising edge), MSB first,
//   SCLK = clk / (2*HALF_DIV) (100 MHz / 32 = 3.125 MHz, SSD1306 max 10 MHz).
// ============================================================================

module oled_ctrl #(
    parameter MS_CYCLES = 100000,   // clock cycles per millisecond
    parameter HALF_DIV  = 16        // SCLK half period in clock cycles
)(
    input  wire       clk,
    input  wire       rst_n,
    input  wire       rot180,       // rotate image 180 degrees
    input  wire       mirror,       // mirror image left/right

    output reg  [8:0] pix_idx,
    input  wire [7:0] pix_byte,

    output reg        oled_sclk,
    output reg        oled_sdin,
    output reg        oled_dc,
    output reg        oled_res,
    output reg        oled_vbat,
    output reg        oled_vdd
);

    localparam K_PINS = 3'd0, K_DELAY = 3'd1, K_CMD = 3'd2, K_ORIENT = 3'd3,
               K_DATA = 3'd4, K_JUMP  = 3'd5;
    localparam [5:0] FRAME_PC = 6'd19;

    reg  [5:0] pc;
    reg  [2:0] kind;
    reg  [7:0] arg;

    // Sequence ROM. K_PINS arg = {vdd_n, vbat_n, res_n}
    always @(*) begin
        kind = K_CMD; arg = 8'hE3;          // 0xE3 = NOP
        case (pc)
            6'd0 : begin kind = K_PINS;   arg = 8'b110; end   // supplies off, in reset
            6'd1 : begin kind = K_DELAY;  arg = 8'd1;   end
            6'd2 : begin kind = K_PINS;   arg = 8'b010; end   // VDD on
            6'd3 : begin kind = K_DELAY;  arg = 8'd1;   end
            6'd4 : begin kind = K_PINS;   arg = 8'b011; end   // RES high
            6'd5 : begin kind = K_DELAY;  arg = 8'd1;   end
            6'd6 : begin kind = K_CMD;    arg = 8'hAE;  end   // display off
            6'd7 : begin kind = K_PINS;   arg = 8'b010; end   // RES low
            6'd8 : begin kind = K_DELAY;  arg = 8'd1;   end
            6'd9 : begin kind = K_PINS;   arg = 8'b011; end   // RES high
            6'd10: begin kind = K_DELAY;  arg = 8'd1;   end
            6'd11: begin kind = K_CMD;    arg = 8'h8D;  end   // charge pump
            6'd12: begin kind = K_CMD;    arg = 8'h14;  end
            6'd13: begin kind = K_CMD;    arg = 8'hD9;  end   // pre-charge
            6'd14: begin kind = K_CMD;    arg = 8'hF1;  end
            6'd15: begin kind = K_CMD;    arg = 8'hA6;  end   // normal (not inverted)
            6'd16: begin kind = K_PINS;   arg = 8'b001; end   // VBAT on
            6'd17: begin kind = K_DELAY;  arg = 8'd100; end
            6'd18: begin kind = K_CMD;    arg = 8'hAF;  end   // display on
            // ---- frame refresh loop ----
            6'd19: begin kind = K_ORIENT; arg = 8'd0;   end   // segment remap
            6'd20: begin kind = K_ORIENT; arg = 8'd1;   end   // COM scan direction
            6'd21: begin kind = K_CMD;    arg = 8'hDA;  end   // COM pin config
            6'd22: begin kind = K_ORIENT; arg = 8'd2;   end
            6'd23: begin kind = K_CMD;    arg = 8'h20;  end   // addressing mode
            6'd24: begin kind = K_CMD;    arg = 8'h00;  end   //   horizontal
            6'd25: begin kind = K_CMD;    arg = 8'h21;  end   // column range
            6'd26: begin kind = K_CMD;    arg = 8'h00;  end
            6'd27: begin kind = K_CMD;    arg = 8'h7F;  end
            6'd28: begin kind = K_CMD;    arg = 8'h22;  end   // page range
            6'd29: begin kind = K_CMD;    arg = 8'h00;  end
            6'd30: begin kind = K_CMD;    arg = 8'h03;  end
            6'd31: begin kind = K_DATA;   arg = 8'd0;   end   // 512 bytes
            6'd32: begin kind = K_JUMP;   arg = {2'b00, FRAME_PC}; end
            default: ;
        endcase
    end

    // Digilent default orientation: A1 C8 DA 20 ; alternate (180 deg): A0 C0 DA 02
    reg [7:0] orient_byte;
    always @(*) begin
        case (arg[1:0])
            2'd0:    orient_byte = (rot180 ^ mirror) ? 8'hA0 : 8'hA1;
            2'd1:    orient_byte = rot180 ? 8'hC0 : 8'hC8;
            default: orient_byte = rot180 ? 8'h02 : 8'h20;
        endcase
    end

    // ------------------------------------------------------------------------
    // SPI byte engine + sequencer
    // ------------------------------------------------------------------------
    localparam SQ_FETCH = 2'd0, SQ_DELAY = 2'd1, SQ_WAIT = 2'd2, SQ_DWAIT = 2'd3;

    reg  [1:0]  sq;
    reg  [16:0] dcnt;
    reg  [7:0]  mscnt;

    reg         spi_busy;
    reg  [7:0]  shreg;
    reg  [2:0]  bitn;
    reg         ph;
    reg  [7:0]  divc;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc        <= 6'd0;
            sq        <= SQ_FETCH;
            dcnt      <= 17'd0;
            mscnt     <= 8'd0;
            pix_idx   <= 9'd0;
            spi_busy  <= 1'b0;
            shreg     <= 8'd0;
            bitn      <= 3'd0;
            ph        <= 1'b0;
            divc      <= 8'd0;
            oled_sclk <= 1'b1;
            oled_sdin <= 1'b0;
            oled_dc   <= 1'b0;
            oled_res  <= 1'b0;
            oled_vbat <= 1'b1;
            oled_vdd  <= 1'b1;
        end else begin
            // ---------------- SPI shifter ----------------
            if (spi_busy) begin
                if (divc == HALF_DIV - 1) begin
                    divc <= 8'd0;
                    if (!ph) begin
                        ph        <= 1'b1;
                        oled_sclk <= 1'b1;              // rising edge: slave samples
                    end else begin
                        ph <= 1'b0;
                        if (bitn == 3'd0) begin
                            spi_busy <= 1'b0;           // SCLK stays high (idle)
                        end else begin
                            bitn      <= bitn - 1'b1;
                            shreg     <= {shreg[6:0], 1'b0};
                            oled_sdin <= shreg[6];
                            oled_sclk <= 1'b0;
                        end
                    end
                end else begin
                    divc <= divc + 1'b1;
                end
            end

            // ---------------- Sequencer ----------------
            case (sq)
                SQ_FETCH: begin
                    case (kind)
                        K_PINS: begin
                            {oled_vdd, oled_vbat, oled_res} <= arg[2:0];
                            pc <= pc + 1'b1;
                        end
                        K_DELAY: begin
                            dcnt  <= 17'd0;
                            mscnt <= arg;
                            sq    <= SQ_DELAY;
                        end
                        K_CMD, K_ORIENT: begin
                            shreg     <= (kind == K_CMD) ? arg : orient_byte;
                            oled_sdin <= (kind == K_CMD) ? arg[7] : orient_byte[7];
                            oled_dc   <= 1'b0;
                            oled_sclk <= 1'b0;
                            bitn      <= 3'd7;
                            ph        <= 1'b0;
                            divc      <= 8'd0;
                            spi_busy  <= 1'b1;
                            sq        <= SQ_WAIT;
                        end
                        K_DATA: begin
                            shreg     <= pix_byte;
                            oled_sdin <= pix_byte[7];
                            oled_dc   <= 1'b1;
                            oled_sclk <= 1'b0;
                            bitn      <= 3'd7;
                            ph        <= 1'b0;
                            divc      <= 8'd0;
                            spi_busy  <= 1'b1;
                            pix_idx   <= pix_idx + 1'b1;   // prefetch next byte
                            sq        <= SQ_DWAIT;
                        end
                        K_JUMP: begin
                            pc      <= arg[5:0];
                            pix_idx <= 9'd0;
                        end
                        default: pc <= pc + 1'b1;
                    endcase
                end

                SQ_DELAY: begin
                    if (dcnt == MS_CYCLES - 1) begin
                        dcnt <= 17'd0;
                        if (mscnt <= 8'd1) begin
                            pc <= pc + 1'b1;
                            sq <= SQ_FETCH;
                        end else begin
                            mscnt <= mscnt - 1'b1;
                        end
                    end else begin
                        dcnt <= dcnt + 1'b1;
                    end
                end

                SQ_WAIT: begin
                    if (!spi_busy) begin
                        pc <= pc + 1'b1;
                        sq <= SQ_FETCH;
                    end
                end

                SQ_DWAIT: begin
                    if (!spi_busy) begin
                        if (pix_idx == 9'd0) pc <= pc + 1'b1;  // all 512 bytes sent
                        sq <= SQ_FETCH;
                    end
                end
            endcase
        end
    end

endmodule
