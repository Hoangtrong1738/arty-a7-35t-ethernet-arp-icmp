// ============================================================================
// Module: arty_eth_top
// Description: Top-level Pure Verilog RTL Ethernet ARP & ICMP Responder for Arty A7-35T
// - ZERO pre-built Xilinx IP cores (no MicroBlaze, no AXI EthernetLite, no Clocking Wizard)
// - Generates 25 MHz eth_ref_clk (G18) directly from 100 MHz oscillator via pure RTL divider
// - Holds PHY reset eth_rst_n (C16) low for ~21 ms after startup/reset
// - Handles ARP (0x0806) & ICMP Echo Ping (0x0800 / Proto 0x01)
// - Visualizes activity on 4 onboard LEDs (Heartbeat, RX, ARP Reply, ICMP Reply)
// ============================================================================
`timescale 1ns / 1ps

module arty_eth_top #(
    parameter [47:0]  FPGA_MAC    = 48'h00_0A_35_00_01_02,
    parameter [31:0]  FPGA_IP     = {8'd192, 8'd168, 8'd1, 8'd10},
    parameter integer RST_CNT_BIT = 21
)(
    input  wire       clk_100m,      // Pin E3 (100 MHz oscillator)
    input  wire       ck_rst_n,      // Pin C2 (Active-low reset button)

    // Ethernet MII interface to TI DP83848J PHY
    output wire       eth_ref_clk,   // Pin G18 (25 MHz PHY reference clock)
    output reg        eth_rst_n,     // Pin C16 (Active-low PHY reset)
    input  wire       eth_rx_clk,    // Pin F15 (25 MHz from PHY)
    input  wire       eth_rx_dv,     // Pin G16
    input  wire       eth_rx_er,     // Pin C17
    input  wire [3:0] eth_rxd,       // Pins {G17, E18, E17, D18}
    input  wire       eth_tx_clk,    // Pin H16 (25 MHz from PHY)
    output wire       eth_tx_en,     // Pin H15
    output wire [3:0] eth_txd,       // Pins {H17, J13, J14, H14}

    // 4 onboard LEDs for visual status
    output wire [3:0] led            // Pins {T10, T9, J5, H5}
);
    // 1. Pure RTL 100 MHz -> 25 MHz clock divider for PHY reference clock (G18)
    reg clk_div2    = 1'b0;
    reg ref_clk_25m = 1'b0;

    always @(posedge clk_100m) begin
        clk_div2 <= ~clk_div2;
        if (clk_div2)
            ref_clk_25m <= ~ref_clk_25m;
    end
    assign eth_ref_clk = ref_clk_25m;

    // 2. Power-on / button reset stretching (~21 ms @ 100 MHz when RST_CNT_BIT=21)
    reg [RST_CNT_BIT:0] rst_cnt = {(RST_CNT_BIT+1){1'b0}};
    always @(posedge clk_100m) begin
        if (!ck_rst_n) begin
            rst_cnt   <= {(RST_CNT_BIT+1){1'b0}};
            eth_rst_n <= 1'b0;
        end else if (!rst_cnt[RST_CNT_BIT]) begin
            rst_cnt   <= rst_cnt + 1'b1;
            eth_rst_n <= 1'b0;
        end else begin
            eth_rst_n <= 1'b1;
        end
    end

    // Synchronize eth_rst_n into eth_rx_clk and eth_tx_clk domains
    reg rx_rst_s1 = 1'b0, rx_rst_n = 1'b0;
    always @(posedge eth_rx_clk or negedge eth_rst_n) begin
        if (!eth_rst_n) begin
            rx_rst_s1 <= 1'b0;
            rx_rst_n  <= 1'b0;
        end else begin
            rx_rst_s1 <= 1'b1;
            rx_rst_n  <= rx_rst_s1;
        end
    end

    reg tx_rst_s1 = 1'b0, tx_rst_n = 1'b0;
    always @(posedge eth_tx_clk or negedge eth_rst_n) begin
        if (!eth_rst_n) begin
            tx_rst_s1 <= 1'b0;
            tx_rst_n  <= 1'b0;
        end else begin
            tx_rst_s1 <= 1'b1;
            tx_rst_n  <= tx_rst_s1;
        end
    end

    // 3. Instantiate MII RX, Protocol Engine (ARP + ICMP), and MII TX
    wire        rx_frame_valid;
    wire [10:0] rx_frame_len;
    wire        rx_lock;
    wire [10:0] rx_rd_addr;
    wire [7:0]  rx_rd_data;

    wire        tx_start_tog;
    wire [10:0] tx_len;
    wire        tx_done_tog;
    wire [10:0] tx_rd_addr;
    wire [7:0]  tx_rd_data;

    wire        arp_reply_pulse;
    wire        icmp_reply_pulse;

    mii_rx u_mii_rx (
        .rx_clk         (eth_rx_clk),
        .rst_n          (rx_rst_n),
        .rx_dv          (eth_rx_dv),
        .rx_er          (eth_rx_er),
        .rxd            (eth_rxd),
        .rx_lock        (rx_lock),
        .rx_frame_valid (rx_frame_valid),
        .rx_frame_len   (rx_frame_len),
        .rd_addr        (rx_rd_addr),
        .rd_data        (rx_rd_data)
    );

    eth_arp_icmp #(
        .FPGA_MAC (FPGA_MAC),
        .FPGA_IP  (FPGA_IP)
    ) u_eth_arp_icmp (
        .rx_clk           (eth_rx_clk),
        .rst_n            (rx_rst_n),
        .rx_frame_valid   (rx_frame_valid),
        .rx_frame_len     (rx_frame_len),
        .rx_lock          (rx_lock),
        .rx_rd_addr       (rx_rd_addr),
        .rx_rd_data       (rx_rd_data),
        .tx_clk           (eth_tx_clk),
        .tx_start_tog     (tx_start_tog),
        .tx_len           (tx_len),
        .tx_done_tog      (tx_done_tog),
        .tx_rd_addr       (tx_rd_addr),
        .tx_rd_data       (tx_rd_data),
        .arp_reply_pulse  (arp_reply_pulse),
        .icmp_reply_pulse (icmp_reply_pulse)
    );

    mii_tx u_mii_tx (
        .tx_clk       (eth_tx_clk),
        .rst_n        (tx_rst_n),
        .tx_start_tog (tx_start_tog),
        .tx_len       (tx_len),
        .tx_done_tog  (tx_done_tog),
        .rd_addr      (tx_rd_addr),
        .rd_data      (tx_rd_data),
        .tx_en        (eth_tx_en),
        .txd          (eth_txd)
    );

    // 4. Visual LED indicators (~100-200 ms pulse stretchers in rx_clk 25 MHz domain)
    reg [25:0] hb_cnt = 26'd0;
    always @(posedge clk_100m) begin
        hb_cnt <= hb_cnt + 26'd1;
    end

    reg [21:0] rx_stretch   = 22'd0; // ~167 ms @ 25 MHz
    reg [21:0] arp_stretch  = 22'd0;
    reg [21:0] icmp_stretch = 22'd0;

    always @(posedge eth_rx_clk) begin
        if (!rx_rst_n) begin
            rx_stretch   <= 22'd0;
            arp_stretch  <= 22'd0;
            icmp_stretch <= 22'd0;
        end else begin
            if (rx_frame_valid)
                rx_stretch <= 22'h3FFFFF;
            else if (rx_stretch != 22'd0)
                rx_stretch <= rx_stretch - 22'd1;

            if (arp_reply_pulse)
                arp_stretch <= 22'h3FFFFF;
            else if (arp_stretch != 22'd0)
                arp_stretch <= arp_stretch - 22'd1;

            if (icmp_reply_pulse)
                icmp_stretch <= 22'h3FFFFF;
            else if (icmp_stretch != 22'd0)
                icmp_stretch <= icmp_stretch - 22'd1;
        end
    end

    assign led[0] = hb_cnt[25];              // Heartbeat (~1.49 Hz)
    assign led[1] = (rx_stretch   != 22'd0); // Valid RX Ethernet frame indicator
    assign led[2] = (arp_stretch  != 22'd0); // ARP Reply sent indicator
    assign led[3] = (icmp_stretch != 22'd0); // ICMP Ping Reply sent indicator
endmodule
