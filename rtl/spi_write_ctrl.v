//==============================================================================
// spi_write_ctrl.v
// 256 字节 SPI 存储器 (每页 16 字节) 写控制器, 单时钟域, 同步复位 (低有效)。
//
// 输入接口 (8 位地址/数据, valid/ready 握手):
//   - in_valid/in_ready 握手成功时一笔写入被接收, 地址数据保持至握手当拍;
//   - 内部 8 深缓冲: 空闲态可连续接收 8 笔而不反压 (in_ready 仅缓冲满才拉低);
//   - 同地址后写覆盖先写 (缓冲槽命中即就地更新, 不新增表项)。
//
// SPI 时序 (Mode 0, CPOL=0/CPHA=0, 高位先传, 每位 2 个系统时钟拍):
//   - WREN 帧 : 0x06, 帧间 CSN 拉高至少 2 拍;
//   - WRITE 帧: 0x02 + 首址 + 1~16 字节, 跨页请求按页边界拆帧,
//               存储器侧同页越界自动回卷页首;
//   - 结帧清写使能, 控制器进入忙态 B 拍 (与存储器忙计时对齐);
//   - RDSR(0x05) 语义由软件/调试侧使用, 忙态时控制器不受理新的帧调度。
//
// 复位: 同步清空缓冲与全部状态; CSN=1, SCLK=0。
// 综合: 无锁存器, 控制器全部触发器不超过 320 位 (见 synth 报告)。
//==============================================================================
`timescale 1ns/1ps

module spi_write_ctrl #(
    parameter integer B_BUSY = 80          // 忙态拍数 (0..120)
) (
    input  wire       clk,
    input  wire       rst_n,               // 同步低有效复位

    // 写请求握手接口
    input  wire       in_valid,
    output wire       in_ready,
    input  wire [7:0] in_addr,
    input  wire [7:0] in_data,

    // SPI 物理引脚
    output reg        spi_csn,
    output reg        spi_sclk,
    output reg        spi_mosi,
    input  wire       spi_miso,            // 预留 (RDSR 调试)

    // 状态
    output wire       busy_o               // 1=正在发帧/忙等待
);

    localparam integer DEPTH = 8;          // 缓冲深度
    localparam [3:0]   DEPTH_V = 4'd8;     // 向量形式, 便于比较

    // ---------------------------------------------------------------- FSM
    localparam [2:0] S_IDLE  = 3'd0,
                     S_WREN  = 3'd1,
                     S_GAP1  = 3'd2,
                     S_WRITE = 3'd3,
                     S_GAP2  = 3'd4,
                     S_BUSY  = 3'd5,
                     S_DONE  = 3'd6,
                     S_WDONE = 3'd7;

    reg [2:0]  state;

    // ----------------------------------------------------- 写请求缓冲 (8 深)
    reg [7:0]  buf_addr [0:DEPTH-1];
    reg [7:0]  buf_data [0:DEPTH-1];
    reg [DEPTH-1:0] buf_v;                 // 各槽有效位
    reg [2:0]  head;                       // 最旧表项下标
    reg [3:0]  count;                      // 当前表项数 (0..8)

    wire       buf_full  = (count == DEPTH_V);
    assign     in_ready  = ~buf_full;      // 满才反压, 空闲可连收 8 笔

    // 同址命中判定 (组合, 仅在接收当拍使用)
    reg  [2:0] hit_idx;
    reg        hit;
    integer    h;
    always @(*) begin
        hit     = 1'b0;
        hit_idx = 3'd0;
        for (h = 0; h < DEPTH; h = h + 1) begin
            if (buf_v[h] && (buf_addr[h] == in_addr)) begin
                hit     = 1'b1;
                hit_idx = h[2:0];
            end
        end
    end

    wire       push      = in_valid & in_ready;
    // 环形缓冲: 新笔写入槽 (head + count) mod 8
    wire [2:0] push_slot = hit ? hit_idx : (head + count[2:0]);

    // ----------------------------------------------------- 本批帧规划寄存器
    reg [7:0]  plan_base;                  // 帧首址
    reg [7:0]  plan_d    [0:DEPTH-1];      // 帧载荷 (最多 8 笔)
    reg [3:0]  plan_len;                   // 帧字节数 1..8

    // ----------------------------------------------------- SPI 位引擎
    reg [7:0]  tx_sr;                      // 发送移位寄存器
    reg [6:0]  bit_cnt;                    // 帧内已发位数 (最大 80)
    reg [3:0]  byte_cnt;                   // 全局字节号: 0 指令 1 地址 2.. 数据
    reg [1:0]  bit_phase;                  // 每位 2 拍: 0 低 1 高
    reg [7:0]  gap_cnt;                    // 帧间高 CSN 计数
    reg [7:0]  busy_timer;

    // 连续同页表项长度 (组合): 自 head 起地址连续且不跨 16 字节页
    reg [3:0] run_len;
    integer    r;
    reg [7:0]  expect_addr;
    always @(*) begin
        run_len     = 4'd0;
        expect_addr = buf_addr[head];
        for (r = 0; r < DEPTH; r = r + 1) begin
            if ((r[3:0] < count) && buf_v[head + r[2:0]] &&
                (buf_addr[head + r[2:0]] == expect_addr) &&
                (buf_addr[head + r[2:0]][7:4] == buf_addr[head][7:4])) begin
                run_len     = r[3:0] + 1'b1;
                expect_addr = expect_addr + 1'b1;
            end
        end
    end

    // WRITE 帧总位数: 指令 8 + 地址 8 + plan_len 数据字节 (最大 80)
    wire [6:0] frame_bits = 7'd16 + plan_len * 7'd8;

    integer    i;

    always @(posedge clk) begin
        if (!rst_n) begin
            // ---- 同步复位: 缓冲清空, CSN 高, 时钟低 ----
            state      <= S_IDLE;
            buf_v      <= {DEPTH{1'b0}};
            head       <= 3'd0;
            count      <= 4'd0;
            spi_csn    <= 1'b1;
            spi_sclk   <= 1'b0;
            spi_mosi   <= 1'b1;
            tx_sr      <= 8'hFF;
            bit_cnt    <= 7'd0;
            byte_cnt   <= 4'd0;
            bit_phase  <= 2'd0;
            gap_cnt    <= 8'd0;
            busy_timer <= 8'd0;
            plan_base  <= 8'h00;
            plan_len   <= 4'd0;
            for (i = 0; i < DEPTH; i = i + 1) begin
                buf_addr[i] <= 8'h00;
                buf_data[i] <= 8'h00;
                plan_d[i]   <= 8'h00;
            end
        end else begin
            // --------------------------------------------- 缓冲接收 (任何态)
            if (push) begin
                buf_addr[push_slot] <= in_addr;
                buf_data[push_slot] <= in_data;
                buf_v[push_slot]    <= 1'b1;
                if (!hit) count <= count + 1'b1;   // 命中仅覆盖, 不增项
            end

            case (state)
            // ================================================== S_IDLE
            S_IDLE: begin
                spi_csn   <= 1'b1;
                spi_sclk  <= 1'b0;
                bit_phase <= 2'd0;
                bit_cnt   <= 7'd0;
                byte_cnt  <= 4'd0;
                // 攒批调度: 缓冲非空且 (突发间隙 valid 拉低, 或缓冲已满)
                // 才启动 WREN 帧, 使连续突发尽量合并为整页帧, 避免逐笔
                // 单帧各自承担 B 拍忙态。
                if ((count != 4'd0) && (!in_valid || buf_full)) begin
                    // 快照本批: 连续同页的 run_len 项 (环形下标取 mod 8)
                    plan_base <= buf_addr[head];
                    plan_len  <= run_len;
                    for (i = 0; i < DEPTH; i = i + 1)
                        if (i < run_len)
                            plan_d[i] <= buf_data[head + i[2:0]];
                    // 从缓冲摘除这批表项
                    for (i = 0; i < DEPTH; i = i + 1)
                        if (i < run_len) buf_v[head + i[2:0]] <= 1'b0;
                    head  <= head + run_len;       // 3 位 head 自动 mod 8
                    count <= count - run_len;

                    tx_sr    <= 8'h06;          // WREN 指令
                    spi_csn  <= 1'b0;
                    spi_mosi <= 1'b0;
                    state    <= S_WREN;
                end
            end

            // ================================================== S_WREN
            S_WREN: begin
                case (bit_phase)
                2'd0: begin
                    spi_sclk  <= 1'b0;
                    spi_mosi  <= tx_sr[7];      // 模式0: 低拍放数据
                    bit_phase <= 2'd1;
                end
                default: begin
                    spi_sclk  <= 1'b1;          // 本拍 sclk 高 (含末位)
                    tx_sr     <= {tx_sr[6:0], 1'b1};
                    bit_cnt   <= bit_cnt + 1'b1;
                    bit_phase <= 2'd0;
                    if (bit_cnt == 5'd7)        // 8 位发完, 下拍结帧
                        state <= S_WDONE;
                end
                endcase
            end

            // ================================================== S_WDONE
            // WREN 末位后补一低拍再拉高 CSN (不启动忙计时)
            S_WDONE: begin
                spi_sclk <= 1'b0;
                spi_csn  <= 1'b1;
                gap_cnt  <= 8'd0;
                state    <= S_GAP1;
            end

            // ================================================== S_GAP1
            // 帧间 CSN 保持高至少 2 拍
            S_GAP1: begin
                spi_sclk <= 1'b0;
                gap_cnt  <= gap_cnt + 1'b1;
                if (gap_cnt == 8'd1) begin      // 已满足 2 拍
                    spi_csn  <= 1'b0;
                    tx_sr    <= 8'h02;          // WRITE 指令
                    bit_cnt  <= 7'd0;
                    byte_cnt <= 4'd0;
                    state    <= S_WRITE;
                end
            end

            // ================================================== S_WRITE
            S_WRITE: begin
                case (bit_phase)
                2'd0: begin
                    spi_sclk  <= 1'b0;
                    // 字节边界低拍: 依全局字节号装载当前字节
                    if (bit_cnt[2:0] == 3'd0) begin
                        if (byte_cnt == 4'd0)
                            tx_sr <= 8'h02;                    // 指令
                        else if (byte_cnt == 4'd1)
                            tx_sr <= plan_base;                // 首址
                        else
                            tx_sr <= plan_d[byte_cnt - 4'd2]; // 数据
                    end
                    // 低拍驱动 MOSI (模式 0, 上升沿被采样)
                    if (bit_cnt[2:0] == 3'd0) begin
                        if (byte_cnt == 4'd0)
                            spi_mosi <= 1'b0;                  // 0x02 MSB=0
                        else if (byte_cnt == 4'd1)
                            spi_mosi <= plan_base[7];
                        else
                            spi_mosi <= plan_d[byte_cnt - 4'd2][7];
                    end else begin
                        spi_mosi <= tx_sr[7];
                    end
                    bit_phase <= 2'd1;
                end
                default: begin
                    spi_sclk <= 1'b1;               // 本拍 sclk 高 (含末位)
                    tx_sr    <= {tx_sr[6:0], 1'b1};
                    bit_cnt  <= bit_cnt + 1'b1;
                    if (bit_cnt[2:0] == 3'd7)
                        byte_cnt <= byte_cnt + 1'b1;
                    bit_phase <= 2'd0;
                    if (bit_cnt == frame_bits - 1'b1) begin
                        // 末位上升沿本拍已发; 下一拍进 S_DONE 再拉低
                        // sclk 并结帧, 保证从机采到完整末位。
                        state <= S_DONE;
                    end
                end
                endcase
            end

            // ================================================== S_DONE
            // 末位后补一低拍再拉高 CSN, 启动忙计时
            S_DONE: begin
                spi_sclk   <= 1'b0;
                spi_csn    <= 1'b1;
                gap_cnt    <= 8'd0;
                busy_timer <= (B_BUSY == 0) ? 8'd0 :
                              B_BUSY[7:0] - 1'b1;
                state      <= S_GAP2;
            end

            // ================================================== S_GAP2
            // 结帧高 CSN 至少 2 拍; 忙计时已在结帧当拍启动
            S_GAP2: begin
                spi_sclk <= 1'b0;
                gap_cnt  <= gap_cnt + 1'b1;
                if (gap_cnt == 8'd1) begin
                    state <= (busy_timer == 8'd0) ? S_IDLE : S_BUSY;
                end
            end

            // ================================================== S_BUSY
            S_BUSY: begin
                spi_sclk <= 1'b0;
                spi_csn  <= 1'b1;
                if (busy_timer != 8'd0)
                    busy_timer <= busy_timer - 1'b1;
                else
                    state <= S_IDLE;             // 忙完确闲
            end

            default: state <= S_IDLE;
            endcase
        end
    end

    assign busy_o = (state != S_IDLE);

endmodule
