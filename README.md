# Ethernet ARP & ICMP Echo (Ping) Thuần RTL Verilog trên FPGA Arty A7-35T

Đồ án học phần **Thực tập Cơ sở 2** (Đề tài số 83: *Ethernet ARP + ICMP — ping được FPGA từ PC*) — **Học viện Kỹ thuật Mật mã (KMA)**, Khoa Điện tử – Vi mạch.

Thiết kế mạch phần cứng Ethernet **100BASE-TX (MII)** bằng **100% Verilog HDL thuần RTL** — **không sử dụng bất kỳ khối IP dựng sẵn nào** (không MicroBlaze, không AXI EthernetLite IP, không Clocking Wizard IP, không FIFO IP). Hệ thống tự tạo xung tham chiếu `25 MHz` (`Pin G18`), thu/phát khung MII 4-bit, kiểm tra/sinh mã lỗi **CRC-32 IEEE 802.3**, giải mã & phản hồi **ARP (RFC 826)** và **ICMP Echo Ping (RFC 792)** kèm tính toán **Checksum 16-bit bù 1 (RFC 1071)** trực tiếp bằng phần cứng.

- **Giảng viên hướng dẫn:** ThS. Nguyễn Thanh Ngọc
- **Sinh viên thực hiện:** Hoàng Văn Trọng — Mã SV: `DT070246` — Lớp: `L02`
- **Bo mạch mục tiêu:** Digilent Arty A7-35T (`xc7a35ticsg324-1L`, tương thích chân MII với A7-100T)
- **Công cụ:** AMD/Xilinx Vivado `2022.2` (RTL Synthesis, XSIM, Hardware Manager) · Wireshark `5.0.1`

---

## 1. Kiến trúc phần cứng thuần RTL (`rtl/`)

![Kiến trúc phần cứng thuần RTL](docs/images/rtl_arch.png)

| Mô-đun / Tệp | Số dòng | Chức năng chính |
|---|---|---|
| [`rtl/arty_eth_top.v`](rtl/arty_eth_top.v) | `181` | Module đỉnh: chia xung `100 MHz → 25 MHz` ra `G18` bằng 2 FF, giữ reset PHY `eth_rst_n` (`C16`) 21 ms, xuất trạng thái ra 4 LED (`LED0` nhịp tim 1,49 Hz, `LED1` RX, `LED2` ARP, `LED3` ICMP) |
| [`rtl/mii_crc32.v`](rtl/mii_crc32.v) | `25` | Mạch tổ hợp tính **CRC-32 IEEE 802.3** (`0xEDB88320`, 4-bit/chu kỳ) dùng cho cả thu và phát |
| [`rtl/mii_rx.v`](rtl/mii_rx.v) | `139` | Bộ thu MII (`25 MHz eth_rx_clk`): tách Preamble/SFD `0xD5`, ghép nibble → byte, kiểm tra `CRC == 0xDEBB20E3`, lưu `rx_mem` (`1 RAMB18E1`) |
| [`rtl/eth_arp_icmp.v`](rtl/eth_arp_icmp.v) | `478` | FSM xử lý **ARP Request (`0x0806`)** → ARP Reply `60B` và **ICMP Ping (`0x0800 / Proto 0x01`)** → Echo Reply (`TTL=64`), tính song song **IPv4 + ICMP Checksum** |
| [`rtl/mii_tx.v`](rtl/mii_tx.v) | `189` | Bộ phát MII (`25 MHz eth_tx_clk`): đồng bộ CDC 2-FF toggle, chèn Preamble/SFD, đệm `0x00` đủ 60B, gắn `4B` FCS và giữ IFG 24 chu kỳ |
| [`constraints/arty_a7_35t_eth.xdc`](constraints/arty_a7_35t_eth.xdc) | `42` | Ràng buộc 21 chân vật lý Arty A7-35T và 3 miền xung nhịp bất đồng bộ (`100 MHz`, `eth_rx_clk`, `eth_tx_clk`) |
| [`sim/tb_eth_arp_icmp.v`](sim/tb_eth_arp_icmp.v) | `312` | Testbench tự kiểm tra: TEST 1 (ARP Reply), TEST 2 (ICMP Ping 74B + Checksum/CRC), TEST 3 (Lọc gói sai CRC) |

![Lưu đồ máy trạng thái FSM và CDC](docs/images/fsm_flow.png)

![Cấu trúc đóng gói khung Ethernet IEEE 802.3 cho ARP và ICMP](docs/images/encapsulation.png)

---

## 2. Cấu trúc thư mục dự án

```text
arty-a7-35t-ethernet-arp-icmp/
├── README.md                                            # Tài liệu mô tả dự án, kiến trúc, kết quả & hướng dẫn chạy
├── .gitignore                                           # Loại trừ file rác build Vivado/XSIM/Word
├── rtl/                                                 # 100% mã nguồn phần cứng thuần Verilog (0 IP có sẵn)
│   ├── arty_eth_top.v                                   # Module đỉnh (chia xung 25 MHz G18, reset 21 ms, LED)
│   ├── mii_crc32.v                                      # Mạch tổ hợp CRC-32 IEEE 802.3 (4-bit/chu kỳ)
│   ├── mii_rx.v                                         # Bộ thu MII + kiểm tra CRC + BRAM rx_mem
│   ├── eth_arp_icmp.v                                   # Máy trạng thái ARP/ICMP + bộ tính Checksum 16-bit bù 1
│   └── mii_tx.v                                         # Bộ phát MII + đồng bộ CDC 2-FF + sinh FCS & IFG
├── constraints/
│   └── arty_a7_35t_eth.xdc                              # Gán 21 chân vật lý & ràng buộc định thời 3 miền clock
├── sim/
│   └── tb_eth_arp_icmp.v                                # Testbench tự kiểm tra 3 kịch bản (Vivado XSIM)
├── prebuilt/
│   └── arty_eth_top.bit                                 # File bitstream dựng sẵn nạp trực tiếp lên Arty A7-35T
└── docs/
    ├── Bao_Cao_TTCS2_Ethernet_RTL_ArtyA7_35T_v2.docx    # Báo cáo hoàn chỉnh chuẩn Học viện Kỹ thuật Mật mã
    └── images/                                          # Sơ đồ kiến trúc, FSM, dạng sóng XSIM, ảnh Ping & Wireshark
```

---

## 3. Kết quả tổng hợp & định thời thực tế (`xc7a35ticsg324-1L`)

![Biểu đồ chiếm dụng tài nguyên](docs/images/util_bar.png)

| Hạng mục (`impl_1` Routed) | Giá trị đo được | Giới hạn Arty A7-35T | Tỉ lệ / Đánh giá |
|---|---|---|---|
| **Slice LUTs** | `828` (100% LUT Logic) | `20.800` | **3,98%** (rất gọn) |
| **Slice Registers (FFs)** | `793` (`0` Latch) | `41.600` | **1,91%** |
| **Block RAM Tile** | `1` (`2 × RAMB18E1`) | `50` | **2,00%** |
| **MMCM / PLL / DSP / IP Core** | `0` / `0` / `0` / `0` | — | **Thuần 100% Verilog** |
| **Timing Summary** | `WNS = +7,378 ns` · `WHS = +0,049 ns` | `TNS = 0,000 ns` (`2.308` điểm) | **Đạt 100%** |
| **Công suất (On-Chip Power)** | `0,069 W` (`Tj = 25,3 °C`) | Dynamic `0,007 W` · Static `0,062 W` | Tiêu thụ cực thấp |

---

## 4. Kiểm chứng mô phỏng & Thực nghiệm thật

### 4.1. Mô phỏng Vivado XSIM (`tb_eth_arp_icmp.v`)
Chạy hoàn tất `49.300 ns` với đồng hồ RX/TX cố tình lệch pha `7 ns`, **PASS 3/3 kịch bản**:
- `[PASS] TEST 1: ARP Reply 60B + CRC32 OK! (MAC=00:0A:35:00:01:02, OPER=2)`
- `[PASS] TEST 2: ICMP Echo Reply 74B + CRC32 + IP Checksum + ICMP Checksum ALL OK!`
- `[PASS] TEST 3: Corrupted CRC frame cleanly dropped!`

![Dạng sóng mô phỏng chi tiết trên Vivado XSIM 0–1000 ns](docs/images/xsim_vivado_color.png)

![Dạng sóng mô phỏng toàn bộ 49.300 ns trên Vivado XSIM](docs/images/xsim_wave.png)

### 4.2. Thực nghiệm `ping 192.168.1.10` và bắt gói Wireshark
- **Cấu hình mạng:** FPGA IP `192.168.1.10` (`MAC 00:0A:35:00:01:02`) ↔ PC IP tĩnh `192.168.1.100 / 24`.
- **Kết quả Ping PowerShell:** `4/4` gói thành công (`0% loss`), `Minimum = 0ms, Maximum = 0ms, Average = 0ms`, `TTL=64`.

<p align="center">
  <img src="docs/images/hardware_setup.jpg" alt="Mô hình đấu nối phần cứng thực tế Arty A7-35T" width="420" />
</p>

![Kết quả Ping trên PowerShell](docs/images/ping_result.png)

- **Dấu vết gói tin trên Wireshark (`arp || icmp`):**
  - **ARP Request → Reply (`No. 93 → 94`):** FPGA trả MAC `00:0a:35:00:01:02` sau **`266 µs`**.
  - **ICMP Echo Request → Reply (`No. 95 → 96`, `98 → 99`, `123 → 124`, `139 → 140`):** Phản hồi `ttl=64` sau **`111 – 302 µs`**.

![Kết quả bắt gói ARP và ICMP trên Wireshark](docs/images/wireshark_arp_icmp.png)

---

## 5. Hướng dẫn chạy nhanh & Đèn LED trạng thái
1. Mở Vivado `2022.2` → tạo hoặc mở dự án `xc7a35ticsg324-1L`, add toàn bộ tệp trong [`rtl/`](rtl/), [`constraints/`](constraints/) và [`sim/`](sim/) (top module: `arty_eth_top`).
2. Chạy **Run Behavioral Simulation** → `run all` để xem kiểm chứng XSIM, hoặc nạp trực tiếp file dựng sẵn [`prebuilt/arty_eth_top.bit`](prebuilt/arty_eth_top.bit) qua **Hardware Manager**.
3. Đặt IP tĩnh trên Windows là `192.168.1.100` (`255.255.255.0`), mở PowerShell chạy `ping 192.168.1.10` và quan sát 4 đèn LED trên bo Arty A7-35T:

| Đèn LED (Chân FPGA) | Trạng thái hiển thị |
|---|---|
| `LD4 / led[0]` (`H5`) | Nhấp nháy nhịp tim `~1,49 Hz` báo xung hệ thống ổn định |
| `LD5 / led[1]` (`J5`) | Sáng `~167 ms` mỗi khi thu được khung Ethernet hợp lệ (CRC-32 đúng) |
| `LD6 / led[2]` (`T9`) | Sáng `~167 ms` mỗi khi phản hồi thành công gói **ARP Reply** |
| `LD7 / led[3]` (`T10`) | Sáng `~167 ms` mỗi khi phản hồi thành công gói **ICMP Echo Reply (Ping)** |

---

## 6. Báo cáo chi tiết
- Báo cáo đầy đủ chuẩn mẫu Học viện Kỹ thuật Mật mã: [`docs/Bao_Cao_TTCS2_Ethernet_RTL_ArtyA7_35T_v2.docx`](docs/Bao_Cao_TTCS2_Ethernet_RTL_ArtyA7_35T_v2.docx)
