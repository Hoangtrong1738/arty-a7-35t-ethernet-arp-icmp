// ============================================================================
// Testbench: tb_eth_arp_icmp
// Self-checking simulation for pure Verilog RTL Ethernet ARP & ICMP Ping
// ============================================================================
`timescale 1ns / 1ps

module tb_eth_arp_icmp;
    reg        clk_100m = 1'b0;
    reg        ck_rst_n = 1'b0;

    wire       eth_ref_clk;
    wire       eth_rst_n;
    reg        eth_rx_clk = 1'b0;
    reg        eth_rx_dv  = 1'b0;
    reg        eth_rx_er  = 1'b0;
    reg  [3:0] eth_rxd    = 4'h0;
    reg        eth_tx_clk = 1'b0;
    wire       eth_tx_en;
    wire [3:0] eth_txd;
    wire [3:0] led;

    // 100 MHz system clock
    always #5 clk_100m = ~clk_100m;

    // PHY RX & TX clocks (25 MHz, slightly phase-offset to exercise CDC)
    always #20 eth_rx_clk = ~eth_rx_clk;
    initial #7 forever #20 eth_tx_clk = ~eth_tx_clk;

    arty_eth_top #(
        .FPGA_MAC    (48'h00_0A_35_00_01_02),
        .FPGA_IP     ({8'd192, 8'd168, 8'd1, 8'd10}),
        .RST_CNT_BIT (4)
    ) dut (
        .clk_100m    (clk_100m),
        .ck_rst_n    (ck_rst_n),
        .eth_ref_clk (eth_ref_clk),
        .eth_rst_n   (eth_rst_n),
        .eth_rx_clk  (eth_rx_clk),
        .eth_rx_dv   (eth_rx_dv),
        .eth_rx_er   (eth_rx_er),
        .eth_rxd     (eth_rxd),
        .eth_tx_clk  (eth_tx_clk),
        .eth_tx_en   (eth_tx_en),
        .eth_txd     (eth_txd),
        .led         (led)
    );

    // Helper function: 4-bit MII IEEE 802.3 CRC-32 update
    function [31:0] crc32_nib;
        input [31:0] c_in;
        input [3:0]  nib;
        integer k;
        reg [31:0] c;
        reg fb;
        begin
            c = c_in;
            for (k = 0; k < 4; k = k + 1) begin
                fb = c[0] ^ nib[k];
                c  = {1'b0, c[31:1]} ^ (fb ? 32'hEDB88320 : 32'h0);
            end
            crc32_nib = c;
        end
    endfunction

    // Helper function: 16-bit 1's-complement checksum over buffer
    reg [7:0] tx_frame [0:255];
    reg [7:0] rx_cap   [0:255];
    integer   rx_cap_len;

    function [15:0] calc_ip_csum;
        input integer start_idx;
        input integer byte_len;
        integer idx;
        reg [31:0] sum;
        reg [16:0] f1, f2;
        begin
            sum = 0;
            for (idx = 0; idx + 1 < byte_len; idx = idx + 2)
                sum = sum + {16'd0, rx_cap[start_idx + idx], rx_cap[start_idx + idx + 1]};
            if ((byte_len % 2) == 1)
                sum = sum + {16'd0, rx_cap[start_idx + byte_len - 1], 8'h00};
            f1 = sum[15:0] + sum[31:16];
            f2 = f1[15:0] + f1[16];
            calc_ip_csum = ~f2[15:0];
        end
    endfunction

    // Task: transmit one Ethernet frame into DUT's MII RX port
    task send_mii_frame;
        input integer len;
        input         corrupt_crc;
        integer i;
        reg [31:0] crc;
        reg [31:0] fcs;
        begin
            crc = 32'hFFFFFFFF;
            @(negedge eth_rx_clk);
            eth_rx_dv = 1'b1;
            eth_rx_er = 1'b0;

            // 7 bytes Preamble (14 nibbles of 0x5)
            for (i = 0; i < 14; i = i + 1) begin
                eth_rxd = 4'h5;
                @(negedge eth_rx_clk);
            end
            // SFD 0xD5: low nibble 5, high nibble D
            eth_rxd = 4'h5; @(negedge eth_rx_clk);
            eth_rxd = 4'hD; @(negedge eth_rx_clk);

            // Payload bytes
            for (i = 0; i < len; i = i + 1) begin
                eth_rxd = tx_frame[i][3:0];
                crc     = crc32_nib(crc, tx_frame[i][3:0]);
                @(negedge eth_rx_clk);

                eth_rxd = tx_frame[i][7:4];
                crc     = crc32_nib(crc, tx_frame[i][7:4]);
                @(negedge eth_rx_clk);
            end

            // Append 4-byte FCS
            fcs = corrupt_crc ? (~crc ^ 32'h00000001) : (~crc);
            for (i = 0; i < 8; i = i + 1) begin
                eth_rxd = fcs[3:0];
                fcs     = {4'h0, fcs[31:4]};
                @(negedge eth_rx_clk);
            end

            eth_rx_dv = 1'b0;
            eth_rxd   = 4'h0;
            repeat (30) @(posedge eth_rx_clk);
        end
    endtask

    // Task: capture one Ethernet frame from DUT's MII TX port & verify Preamble + SFD + CRC
    task capture_mii_frame;
        output integer out_len;
        output         crc_ok;
        integer        timeout;
        integer        nib_cnt;
        reg            in_data;
        reg            nib_phase;
        reg [3:0]      lo_nib;
        reg [31:0]     crc;
        begin
            out_len   = 0;
            crc_ok    = 1'b0;
            in_data   = 1'b0;
            nib_phase = 1'b0;
            crc       = 32'hFFFFFFFF;
            timeout   = 0;

            // Wait for eth_tx_en rising
            while (!eth_tx_en && timeout < 2000) begin
                @(posedge eth_tx_clk);
                timeout = timeout + 1;
            end
            if (!eth_tx_en) begin
                $display("[FAIL] Timeout waiting for eth_tx_en!");
                $stop;
            end

            while (eth_tx_en) begin
                if (!in_data) begin
                    if (eth_txd == 4'hD)
                        in_data = 1'b1;
                end else begin
                    crc = crc32_nib(crc, eth_txd);
                    if (!nib_phase) begin
                        lo_nib    = eth_txd;
                        nib_phase = 1'b1;
                    end else begin
                        rx_cap[out_len] = {eth_txd, lo_nib};
                        out_len         = out_len + 1;
                        nib_phase       = 1'b0;
                    end
                end
                @(posedge eth_tx_clk);
            end

            crc_ok  = (crc == 32'hDEBB20E3) && !nib_phase;
            out_len = out_len - 4; // Strip 4-byte FCS
        end
    endtask

    integer i;
    reg crc_valid;
    reg [15:0] ip_csum, icmp_csum;

    initial begin
        // Wait for reset release
        ck_rst_n = 1'b0;
        #100;
        ck_rst_n = 1'b1;
        wait (eth_rst_n == 1'b1);
        #500;

        // ------------------------------------------------------------
        // TEST 1: ARP Request (PC 192.168.1.100 -> FPGA 192.168.1.10)
        // ------------------------------------------------------------
        $display("=== TEST 1: ARP Request -> ARP Reply ===");
        for (i = 0; i < 60; i = i + 1) tx_frame[i] = 8'h00;
        // Broadcast Dst MAC
        for (i = 0; i < 6; i = i + 1) tx_frame[i] = 8'hFF;
        // PC Src MAC: 11:22:33:44:55:66
        tx_frame[6]=8'h11; tx_frame[7]=8'h22; tx_frame[8]=8'h33;
        tx_frame[9]=8'h44; tx_frame[10]=8'h55; tx_frame[11]=8'h66;
        // EtherType ARP 0x0806
        tx_frame[12]=8'h08; tx_frame[13]=8'h06;
        // HTYPE=1, PTYPE=0x0800, HLEN=6, PLEN=4, OPER=1
        tx_frame[14]=8'h00; tx_frame[15]=8'h01;
        tx_frame[16]=8'h08; tx_frame[17]=8'h00;
        tx_frame[18]=8'h06; tx_frame[19]=8'h04;
        tx_frame[20]=8'h00; tx_frame[21]=8'h01;
        // SHA
        tx_frame[22]=8'h11; tx_frame[23]=8'h22; tx_frame[24]=8'h33;
        tx_frame[25]=8'h44; tx_frame[26]=8'h55; tx_frame[27]=8'h66;
        // SPA 192.168.1.100
        tx_frame[28]=8'd192; tx_frame[29]=8'd168; tx_frame[30]=8'd1; tx_frame[31]=8'd100;
        // THA = 0, TPA = 192.168.1.10
        tx_frame[38]=8'd192; tx_frame[39]=8'd168; tx_frame[40]=8'd1; tx_frame[41]=8'd10;

        fork
            send_mii_frame(60, 1'b0);
            capture_mii_frame(rx_cap_len, crc_valid);
        join

        if (!crc_valid || rx_cap_len != 60) begin
            $display("[FAIL] TEST 1 CRC=%b len=%0d", crc_valid, rx_cap_len);
            $stop;
        end
        if (rx_cap[0] != 8'h11 || rx_cap[6] != 8'h00 || rx_cap[7] != 8'h0A ||
            rx_cap[20] != 8'h00 || rx_cap[21] != 8'h02 ||
            rx_cap[28] != 8'd192 || rx_cap[31] != 8'd10 ||
            rx_cap[38] != 8'd192 || rx_cap[41] != 8'd100) begin
            $display("[FAIL] TEST 1 ARP fields mismatch!");
            $stop;
        end
        $display("[PASS] TEST 1: ARP Reply 60B + CRC32 OK! (MAC=00:0A:35:00:01:02, OPER=2)");

        #1000;

        // ------------------------------------------------------------
        // TEST 2: ICMP Echo Request (Windows 32B Ping -> 74B Frame)
        // ------------------------------------------------------------
        $display("=== TEST 2: ICMP Ping Request -> Echo Reply ===");
        // Dst MAC: FPGA 00:0A:35:00:01:02
        tx_frame[0]=8'h00; tx_frame[1]=8'h0A; tx_frame[2]=8'h35;
        tx_frame[3]=8'h00; tx_frame[4]=8'h01; tx_frame[5]=8'h02;
        // Src MAC: PC
        tx_frame[6]=8'h11; tx_frame[7]=8'h22; tx_frame[8]=8'h33;
        tx_frame[9]=8'h44; tx_frame[10]=8'h55; tx_frame[11]=8'h66;
        // EtherType IPv4 0x0800
        tx_frame[12]=8'h08; tx_frame[13]=8'h00;
        // IPv4 Header (20B): Total len = 60 (0x003C), Proto = 0x01
        tx_frame[14]=8'h45; tx_frame[15]=8'h00;
        tx_frame[16]=8'h00; tx_frame[17]=8'd60;
        tx_frame[18]=8'h12; tx_frame[19]=8'h34;
        tx_frame[20]=8'h00; tx_frame[21]=8'h00;
        tx_frame[22]=8'd128; tx_frame[23]=8'h01;
        tx_frame[24]=8'h00; tx_frame[25]=8'h00;
        tx_frame[26]=8'd192; tx_frame[27]=8'd168; tx_frame[28]=8'd1; tx_frame[29]=8'd100;
        tx_frame[30]=8'd192; tx_frame[31]=8'd168; tx_frame[32]=8'd1; tx_frame[33]=8'd10;
        // ICMP Echo Request (8B header + 32B payload)
        tx_frame[34]=8'h08; tx_frame[35]=8'h00; // Type=8, Code=0
        tx_frame[36]=8'h00; tx_frame[37]=8'h00;
        tx_frame[38]=8'h00; tx_frame[39]=8'h01; // ID=1
        tx_frame[40]=8'h00; tx_frame[41]=8'h05; // Seq=5
        for (i = 0; i < 32; i = i + 1)
            tx_frame[42 + i] = 8'h61 + (i % 23); // "abcdefghijklmnopqrstuvwabcdefghi"

        fork
            send_mii_frame(74, 1'b0);
            capture_mii_frame(rx_cap_len, crc_valid);
        join

        ip_csum   = calc_ip_csum(14, 20);
        icmp_csum = calc_ip_csum(34, 40);

        if (!crc_valid || rx_cap_len != 74) begin
            $display("[FAIL] TEST 2 CRC=%b len=%0d", crc_valid, rx_cap_len);
            $stop;
        end
        if (ip_csum != 16'h0000 || icmp_csum != 16'h0000) begin
            $display("[FAIL] TEST 2 Checksum invalid! ip_csum=0x%04X icmp_csum=0x%04X", ip_csum, icmp_csum);
            $stop;
        end
        if (rx_cap[34] != 8'h00 || rx_cap[40] != 8'h00 || rx_cap[41] != 8'h05 ||
            rx_cap[26] != 8'd192 || rx_cap[29] != 8'd10 ||
            rx_cap[30] != 8'd192 || rx_cap[33] != 8'd100 ||
            rx_cap[42] != 8'h61 || rx_cap[73] != (8'h61 + (31 % 23))) begin
            $display("[FAIL] TEST 2 ICMP Reply payload/header mismatch!");
            $stop;
        end
        $display("[PASS] TEST 2: ICMP Echo Reply 74B + CRC32 + IP Checksum + ICMP Checksum ALL OK!");

        // ------------------------------------------------------------
        // TEST 3: Corrupted CRC Frame must be silently dropped
        // ------------------------------------------------------------
        $display("=== TEST 3: Corrupted CRC Frame Rejection ===");
        send_mii_frame(74, 1'b1);
        #2000;
        if (eth_tx_en) begin
            $display("[FAIL] TEST 3 DUT transmitted reply to corrupted frame!");
            $stop;
        end
        $display("[PASS] TEST 3: Corrupted CRC frame cleanly dropped!");

        $display("=== ALL PURE-RTL ETHERNET ARP & ICMP TESTS PASSED! ===");
        $finish;
    end
endmodule
