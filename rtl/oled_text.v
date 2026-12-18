`timescale 1ns / 1ps
// ============================================================================
// Module Name:   oled_text
// Description:   4 lines x 16 characters (8x8 font) text renderer for the
//                128x32 OLED. Produces the display byte for pix_idx
//                (page = idx[8:7] = text line, column = idx[6:0]).
//
//   Screen templates are 16-character strings. Placeholders:
//     lowercase 'a'..'x' : digit of a value. n = ch - 'a';
//                          value = n / 4, digit = 3 - (n % 4)  (thousands..ones)
//                          e.g. "abcd" = value 0, "efgh" = value 1.
//                          Leading zeros are blanked down to the ones digit,
//                          or down to the hundreds digit when fx[value] = 1
//                          (fixed-point x100 numbers, written "ef.gh").
//     "{|}~"             : "PASS" when pass = 1, otherwise "FAIL".
//   Values are converted to BCD by a small sequential double-dabble engine.
//   Rendering is a 3-stage pipeline; pix_idx is held for a whole SPI byte.
// ============================================================================

module oled_text (
    input  wire        clk,
    input  wire [2:0]  screen,
    input  wire [255:0] dyn,      // screen 6: text of lines 1 and 2
    input  wire [83:0] vals,      // 6 values x 14 bits (each 0..9999)
    input  wire [5:0]  fx,
    input  wire        pass,
    input  wire [8:0]  pix_idx,
    output reg  [7:0]  pix_byte
);

    // ------------------------------------------------------------------------
    // Binary -> BCD (4 digits), one value at a time, round robin
    // ------------------------------------------------------------------------
    reg [15:0] bcd_r [0:5];
    reg [2:0]  cv_idx  = 3'd0;
    reg [3:0]  cv_bit  = 4'd0;
    reg [13:0] cv_bin  = 14'd0;
    reg [15:0] cv_bcd  = 16'd0;

    integer n;
    initial for (n = 0; n < 6; n = n + 1) bcd_r[n] = 16'd0;

    wire [13:0] cv_src = vals[cv_idx*14 +: 14];
    wire [15:0] cv_adj = { (cv_bcd[15:12] >= 4'd5) ? cv_bcd[15:12] + 4'd3 : cv_bcd[15:12],
                           (cv_bcd[11:8]  >= 4'd5) ? cv_bcd[11:8]  + 4'd3 : cv_bcd[11:8],
                           (cv_bcd[7:4]   >= 4'd5) ? cv_bcd[7:4]   + 4'd3 : cv_bcd[7:4],
                           (cv_bcd[3:0]   >= 4'd5) ? cv_bcd[3:0]   + 4'd3 : cv_bcd[3:0] };

    always @(posedge clk) begin
        if (cv_bit == 4'd0) begin
            cv_bin <= (cv_src > 14'd9999) ? 14'd9999 : cv_src;
            cv_bcd <= 16'd0;
            cv_bit <= 4'd1;
        end else begin
            {cv_bcd, cv_bin} <= {cv_adj, cv_bin} << 1;
            if (cv_bit == 4'd14) begin
                bcd_r[cv_idx] <= cv_adj[14:0] << 1 | cv_bin[13];
                cv_bit        <= 4'd0;
                cv_idx        <= (cv_idx == 3'd5) ? 3'd0 : cv_idx + 1'b1;
            end else begin
                cv_bit <= cv_bit + 1'b1;
            end
        end
    end

    // ------------------------------------------------------------------------
    // Screen templates
    // ------------------------------------------------------------------------
    function [127:0] tmpl;
        input [2:0] scr;
        input [1:0] row;
        begin
            case ({scr, row})
                // 0: summary
                5'b000_00: tmpl = "CACHE CTRL DEMO ";
                5'b000_01: tmpl = "4WAY 16SET 1KB  ";
                5'b000_10: tmpl = "PASS d/5 ERR jkl";
                5'b000_11: tmpl = "LOOPS efgh  {|}~";
                // 1: sequential stream
                5'b001_00: tmpl = "1 SEQ READ 4KB  ";
                5'b001_01: tmpl = "HIT RATE   bcd% ";
                5'b001_10: tmpl = "AVG LAT ef.ghCY ";
                5'b001_11: tmpl = "ERR ijkl   {|}~ ";
                // 2: stride sweep
                5'b010_00: tmpl = "2 STRIDE HIT%   ";
                5'b010_01: tmpl = " 4B bcd% 8B fgh%";
                5'b010_10: tmpl = "16B jkl%32B nop%";
                5'b010_11: tmpl = "L16 qr.stCY {|}~";
                // 3: lmbench-style working-set sweep (avg cycles per access)
                5'b011_00: tmpl = "3 LMBENCH LAT CY";
                5'b011_01: tmpl = "128B cd  256B gh";
                5'b011_10: tmpl = "512B kl  1KB op ";
                5'b011_11: tmpl = " 2KB st  4KB wx ";
                // 4: associativity / conflict
                5'b100_00: tmpl = "4 ASSOC 4-WAY   ";
                5'b100_01: tmpl = "1 LINE  HIT bcd%";
                5'b100_10: tmpl = "4 LINES HIT fgh%";
                5'b100_11: tmpl = "5 LINES HIT jkl%";
                // 6: live reconfiguration demo (lines 1-2 come from dyn)
                5'b110_10: tmpl = "HIT bcd% CYef.gh";
                5'b110_11: tmpl = "E ij.kl CHG mnop";
                // 5: March C-
                5'b101_00: tmpl = "5 MARCH C- 2KB  ";
                5'b101_01: tmpl = "OPS abcd WB ijkl";
                5'b101_10: tmpl = "ERRORS efgh     ";
                5'b101_11: tmpl = "RESULT  {|}~    ";
                default:   tmpl = "                ";
            endcase
        end
    endfunction

    // ------------------------------------------------------------------------
    // 8x8 font (public-domain font8x8_basic; rows top..bottom, bit0 = left)
    // ------------------------------------------------------------------------
    function [63:0] font;
        input [7:0] c;
        begin
            case (c)
                "0": font = 64'h3E63737B6F673E00;
                "1": font = 64'h0C0E0C0C0C0C3F00;
                "2": font = 64'h1E33301C06333F00;
                "3": font = 64'h1E33301C30331E00;
                "4": font = 64'h383C36337F307800;
                "5": font = 64'h3F031F3030331E00;
                "6": font = 64'h1C06031F33331E00;
                "7": font = 64'h3F3330180C0C0C00;
                "8": font = 64'h1E33331E33331E00;
                "9": font = 64'h1E33333E30180E00;
                "A": font = 64'h0C1E33333F333300;
                "B": font = 64'h3F66663E66663F00;
                "C": font = 64'h3C66030303663C00;
                "D": font = 64'h1F36666666361F00;
                "E": font = 64'h7F46161E16467F00;
                "F": font = 64'h7F46161E16060F00;
                "G": font = 64'h3C66030373667C00;
                "H": font = 64'h3333333F33333300;
                "I": font = 64'h1E0C0C0C0C0C1E00;
                "J": font = 64'h7830303033331E00;
                "K": font = 64'h6766361E36666700;
                "L": font = 64'h0F06060646667F00;
                "M": font = 64'h63777F7F6B636300;
                "N": font = 64'h63676F7B73636300;
                "O": font = 64'h1C36636363361C00;
                "P": font = 64'h3F66663E06060F00;
                "Q": font = 64'h1E3333333B1E3800;
                "R": font = 64'h3F66663E36666700;
                "S": font = 64'h1E33070E38331E00;
                "T": font = 64'h3F2D0C0C0C0C1E00;
                "U": font = 64'h3333333333333F00;
                "V": font = 64'h33333333331E0C00;
                "W": font = 64'h6363636B7F776300;
                "X": font = 64'h6363361C1C366300;
                "Y": font = 64'h3333331E0C0C1E00;
                "Z": font = 64'h7F6331184C667F00;
                "%": font = 64'h006333180C666300;
                ".": font = 64'h00000000000C0C00;
                "-": font = 64'h0000003F00000000;
                "/": font = 64'h6030180C06030100;
                default: font = 64'h0;
            endcase
        end
    endfunction

    // ------------------------------------------------------------------------
    // Render pipeline
    // ------------------------------------------------------------------------
    wire [1:0] row  = pix_idx[8:7];
    wire [3:0] col  = pix_idx[6:3];
    wire [2:0] px   = pix_idx[2:0];

    wire [127:0] line = (screen == 3'd6 && row == 2'd0) ? dyn[255:128] :
                        (screen == 3'd6 && row == 2'd1) ? dyn[127:0]   : tmpl(screen, row);

    // stage 1: template character
    reg [7:0] s1_ch = 8'h20;
    always @(posedge clk) s1_ch <= line[(15 - col) * 8 +: 8];

    // stage 2: resolve placeholders
    wire [4:0]  ph_n   = s1_ch - "a";
    wire [2:0]  ph_v   = ph_n[4:2];
    wire [1:0]  ph_d   = 2'd3 - ph_n[1:0];
    wire [15:0] ph_bcd = bcd_r[ph_v];
    wire [3:0]  ph_dig = ph_bcd[ph_d*4 +: 4];
    wire [1:0]  ph_min = fx[ph_v] ? 2'd2 : 2'd0;
    reg         ph_lead0;
    always @(*) begin
        case (ph_d)
            2'd3: ph_lead0 = (ph_bcd[15:12] == 4'd0);
            2'd2: ph_lead0 = (ph_bcd[15:8]  == 8'd0);
            2'd1: ph_lead0 = (ph_bcd[15:4]  == 12'd0);
            default: ph_lead0 = 1'b0;
        endcase
    end

    reg [7:0] s2_ch = 8'h20;
    always @(posedge clk) begin
        if (s1_ch >= "a" && s1_ch <= "x")
            s2_ch <= (ph_lead0 && (ph_d > ph_min)) ? " " : ("0" + {4'd0, ph_dig});
        else if (s1_ch == "{") s2_ch <= pass ? "P" : "F";
        else if (s1_ch == "|") s2_ch <= "A";
        else if (s1_ch == "}") s2_ch <= pass ? "S" : "I";
        else if (s1_ch == "~") s2_ch <= pass ? "S" : "L";
        else                   s2_ch <= s1_ch;
    end

    // stage 3: glyph, then column byte (bit r = pixel row r, LSB = top)
    reg [63:0] s3_glyph = 64'd0;
    always @(posedge clk) s3_glyph <= font(s2_ch);

    integer r;
    always @(posedge clk) begin
        for (r = 0; r < 8; r = r + 1)
            pix_byte[r] <= s3_glyph[(7 - r) * 8 + px];
    end

endmodule
