//==============================================================================
// spi_mem256x8.v
// SPI Mode-0 EEPROM/Flash 行为模型: 256 x 8, 上电初值 0xFF, 每页 16 字节。
//
// 支持指令 (CSN 拉低后的第一个字节):
//   0x06 WREN  : 写使能锁存 WEL=1
//   0x02 WRITE : 其后 1 字节地址 + 1~16 数据字节; 同一 16 字节页内
//                地址自动回卷到页首; 结帧(CSN 拉高)后清 WEL, 进入忙态 B 拍
//   0x05 RDSR  : 随后输出状态字节, 最低位 = 忙标志 (1=忙, 0=闲)
//
// 忙态期间除 RDSR 外的指令全部忽略。
// 控制器与本模型共用 clk, sclk/csn/mosi 均在 clk 沿变化, 故本模型
// 全部逻辑在同一 clk 沿评估, 无跨时钟域竞争。仅用于仿真, 不参与综合。
//==============================================================================
`timescale 1ns/1ps

module spi_mem256x8 #(
    parameter integer B_BUSY = 80        // 结帧后忙态拍数
) (
    input  wire        clk,              // 系统时钟 (与控制器同域)
    input  wire        rst_n,            // 同步低有效复位
    input  wire        spi_csn,          // SPI 片选, 低有效
    input  wire        spi_sclk,         // SPI 时钟 (Mode 0)
    input  wire        spi_mosi,         // 主出从入
    output wire        spi_miso          // 主入从出
);

    localparam [2:0] S_CMD    = 3'd0,
                     S_ADDR   = 3'd1,
                     S_DATA   = 3'd2,
                     S_RDSTAT = 3'd3,
                     S_IGN    = 3'd4;

    reg  [7:0] mem [0:255];
    reg  [7:0] page_buf [0:15];    // 写帧页内缓冲, 结帧统一提交
    reg [15:0] write_mask;         // 本帧页内哪些偏移收到数据
    reg  [7:0] write_start;        // 写帧起始地址
    reg        wel;
    reg [10:0] busy_cnt;
    reg [2:0]  rx_state;
    reg [2:0]  bit_cnt;
    reg [7:0]  rx_sr;
    reg [7:0]  cmd_reg;
    reg [7:0]  addr_reg;
    reg [7:0]  stat_sr;
    reg        sclk_d, csn_d;
    reg        fire_busy;               // 结帧启动忙态 (单拍脉冲寄存器)

    wire       busy_now = (busy_cnt != 11'd0);
    wire       sclk_rise = spi_sclk && !sclk_d;
    wire       sclk_fall = !spi_sclk && sclk_d;
    wire       csn_rise  = spi_csn  && !csn_d;
    wire       csn_fall  = !spi_csn && csn_d;
    wire [7:0] page_base = {addr_reg[7:4], 4'h0};

    integer k;
    initial begin
        for (k = 0; k < 256; k = k + 1) mem[k] = 8'hFF;
        for (k = 0; k < 16;  k = k + 1) page_buf[k] = 8'hFF;
        wel         = 1'b0;
        busy_cnt    = 11'd0;
        write_start = 8'h00;
        write_mask  = 16'd0;
        addr_reg    = 8'h00;
        rx_state    = S_CMD;
        bit_cnt  = 3'd0;
        rx_sr    = 8'h00;
        cmd_reg  = 8'h00;
        addr_reg = 8'h00;
        stat_sr  = 8'h00;
        sclk_d   = 1'b0;
        csn_d    = 1'b1;
    end

    integer ci;
    // 结帧效果: 合法写帧把页缓冲按掩码提交, 再清 WEL 并启动忙态
    task end_of_frame;
        reg [7:0] pbase;
        begin
            if (busy_now) begin
                if (rx_state != S_RDSTAT) ;       // 忙态非 RDSR: 忽略
            end else if (cmd_reg == 8'h06) begin
                wel <= 1'b1;
            end else if ((cmd_reg == 8'h02) && (rx_state == S_DATA) && wel
                         && (write_mask != 16'd0)) begin
                pbase = {write_start[7:4], 4'h0};
                for (ci = 0; ci < 16; ci = ci + 1)
                    if (write_mask[ci]) mem[pbase + ci[3:0]] <= page_buf[ci];
                write_mask = 16'd0;
                fire_busy  <= 1'b1;                // 下拍载入忙计时
                wel        <= 1'b0;
            end else begin
                write_mask = 16'd0;
                wel        <= 1'b0;
            end
        end
    endtask

    integer bi;
    always @(posedge clk) begin
        if (!rst_n) begin
            busy_cnt   <= 11'd0;
            wel        <= 1'b0;
            rx_state   <= S_CMD;
            bit_cnt    <= 3'd0;
            rx_sr      <= 8'h00;
            stat_sr    <= 8'h00;
            fire_busy  <= 1'b0;
            write_mask <= 16'd0;
            sclk_d     <= spi_sclk;
            csn_d      <= spi_csn;
            for (bi = 0; bi < 256; bi = bi + 1) mem[bi] <= 8'hFF;
        end else begin
            sclk_d     <= spi_sclk;
            csn_d      <= spi_csn;
            fire_busy  <= 1'b0;                 // 脉冲默认拉低

            // 忙态倒计时 / 结帧启动 (结帧脉冲优先于倒计时)
            if (fire_busy) busy_cnt <= B_BUSY[10:0];
            else if (busy_cnt != 11'd0) busy_cnt <= busy_cnt - 1'b1;

            // 帧开始: 阻塞更新, 保证同拍后续 sclk 逻辑看到 S_CMD
            if (csn_fall) begin
                rx_state   = S_CMD;
                bit_cnt    = 3'd0;
                rx_sr      = 8'h00;
                write_mask = 16'd0;
                stat_sr    = {7'b0, busy_now};
            end            // 结帧 (CSN 上升沿; 与 sclk 同沿时先于下面的 sclk 逻辑评估)
            if (csn_rise) end_of_frame;

            // sclk 上升沿: 采样/移位 (CSN 已高则不采样)
            if (sclk_rise && !spi_csn) begin
                case (rx_state)
                S_CMD: begin
                    rx_sr <= {rx_sr[6:0], spi_mosi};
                    if (bit_cnt == 3'd7) begin
                        cmd_reg <= {rx_sr[6:0], spi_mosi};
                        case ({rx_sr[6:0], spi_mosi})
                            8'h06: rx_state <= S_IGN;
                            8'h05: begin
                                rx_state <= S_RDSTAT;
                                stat_sr  <= {7'b0, busy_now};
                            end
                            8'h02: rx_state <= busy_now ? S_IGN : S_ADDR;
                            default: rx_state <= S_IGN;
                        endcase
                        bit_cnt <= 3'd0;
                    end else begin
                        bit_cnt <= bit_cnt + 1'b1;
                    end
                end

                S_ADDR: begin
                    rx_sr <= {rx_sr[6:0], spi_mosi};
                    if (bit_cnt == 3'd7) begin
                        addr_reg    = {rx_sr[6:0], spi_mosi};
                        write_start = {rx_sr[6:0], spi_mosi};
                        write_mask  = 16'd0;
                        rx_state    <= S_DATA;
                        bit_cnt     <= 3'd0;
                    end else begin
                        bit_cnt <= bit_cnt + 1'b1;
                    end
                end

                S_DATA: begin
                    rx_sr <= {rx_sr[6:0], spi_mosi};
                    if (bit_cnt == 3'd7) begin
                        // 数据先入页缓冲 (按当前地址的页内偏移),
                        // 同页回卷: 页基址 + ((页内偏移+1) mod 16)。
                        // addr_reg/page_buf/write_mask 为帧内暂存,
                        // 用阻塞赋值, 保证结帧当拍读到完整且对齐的掩码。
                        page_buf[addr_reg[3:0]] = {rx_sr[6:0], spi_mosi};
                        write_mask[addr_reg[3:0]] = 1'b1;
                        addr_reg = page_base +
                                   ((addr_reg[3:0] + 4'd1) & 4'hF);
                        bit_cnt  <= 3'd0;
                    end else begin
                        bit_cnt <= bit_cnt + 1'b1;
                    end
                end

                S_RDSTAT: begin
                    // 状态字节 bit0=忙标志, MSB 先传: 指令尾沿已把
                    // {7'b0,busy} 装入 stat_sr。首个 sclk 沿后 MISO 仍
                    // 稳定输出 bit7, 之后每拍左移, 8 拍循环重装。
                    if (bit_cnt == 3'd7) begin
                        stat_sr <= {7'b0, busy_now};
                        bit_cnt <= 3'd0;
                    end else begin
                        stat_sr <= {stat_sr[6:0], 1'b0};
                        bit_cnt <= bit_cnt + 1'b1;
                    end
                end

                default: bit_cnt <= bit_cnt + 1'b1;   // S_IGN
                endcase
            end
        end
    end

    assign spi_miso = (!spi_csn && (rx_state == S_RDSTAT)) ? stat_sr[7] : 1'bz;

endmodule
