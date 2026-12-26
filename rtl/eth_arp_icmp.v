// ============================================================================
// Module: eth_arp_icmp
// Description: Pure Verilog Protocol Engine for ARP (RFC 826) & ICMP Ping (RFC 792)
// - Parses received frame from mii_rx BRAM (rx_clk domain)
// - Handles ARP Request (0x0806) -> builds 60B ARP Reply
// - Handles IPv4/ICMP Echo Request (0x0800 / Proto 0x01 / Type 0x08) -> builds Echo Reply
// - Computes 16-bit 1's-complement IPv4 Header Checksum and ICMP Checksum in RTL
// - Writes reply into true dual-port TX BRAM and hands off to mii_tx via toggle CDC
// ============================================================================
`timescale 1ns / 1ps

module eth_arp_icmp #(
    parameter [47:0] FPGA_MAC = 48'h00_0A_35_00_01_02,
    parameter [31:0] FPGA_IP  = {8'd192, 8'd168, 8'd1, 8'd10}
)(
    input  wire        rx_clk,
    input  wire        rst_n,

    // Interface to mii_rx (rx_clk domain)
    input  wire        rx_frame_valid,
    input  wire [10:0] rx_frame_len,
    output reg         rx_lock,
    output reg  [10:0] rx_rd_addr,
    input  wire [7:0]  rx_rd_data,

    // Interface to mii_tx (tx_clk domain via dual-port RAM & toggle handshake)
    input  wire        tx_clk,
    output reg         tx_start_tog,
    output reg  [10:0] tx_len,
    input  wire        tx_done_tog,
    input  wire [10:0] tx_rd_addr,
    output reg  [7:0]  tx_rd_data,

    // Diagnostic status pulses (rx_clk domain)
    output reg         arp_reply_pulse,
    output reg         icmp_reply_pulse
);
    // True Dual-Port TX RAM (written in rx_clk while tx is idle, read in tx_clk)
    reg [7:0]  tx_mem [0:2047];
    reg        tx_we;
    reg [10:0] tx_waddr;
    reg [7:0]  tx_wdata;

    always @(posedge rx_clk) begin
        if (tx_we)
            tx_mem[tx_waddr] <= tx_wdata;
    end

    always @(posedge tx_clk) begin
        tx_rd_data <= tx_mem[tx_rd_addr];
    end

    // Sync tx_done_tog back into rx_clk
    reg done_s1, done_s2, done_prev;
    always @(posedge rx_clk) begin
        if (!rst_n) begin
            done_s1   <= 1'b0;
            done_s2   <= 1'b0;
            done_prev <= 1'b0;
        end else begin
            done_s1   <= tx_done_tog;
            done_s2   <= done_s1;
            done_prev <= done_s2;
        end
    end
    wire tx_done_pulse = (done_s2 ^ done_prev);

    // Helper functions to select byte from MAC / IP constants
    function [7:0] mac_byte;
        input [47:0] m;
        input [2:0]  idx;
        begin
            case (idx)
                3'd0: mac_byte = m[47:40];
                3'd1: mac_byte = m[39:32];
                3'd2: mac_byte = m[31:24];
                3'd3: mac_byte = m[23:16];
                3'd4: mac_byte = m[15:8];
                default: mac_byte = m[7:0];
            endcase
        end
    endfunction

    function [7:0] ip_byte;
        input [31:0] ip;
        input [1:0]  idx;
        begin
            case (idx)
                2'd0: ip_byte = ip[31:24];
                2'd1: ip_byte = ip[23:16];
                2'd2: ip_byte = ip[15:8];
                default: ip_byte = ip[7:0];
            endcase
        end
    endfunction

    // 1's-complement checksum final fold
    function [15:0] fold_csum;
        input [31:0] s;
        reg [16:0] f1;
        reg [16:0] f2;
        begin
            f1 = {1'b0, s[15:0]} + {1'b0, s[31:16]};
            f2 = {1'b0, f1[15:0]} + {16'd0, f1[16]};
            fold_csum = ~f2[15:0];
        end
    endfunction

    localparam [3:0] ST_IDLE        = 4'd0,
                     ST_PARSE_HDR   = 4'd1,
                     ST_DECIDE      = 4'd2,
                     ST_BUILD_ARP   = 4'd3,
                     ST_ICMP_INIT   = 4'd4,
                     ST_ICMP_COPY   = 4'd5,
                     ST_ICMP_CSUM_W = 4'd6,
                     ST_TRIGGER_TX  = 4'd7,
                     ST_WAIT_TX     = 4'd8;

    reg [3:0]  state;
    reg [10:0] frame_len;
    reg [5:0]  hdr_idx;

    // Parsed fields from RX header (first 42 bytes)
    reg [47:0] rx_src_mac;
    reg [15:0] rx_ethertype;
    reg [15:0] arp_htype, arp_ptype, arp_oper;
    reg [7:0]  arp_hlen, arp_plen;
    reg [47:0] arp_sha;
    reg [31:0] arp_spa, arp_tpa;

    reg [7:0]  ip_ver_ihl, ip_proto;
    reg [15:0] ip_total_len, ip_flags_frag;
    reg [31:0] ip_src_ip, ip_dst_ip;
    reg [7:0]  icmp_type, icmp_code;

    // Build / copy / checksum registers
    reg [5:0]  arp_wr_idx;
    reg [10:0] copy_idx;
    reg [10:0] end_idx;
    reg        copy_wait;
    reg [7:0]  out_byte;
    reg [31:0] ip_sum;
    reg [31:0] icmp_sum;
    reg [7:0]  ip_hi_byte;
    reg [7:0]  icmp_hi_byte;
    reg [1:0]  csum_step;
    reg [15:0] ip_csum_val;
    reg [15:0] icmp_csum_val;

    // Combinational calculation for next ARP reply byte
    reg [7:0] arp_reply_byte;
    always @(*) begin
        case (arp_wr_idx)
            // Ethernet Header (14B)
            6'd0:  arp_reply_byte = rx_src_mac[47:40];
            6'd1:  arp_reply_byte = rx_src_mac[39:32];
            6'd2:  arp_reply_byte = rx_src_mac[31:24];
            6'd3:  arp_reply_byte = rx_src_mac[23:16];
            6'd4:  arp_reply_byte = rx_src_mac[15:8];
            6'd5:  arp_reply_byte = rx_src_mac[7:0];
            6'd6:  arp_reply_byte = FPGA_MAC[47:40];
            6'd7:  arp_reply_byte = FPGA_MAC[39:32];
            6'd8:  arp_reply_byte = FPGA_MAC[31:24];
            6'd9:  arp_reply_byte = FPGA_MAC[23:16];
            6'd10: arp_reply_byte = FPGA_MAC[15:8];
            6'd11: arp_reply_byte = FPGA_MAC[7:0];
            6'd12: arp_reply_byte = 8'h08;
            6'd13: arp_reply_byte = 8'h06;
            // ARP Header (28B)
            6'd14: arp_reply_byte = 8'h00; // HTYPE = 1
            6'd15: arp_reply_byte = 8'h01;
            6'd16: arp_reply_byte = 8'h08; // PTYPE = 0x0800
            6'd17: arp_reply_byte = 8'h00;
            6'd18: arp_reply_byte = 8'h06; // HLEN = 6
            6'd19: arp_reply_byte = 8'h04; // PLEN = 4
            6'd20: arp_reply_byte = 8'h00; // OPER = 2 (Reply)
            6'd21: arp_reply_byte = 8'h02;
            // SHA = FPGA_MAC
            6'd22: arp_reply_byte = FPGA_MAC[47:40];
            6'd23: arp_reply_byte = FPGA_MAC[39:32];
            6'd24: arp_reply_byte = FPGA_MAC[31:24];
            6'd25: arp_reply_byte = FPGA_MAC[23:16];
            6'd26: arp_reply_byte = FPGA_MAC[15:8];
            6'd27: arp_reply_byte = FPGA_MAC[7:0];
            // SPA = FPGA_IP
            6'd28: arp_reply_byte = FPGA_IP[31:24];
            6'd29: arp_reply_byte = FPGA_IP[23:16];
            6'd30: arp_reply_byte = FPGA_IP[15:8];
            6'd31: arp_reply_byte = FPGA_IP[7:0];
            // THA = ARP Sender MAC
            6'd32: arp_reply_byte = arp_sha[47:40];
            6'd33: arp_reply_byte = arp_sha[39:32];
            6'd34: arp_reply_byte = arp_sha[31:24];
            6'd35: arp_reply_byte = arp_sha[23:16];
            6'd36: arp_reply_byte = arp_sha[15:8];
            6'd37: arp_reply_byte = arp_sha[7:0];
            // TPA = ARP Sender IP
            6'd38: arp_reply_byte = arp_spa[31:24];
            6'd39: arp_reply_byte = arp_spa[23:16];
            6'd40: arp_reply_byte = arp_spa[15:8];
            6'd41: arp_reply_byte = arp_spa[7:0];
            default: arp_reply_byte = 8'h00; // Padding up to 60 bytes
        endcase
    end

    // Combinational transform for ICMP Reply byte at copy_idx
    always @(*) begin
        if (copy_idx < 11'd6) begin
            out_byte = mac_byte(rx_src_mac, copy_idx[2:0]);
        end else if (copy_idx < 11'd12) begin
            out_byte = mac_byte(FPGA_MAC, copy_idx - 11'd6);
        end else if (copy_idx == 11'd22) begin
            out_byte = 8'd64; // TTL = 64
        end else if (copy_idx == 11'd24 || copy_idx == 11'd25) begin
            out_byte = 8'h00; // Zero IP checksum before writeback
        end else if (copy_idx >= 11'd26 && copy_idx <= 11'd29) begin
            out_byte = ip_byte(FPGA_IP, copy_idx - 11'd26);
        end else if (copy_idx >= 11'd30 && copy_idx <= 11'd33) begin
            out_byte = ip_byte(ip_src_ip, copy_idx - 11'd30);
        end else if (copy_idx == 11'd34) begin
            out_byte = 8'h00; // ICMP Type = 0 (Echo Reply)
        end else if (copy_idx == 11'd36 || copy_idx == 11'd37) begin
            out_byte = 8'h00; // Zero ICMP checksum before writeback
        end else begin
            out_byte = rx_rd_data;
        end
    end

    wire is_valid_arp = (frame_len >= 11'd42) &&
                        (rx_ethertype == 16'h0806) &&
                        (arp_htype == 16'h0001) &&
                        (arp_ptype == 16'h0800) &&
                        (arp_hlen  == 8'd6) &&
                        (arp_plen  == 8'd4) &&
                        (arp_oper  == 16'h0001) &&
                        (arp_tpa   == FPGA_IP);

    wire is_valid_icmp = (frame_len >= 11'd42) &&
                         (rx_ethertype == 16'h0800) &&
                         (ip_ver_ihl == 8'h45) &&
                         ((ip_flags_frag & 16'h3FFF) == 16'h0000) &&
                         (ip_proto == 8'h01) &&
                         (ip_dst_ip == FPGA_IP) &&
                         (ip_total_len >= 16'd28) &&
                         ({5'd0, frame_len} >= (16'd14 + ip_total_len)) &&
                         (icmp_type == 8'h08) &&
                         (icmp_code == 8'h00);

    always @(posedge rx_clk) begin
        if (!rst_n) begin
            state            <= ST_IDLE;
            rx_lock          <= 1'b0;
            rx_rd_addr       <= 11'd0;
            tx_we            <= 1'b0;
            tx_waddr         <= 11'd0;
            tx_wdata         <= 8'h00;
            tx_start_tog     <= 1'b0;
            tx_len           <= 11'd60;
            frame_len        <= 11'd0;
            hdr_idx          <= 6'd0;
            arp_reply_pulse  <= 1'b0;
            icmp_reply_pulse <= 1'b0;
            rx_src_mac       <= 48'd0;
            rx_ethertype     <= 16'd0;
            arp_htype        <= 16'd0;
            arp_ptype        <= 16'd0;
            arp_hlen         <= 8'd0;
            arp_plen         <= 8'd0;
            arp_oper         <= 16'd0;
            arp_sha          <= 48'd0;
            arp_spa          <= 32'd0;
            arp_tpa          <= 32'd0;
            ip_ver_ihl       <= 8'd0;
            ip_total_len     <= 16'd0;
            ip_flags_frag    <= 16'd0;
            ip_proto         <= 8'd0;
            ip_src_ip        <= 32'd0;
            ip_dst_ip        <= 32'd0;
            icmp_type        <= 8'd0;
            icmp_code        <= 8'd0;
            arp_wr_idx       <= 6'd0;
            copy_idx         <= 11'd0;
            end_idx          <= 11'd0;
            copy_wait        <= 1'b0;
            ip_sum           <= 32'd0;
            icmp_sum         <= 32'd0;
            ip_hi_byte       <= 8'd0;
            icmp_hi_byte     <= 8'd0;
            csum_step        <= 2'd0;
            ip_csum_val      <= 16'd0;
            icmp_csum_val    <= 16'd0;
        end else begin
            tx_we            <= 1'b0;
            arp_reply_pulse  <= 1'b0;
            icmp_reply_pulse <= 1'b0;

            case (state)
                ST_IDLE: begin
                    rx_lock <= 1'b0;
                    if (rx_frame_valid) begin
                        rx_lock    <= 1'b1;
                        frame_len  <= rx_frame_len;
                        rx_rd_addr <= 11'd6; // Start reading from Src MAC (byte 6)
                        hdr_idx    <= 6'd5;  // Next cycle rx_rd_data has byte 6 when hdr_idx==6
                        state      <= ST_PARSE_HDR;
                    end
                end

                ST_PARSE_HDR: begin
                    // Pipelined sequential scan of header bytes [6 .. 41]
                    if (hdr_idx >= 6'd6) begin
                        case (hdr_idx)
                            6'd6:  rx_src_mac[47:40] <= rx_rd_data;
                            6'd7:  rx_src_mac[39:32] <= rx_rd_data;
                            6'd8:  rx_src_mac[31:24] <= rx_rd_data;
                            6'd9:  rx_src_mac[23:16] <= rx_rd_data;
                            6'd10: rx_src_mac[15:8]  <= rx_rd_data;
                            6'd11: rx_src_mac[7:0]   <= rx_rd_data;
                            6'd12: rx_ethertype[15:8]<= rx_rd_data;
                            6'd13: rx_ethertype[7:0] <= rx_rd_data;

                            // Bytes 14..41 interpreted as BOTH ARP and IPv4/ICMP simultaneously
                            6'd14: begin arp_htype[15:8] <= rx_rd_data; ip_ver_ihl <= rx_rd_data; end
                            6'd15: arp_htype[7:0]  <= rx_rd_data;
                            6'd16: begin arp_ptype[15:8] <= rx_rd_data; ip_total_len[15:8] <= rx_rd_data; end
                            6'd17: begin arp_ptype[7:0]  <= rx_rd_data; ip_total_len[7:0]  <= rx_rd_data; end
                            6'd18: arp_hlen <= rx_rd_data;
                            6'd19: arp_plen <= rx_rd_data;
                            6'd20: begin arp_oper[15:8] <= rx_rd_data; ip_flags_frag[15:8] <= rx_rd_data; end
                            6'd21: begin arp_oper[7:0]  <= rx_rd_data; ip_flags_frag[7:0]  <= rx_rd_data; end
                            6'd22: arp_sha[47:40] <= rx_rd_data;
                            6'd23: begin arp_sha[39:32] <= rx_rd_data; ip_proto <= rx_rd_data; end
                            6'd24: arp_sha[31:24] <= rx_rd_data;
                            6'd25: arp_sha[23:16] <= rx_rd_data;
                            6'd26: begin arp_sha[15:8]  <= rx_rd_data; ip_src_ip[31:24] <= rx_rd_data; end
                            6'd27: begin arp_sha[7:0]   <= rx_rd_data; ip_src_ip[23:16] <= rx_rd_data; end
                            6'd28: begin arp_spa[31:24] <= rx_rd_data; ip_src_ip[15:8]  <= rx_rd_data; end
                            6'd29: begin arp_spa[23:16] <= rx_rd_data; ip_src_ip[7:0]   <= rx_rd_data; end
                            6'd30: begin arp_spa[15:8]  <= rx_rd_data; ip_dst_ip[31:24] <= rx_rd_data; end
                            6'd31: begin arp_spa[7:0]   <= rx_rd_data; ip_dst_ip[23:16] <= rx_rd_data; end
                            6'd32: ip_dst_ip[15:8] <= rx_rd_data;
                            6'd33: ip_dst_ip[7:0]  <= rx_rd_data;
                            6'd34: icmp_type <= rx_rd_data;
                            6'd35: icmp_code <= rx_rd_data;
                            6'd38: arp_tpa[31:24] <= rx_rd_data;
                            6'd39: arp_tpa[23:16] <= rx_rd_data;
                            6'd40: arp_tpa[15:8]  <= rx_rd_data;
                            6'd41: arp_tpa[7:0]   <= rx_rd_data;
                            default: ;
                        endcase
                    end

                    if (hdr_idx == 6'd41) begin
                        state <= ST_DECIDE;
                    end else begin
                        hdr_idx    <= hdr_idx + 6'd1;
                        rx_rd_addr <= {5'd0, hdr_idx + 6'd2};
                    end
                end

                ST_DECIDE: begin
                    if (is_valid_arp) begin
                        arp_wr_idx      <= 6'd0;
                        arp_reply_pulse <= 1'b1;
                        state           <= ST_BUILD_ARP;
                    end else if (is_valid_icmp) begin
                        copy_idx         <= 11'd0;
                        end_idx          <= 11'd14 + ip_total_len[10:0];
                        rx_rd_addr       <= 11'd0;
                        copy_wait        <= 1'b1;
                        ip_sum           <= 32'd0;
                        icmp_sum         <= 32'd0;
                        icmp_reply_pulse <= 1'b1;
                        state            <= ST_ICMP_COPY;
                    end else begin
                        rx_lock <= 1'b0;
                        state   <= ST_IDLE;
                    end
                end

                ST_BUILD_ARP: begin
                    tx_we    <= 1'b1;
                    tx_waddr <= {5'd0, arp_wr_idx};
                    tx_wdata <= arp_reply_byte;
                    if (arp_wr_idx == 6'd59) begin
                        tx_len <= 11'd60;
                        state  <= ST_TRIGGER_TX;
                    end else begin
                        arp_wr_idx <= arp_wr_idx + 6'd1;
                    end
                end

                ST_ICMP_COPY: begin
                    if (copy_wait) begin
                        // 1 cycle latency for rx_mem[0]
                        copy_wait <= 1'b0;
                    end else begin
                        tx_we    <= 1'b1;
                        tx_waddr <= copy_idx;
                        tx_wdata <= out_byte;

                        // Accumulate IPv4 header checksum over bytes [14 .. 33] (even indices 14,16..32 are high bytes)
                        if (copy_idx >= 11'd14 && copy_idx <= 11'd33) begin
                            if (copy_idx[0] == 1'b0)
                                ip_hi_byte <= out_byte;
                            else
                                ip_sum <= ip_sum + {16'd0, ip_hi_byte, out_byte};
                        end

                        // Accumulate ICMP checksum over bytes [34 .. end_idx-1] (even indices 34,36.. are high bytes)
                        if (copy_idx >= 11'd34) begin
                            if (copy_idx[0] == 1'b0) begin
                                if (copy_idx == end_idx - 11'd1)
                                    // Odd ICMP length: pad trailing byte with 0x00
                                    icmp_sum <= icmp_sum + {16'd0, out_byte, 8'h00};
                                else
                                    icmp_hi_byte <= out_byte;
                            end else begin
                                icmp_sum <= icmp_sum + {16'd0, icmp_hi_byte, out_byte};
                            end
                        end

                        if (copy_idx == end_idx - 11'd1) begin
                            csum_step <= 2'd0;
                            state     <= ST_ICMP_CSUM_W;
                        end else begin
                            copy_idx   <= copy_idx + 11'd1;
                            rx_rd_addr <= copy_idx + 11'd1;
                            copy_wait  <= 1'b1;
                        end
                    end
                end

                ST_ICMP_CSUM_W: begin
                    tx_we <= 1'b1;
                    case (csum_step)
                        2'd0: begin
                            ip_csum_val   <= fold_csum(ip_sum);
                            icmp_csum_val <= fold_csum(icmp_sum);
                            tx_waddr      <= 11'd24;
                            tx_wdata      <= fold_csum(ip_sum) >> 8;
                            csum_step     <= 2'd1;
                        end
                        2'd1: begin
                            tx_waddr  <= 11'd25;
                            tx_wdata  <= ip_csum_val[7:0];
                            csum_step <= 2'd2;
                        end
                        2'd2: begin
                            tx_waddr  <= 11'd36;
                            tx_wdata  <= icmp_csum_val[15:8];
                            csum_step <= 2'd3;
                        end
                        2'd3: begin
                            tx_waddr <= 11'd37;
                            tx_wdata <= icmp_csum_val[7:0];
                            tx_len   <= end_idx;
                            state    <= ST_TRIGGER_TX;
                        end
                    endcase
                end

                ST_TRIGGER_TX: begin
                    // Release rx_lock? Keep rx_lock=1 until TX completes so tx_mem cannot be overwritten
                    tx_start_tog <= ~tx_start_tog;
                    state        <= ST_WAIT_TX;
                end

                ST_WAIT_TX: begin
                    if (tx_done_pulse) begin
                        rx_lock <= 1'b0;
                        state   <= ST_IDLE;
                    end
                end
            endcase
        end
    end
endmodule
