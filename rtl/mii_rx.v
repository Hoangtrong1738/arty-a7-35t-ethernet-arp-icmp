// ============================================================================
// Module: mii_rx
// Description: Pure Verilog MII Ethernet Frame Receiver (25 MHz eth_rx_clk domain)
// - Detects Preamble (0x55) + SFD (0xD5)
// - Reassembles 4-bit MII nibbles (LSB first) into bytes
// - Verifies IEEE 802.3 CRC-32 residue (32'hDEBB20E3) & minimum length >= 64B
// - Stores frame (without 4-byte FCS) into inferred synchronous BRAM
// ============================================================================
`timescale 1ns / 1ps

module mii_rx (
    input  wire        rx_clk,
    input  wire        rst_n,

    // MII RX physical interface
    input  wire        rx_dv,
    input  wire        rx_er,
    input  wire [3:0]  rxd,

    // Control from protocol engine (hold rx_lock=1 while parsing current frame)
    input  wire        rx_lock,

    // Parsed frame output
    output reg         rx_frame_valid,
    output reg  [10:0] rx_frame_len,

    // Synchronous read port for protocol engine (1-cycle latency)
    input  wire [10:0] rd_addr,
    output reg  [7:0]  rd_data
);
    localparam [1:0] ST_IDLE     = 2'd0,
                     ST_PREAMBLE = 2'd1,
                     ST_DATA     = 2'd2,
                     ST_DROP     = 2'd3;

    // 2048 x 8-bit inferred Block RAM
    reg [7:0] rx_mem [0:2047];

    always @(posedge rx_clk) begin
        rd_data <= rx_mem[rd_addr];
    end

    reg [1:0]  state;
    reg        nibble_phase;   // 0 = low nibble [3:0], 1 = high nibble [7:4]
    reg [3:0]  low_nibble;
    reg [10:0] byte_cnt;
    reg        err_seen;
    reg [31:0] crc_reg;
    wire [31:0] crc_next;

    mii_crc32 u_rx_crc (
        .crc_in    (crc_reg),
        .nibble_in (rxd),
        .crc_out   (crc_next)
    );

    always @(posedge rx_clk) begin
        if (!rst_n) begin
            state          <= ST_IDLE;
            nibble_phase   <= 1'b0;
            low_nibble     <= 4'h0;
            byte_cnt       <= 11'd0;
            err_seen       <= 1'b0;
            crc_reg        <= 32'hFFFFFFFF;
            rx_frame_valid <= 1'b0;
            rx_frame_len   <= 11'd0;
        end else begin
            rx_frame_valid <= 1'b0;

            case (state)
                ST_IDLE: begin
                    nibble_phase <= 1'b0;
                    byte_cnt     <= 11'd0;
                    err_seen     <= 1'b0;
                    crc_reg      <= 32'hFFFFFFFF;
                    if (rx_dv) begin
                        if (rx_lock) begin
                            state <= ST_DROP;
                        end else if (rxd == 4'h5) begin
                            state <= ST_PREAMBLE;
                        end else begin
                            state <= ST_DROP;
                        end
                    end
                end

                ST_PREAMBLE: begin
                    if (!rx_dv) begin
                        state <= ST_IDLE;
                    end else if (rx_er) begin
                        state <= ST_DROP;
                    end else if (rxd == 4'hD) begin
                        // End of SFD (0xD5: low nibble 5, high nibble D)
                        nibble_phase <= 1'b0;
                        byte_cnt     <= 11'd0;
                        crc_reg      <= 32'hFFFFFFFF;
                        state        <= ST_DATA;
                    end else if (rxd != 4'h5) begin
                        state <= ST_DROP;
                    end
                end

                ST_DATA: begin
                    if (!rx_dv) begin
                        // End of frame: validate nibble alignment, no rx_er, len >= 64 (60B + 4B FCS), valid CRC
                        if (!nibble_phase && !err_seen && (byte_cnt >= 11'd64) && (byte_cnt <= 11'd1518) && (crc_reg == 32'hDEBB20E3)) begin
                            rx_frame_valid <= 1'b1;
                            rx_frame_len   <= byte_cnt - 11'd4; // Strip 4-byte FCS
                        end
                        state <= ST_IDLE;
                    end else begin
                        if (rx_er)
                            err_seen <= 1'b1;

                        crc_reg <= crc_next;

                        if (!nibble_phase) begin
                            low_nibble   <= rxd;
                            nibble_phase <= 1'b1;
                        end else begin
                            if (byte_cnt < 11'd1522) begin
                                rx_mem[byte_cnt] <= {rxd, low_nibble};
                                byte_cnt         <= byte_cnt + 11'd1;
                            end else begin
                                err_seen <= 1'b1;
                            end
                            nibble_phase <= 1'b0;
                        end
                    end
                end

                ST_DROP: begin
                    if (!rx_dv)
                        state <= ST_IDLE;
                end
            endcase
        end
    end
endmodule
