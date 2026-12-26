// ============================================================================
// Module: mii_tx
// Description: Pure Verilog MII Ethernet Frame Transmitter (25 MHz eth_tx_clk)
// - CDC toggle handshake (tx_start_tog from rx_clk -> tx_done_tog back)
// - Prepends 7B Preamble (0x55) + 1B SFD (0xD5)
// - Reads frame from dual-port TX buffer, zero-pads to min 60 bytes
// - Appends 4-byte IEEE 802.3 CRC-32 FCS and enforces 24-nibble IFG
// ============================================================================
`timescale 1ns / 1ps

module mii_tx (
    input  wire        tx_clk,
    input  wire        rst_n,

    // CDC toggle handshake
    input  wire        tx_start_tog,
    input  wire [10:0] tx_len,
    output reg         tx_done_tog,

    // Synchronous read port to dual-port TX RAM (1-cycle latency)
    output reg  [10:0] rd_addr,
    input  wire [7:0]  rd_data,

    // MII TX physical interface
    output reg         tx_en,
    output reg  [3:0]  txd
);
    localparam [2:0] ST_IDLE     = 3'd0,
                     ST_PREFETCH = 3'd1,
                     ST_PREAMBLE = 3'd2,
                     ST_SFD      = 3'd3,
                     ST_DATA     = 3'd4,
                     ST_FCS      = 3'd5,
                     ST_IFG      = 3'd6;

    // 2-FF CDC synchronizer for tx_start_tog
    reg sync1, sync2, prev_tog;
    always @(posedge tx_clk) begin
        if (!rst_n) begin
            sync1    <= 1'b0;
            sync2    <= 1'b0;
            prev_tog <= 1'b0;
        end else begin
            sync1    <= tx_start_tog;
            sync2    <= sync1;
            prev_tog <= sync2;
        end
    end

    wire start_pulse = (sync2 ^ prev_tog);

    reg [2:0]  state;
    reg [4:0]  cnt;
    reg [10:0] frame_len;
    reg [10:0] byte_idx;
    reg        nibble_phase;   // 0 = send low nibble, 1 = send high nibble
    reg [7:0]  cur_byte;
    reg [31:0] crc_reg;
    reg [31:0] fcs_shift;
    reg        crc_en;
    reg [3:0]  crc_nib;
    wire [31:0] crc_next;

    mii_crc32 u_tx_crc (
        .crc_in    (crc_reg),
        .nibble_in (crc_nib),
        .crc_out   (crc_next)
    );

    always @(*) begin
        crc_nib = nibble_phase ? cur_byte[7:4] : cur_byte[3:0];
    end

    always @(posedge tx_clk) begin
        if (!rst_n) begin
            state        <= ST_IDLE;
            cnt          <= 5'd0;
            frame_len    <= 11'd60;
            byte_idx     <= 11'd0;
            nibble_phase <= 1'b0;
            cur_byte     <= 8'h00;
            rd_addr      <= 11'd0;
            crc_reg      <= 32'hFFFFFFFF;
            fcs_shift    <= 32'h00000000;
            tx_en        <= 1'b0;
            txd          <= 4'h0;
            tx_done_tog  <= 1'b0;
        end else begin
            case (state)
                ST_IDLE: begin
                    tx_en        <= 1'b0;
                    txd          <= 4'h0;
                    nibble_phase <= 1'b0;
                    if (start_pulse) begin
                        frame_len <= (tx_len < 11'd60) ? 11'd60 : tx_len;
                        rd_addr   <= 11'd0;
                        byte_idx  <= 11'd0;
                        cnt       <= 5'd0;
                        crc_reg   <= 32'hFFFFFFFF;
                        state     <= ST_PREFETCH;
                    end
                end

                ST_PREFETCH: begin
                    // 1 cycle for synchronous RAM read of byte 0
                    cnt   <= 5'd0;
                    state <= ST_PREAMBLE;
                end

                ST_PREAMBLE: begin
                    // 14 nibbles of 0x5 (7 bytes of 0x55)
                    tx_en <= 1'b1;
                    txd   <= 4'h5;
                    if (cnt == 5'd13) begin
                        cnt   <= 5'd0;
                        state <= ST_SFD;
                    end else begin
                        cnt <= cnt + 5'd1;
                    end
                end

                ST_SFD: begin
                    // SFD 0xD5: low nibble 0x5, then high nibble 0xD
                    tx_en <= 1'b1;
                    if (cnt == 5'd0) begin
                        txd <= 4'h5;
                        cnt <= 5'd1;
                    end else begin
                        txd          <= 4'hD;
                        cur_byte     <= (byte_idx < tx_len) ? rd_data : 8'h00;
                        rd_addr      <= 11'd1; // Prefetch byte 1
                        nibble_phase <= 1'b0;
                        cnt          <= 5'd0;
                        state        <= ST_DATA;
                    end
                end

                ST_DATA: begin
                    tx_en   <= 1'b1;
                    crc_reg <= crc_next;

                    if (!nibble_phase) begin
                        txd          <= cur_byte[3:0];
                        nibble_phase <= 1'b1;
                    end else begin
                        txd          <= cur_byte[7:4];
                        nibble_phase <= 1'b0;

                        if (byte_idx == frame_len - 11'd1) begin
                            // Finished last frame byte; latch inverted CRC-32 for FCS phase
                            fcs_shift <= ~crc_next;
                            cnt       <= 5'd0;
                            state     <= ST_FCS;
                        end else begin
                            byte_idx <= byte_idx + 11'd1;
                            cur_byte <= ((byte_idx + 11'd1) < tx_len) ? rd_data : 8'h00;
                            rd_addr  <= byte_idx + 11'd2;
                        end
                    end
                end

                ST_FCS: begin
                    // Send 8 nibbles (4 bytes) of ~CRC-32, LSB nibble first
                    tx_en     <= 1'b1;
                    txd       <= fcs_shift[3:0];
                    fcs_shift <= {4'h0, fcs_shift[31:4]};
                    if (cnt == 5'd7) begin
                        cnt   <= 5'd0;
                        state <= ST_IFG;
                    end else begin
                        cnt <= cnt + 5'd1;
                    end
                end

                ST_IFG: begin
                    // 24 nibbles = 12 bytes Inter-Frame Gap (96 bit times)
                    tx_en <= 1'b0;
                    txd   <= 4'h0;
                    if (cnt == 5'd23) begin
                        tx_done_tog <= ~tx_done_tog;
                        state       <= ST_IDLE;
                    end else begin
                        cnt <= cnt + 5'd1;
                    end
                end
            endcase
        end
    end
endmodule
