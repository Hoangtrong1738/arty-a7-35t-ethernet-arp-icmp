// ============================================================================
// Module: mii_crc32
// Description: IEEE 802.3 Ethernet CRC-32 (4-bit MII nibble-per-cycle, pure comb)
// Polynomial: 0x04C11DB7 (reflected: 0xEDB88320), LSB nibble transmitted first
// ============================================================================
`timescale 1ns / 1ps

module mii_crc32 (
    input  wire [31:0] crc_in,
    input  wire [3:0]  nibble_in,
    output reg  [31:0] crc_out
);
    integer i;
    reg [31:0] c;
    reg        fb;

    always @(*) begin
        c = crc_in;
        for (i = 0; i < 4; i = i + 1) begin
            fb = c[0] ^ nibble_in[i];
            c  = {1'b0, c[31:1]} ^ (fb ? 32'hEDB88320 : 32'h00000000);
        end
        crc_out = c;
    end
endmodule
