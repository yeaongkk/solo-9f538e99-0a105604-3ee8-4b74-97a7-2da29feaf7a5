//==============================================================================
// tb_spi_writer.v — 控制器 + 存储模型联调测试台
//
// 运行模式:
//   1) 默认 (无 plusarg): 规范场景 B=80, 空闲起连写地址 27..36 再改 32;
//      检查: 自首笔 1200 拍内忙完确闲; 27..36 落准 (32 为新值);
//            16..26 保 0xFF; 空闲连收 8 笔不反压; 复位电平。
//   2) +B=<n> +ENTRY_FILE=<path>: 从文件读取 "addr data" 十六进制序列,
//      最多 64 笔, 用于网页联调。
//
// 产出 (results/):
//   frames.jsonl  每个 SPI 帧 (CSN 低区间) 解码出的字节流
//   wave.csv      逐拍波形 (time,csn,sclk,mosi,miso,state,busy,valid,ready)
//   summary.json  总拍数/终态/检查结论
//==============================================================================
`timescale 1ns/1ps

module tb_spi_writer;

    localparam integer MAX_ENT = 64;
    parameter integer B_DEF = 80;       // 可由 iverilog -P 覆盖

    integer B = B_DEF;
    reg [7:0] ent_addr [0:MAX_ENT-1];
    reg [7:0] ent_data [0:MAX_ENT-1];
    integer   n_ent = 0;

    reg        clk = 1'b0;
    reg        rst_n;
    reg        in_valid;
    wire       in_ready;
    reg [7:0]  in_addr, in_data;
    wire       csn, sclk, mosi, miso;
    wire       busy;

    always #5 clk = ~clk;     // 100 MHz, 1 拍 = 10 ns

    spi_writer_top #(.B_BUSY(B_DEF)) dut (
        .clk(clk), .rst_n(rst_n),
        .in_valid(in_valid), .in_ready(in_ready),
        .in_addr(in_addr), .in_data(in_data),
        .spi_csn(csn), .spi_sclk(sclk), .spi_mosi(mosi),
        .spi_miso(miso), .busy_o(busy)
    );

    // ----------------------------------------------------------- 日志文件
    integer f_wave, f_frame, f_sum;
    integer cycle = 0;
    integer first_push_cycle = -1;
    integer idle_done_cycle   = -1;

    // ------------------------------------------------- SPI 帧监视 (sclk 边沿)
    reg [7:0] mon_sr;
    integer   mon_bit;
    integer   frame_no = 0;
    reg       in_frame;
    reg [7:0] frame_bytes [0:63];
    integer   n_fbytes;

    // CSN 下降沿: 帧开始
    always @(negedge csn) begin
        in_frame  = 1'b1;
        mon_bit   = 0;
        mon_sr    = 8'h00;
        n_fbytes  = 0;
        frame_no  = frame_no + 1;
    end

    // sclk 上升沿: 采样 MOSI, 每 8 位组成一字节
    always @(posedge sclk) begin
        if (in_frame) begin
            mon_sr = {mon_sr[6:0], mosi};
            mon_bit = mon_bit + 1;
            if (mon_bit == 8) begin
                frame_bytes[n_fbytes] = mon_sr;
                n_fbytes = n_fbytes + 1;
                mon_bit  = 0;
            end
        end
    end

    // CSN 上升沿: 帧结束, 写 frames.jsonl
    integer j;
    reg [255*8-1:0] hexline;
    always @(posedge csn) begin
        if (in_frame) begin
            in_frame = 1'b0;
            $fwrite(f_frame, "{\"frame\":%0d,\"bytes\":[", frame_no);
            for (j = 0; j < n_fbytes; j = j + 1)
                $fwrite(f_frame, "%s\"%02h\"", (j==0)?"":",", frame_bytes[j]);
            $fwrite(f_frame, "],\"nbytes\":%0d}\n", n_fbytes);
            $fflush(f_frame);
        end
    end

    // ------------------------------------------------- 逐拍波形 CSV
    `define CTRL_STATE dut.u_ctrl.state
    always @(posedge clk) begin
        cycle <= cycle + 1;
        $fwrite(f_wave,
            "%0d,%b,%b,%b,%b,%0d,%b,%b,%b\n",
            cycle, csn, sclk, mosi, miso, `CTRL_STATE, busy,
            in_valid, in_ready);
    end

    // ------------------------------------------------- 握手任务
    task do_write(input [7:0] a, input [7:0] d);
        begin
            @(posedge clk);
            in_valid <= 1'b1; in_addr <= a; in_data <= d;
            @(posedge clk);
            while (!in_ready) @(posedge clk);
            // 握手成功在当拍, 次拍撤 valid (可连续下一笔)
            in_valid <= 1'b0;
        end
    endtask

    // 连续突发: valid 保持, 仅在握手成功当拍推进到下一笔;
    // 缓冲满 (ready=0) 时原地保持当前笔, 不丢数据。
    task do_burst(input integer start_idx, input integer cnt);
        integer k;
        begin
            k = 0;
            @(posedge clk);
            in_valid <= 1'b1;
            in_addr  <= ent_addr[start_idx];
            in_data  <= ent_data[start_idx];
            if (first_push_cycle < 0) first_push_cycle = cycle;
            while (k < cnt) begin
                @(posedge clk);
                if (in_ready) begin
                    // 上一拍 (本沿前) 握手成功, 推进下一笔
                    if (first_push_cycle < 0) first_push_cycle = cycle;
                    k = k + 1;
                    if (k < cnt) begin
                        in_addr <= ent_addr[start_idx + k];
                        in_data <= ent_data[start_idx + k];
                    end
                end
                // ready=0: 保持当前 valid/addr/data, 等待缓冲腾出
            end
            @(posedge clk);
            in_valid <= 1'b0;
        end
    endtask

    integer i, k;
    integer errors = 0;
    reg [1023:0] entry_file;
    integer     ef;
    reg [7:0]   fa, fd;
    reg         web_mode = 1'b0;

    initial begin
        entry_file = 1024'd0;
        // ---------------- plusarg 解析
        if ($value$plusargs("B=%d", B)) ;
        if ($value$plusargs("ENTRY_FILE=%s", entry_file)) begin
            web_mode = 1'b1;
            ef = $fopen(entry_file, "r");
            if (ef == 0) begin
                $display("FATAL: cannot open %s", entry_file);
                $finish;
            end
            n_ent = 0;
            while (!$feof(ef) && (n_ent < MAX_ENT)) begin
                if ($fscanf(ef, "%h %h\n", fa, fd) == 2) begin
                    ent_addr[n_ent] = fa;
                    ent_data[n_ent] = fd;
                    n_ent = n_ent + 1;
                end
            end
            $fclose(ef);
        end else begin
            // 默认规范场景: 地址 27..36 (0x1B..0x24) 数据 0x10..,
            // 再改地址 32 (0x20) 为 0x77
            n_ent = 11;
            for (i = 0; i < 10; i = i + 1) begin
                ent_addr[i] = 8'd27 + i[7:0];
                ent_data[i] = 8'h10 + i[7:0];
            end
            ent_addr[10] = 8'd32;
            ent_data[10] = 8'h77;
        end

        begin : open_logs
            reg [1023:0] outdir;
            reg [1023:0] pwave, pframe, psum, pvcd;
            outdir = "results";
            if ($value$plusargs("OUTDIR=%s", outdir)) ;
            pwave  = {outdir, "/wave.csv"};
            pframe = {outdir, "/frames.jsonl"};
            psum   = {outdir, "/summary.json"};
            pvcd   = {outdir, "/tb_spi_writer.vcd"};
            f_wave  = $fopen(pwave,  "w");
            f_frame = $fopen(pframe, "w");
            f_sum   = $fopen(psum,   "w");
            $fwrite(f_wave,
                "cycle,csn,sclk,mosi,miso,state,busy,valid,ready\n");
            $dumpfile(pvcd);
            $dumpvars(0, tb_spi_writer);
        end

        // ---------------- 复位
        in_valid=0; in_addr=0; in_data=0; rst_n=0;
        repeat (5) @(posedge clk);
        if (csn !== 1'b1 || sclk !== 1'b0) begin
            $display("ERROR: reset levels csn=%b sclk=%b", csn, sclk);
            errors = errors + 1;
        end
        @(posedge clk); rst_n = 1;
        repeat (3) @(posedge clk);

        // ---------------- 空闲连收 8 笔不反压检查 (仅默认场景)
        if (!web_mode) begin
            @(posedge clk);
            for (k = 0; k < 8; k = k + 1) begin
                in_valid <= 1'b1;
                in_addr  <= 8'd27 + k[7:0];
                in_data  <= 8'h10 + k[7:0];
                @(posedge clk);
                if (in_ready !== 1'b1) begin
                    $display("ERROR: backpressure at entry %0d", k);
                    errors = errors + 1;
                end
                if (first_push_cycle < 0) first_push_cycle = cycle;
            end
            // 第 9、10 笔与改写笔紧随 (valid 不抬, 模拟连续突发)
            for (k = 8; k < 11; k = k + 1) begin
                in_valid <= 1'b1;
                in_addr  <= ent_addr[k];
                in_data  <= ent_data[k];
                @(posedge clk);
                while (!in_ready) @(posedge clk);
            end
            in_valid <= 1'b0;
        end else begin
            // 网页模式: 逐笔握手, 但每笔连续给
            do_burst(0, n_ent);
        end

        // ---------------- 等待全部批次忙完确闲 (回 IDLE 且缓冲清空)
        wait (busy === 1'b1);
        @(posedge clk);
        wait ((dut.u_ctrl.state == 3'd0) &&
              (dut.u_ctrl.count == 4'd0) && (in_valid === 1'b0));
        idle_done_cycle = cycle;
        repeat (4) @(posedge clk);

        // ---------------- 结果检查 (默认规范场景)
        errors = 0;
        if (!web_mode) begin
            // 27..36 落准, 32 = 0x77
            for (i = 27; i <= 36; i = i + 1) begin
                if (i == 32) begin
                    if (dut.u_mem.mem[i] !== 8'h77) begin
                        $display("ERROR: mem[32]=%h want 77",
                                 dut.u_mem.mem[i]); errors=errors+1; end
                end else begin
                    if (dut.u_mem.mem[i] !== (8'h10 + (i - 27))) begin
                        $display("ERROR: mem[%0d]=%h want %h", i,
                                 dut.u_mem.mem[i], 8'h10+(i-27));
                        errors=errors+1;
                    end
                end
            end
            // 16..26 保 0xFF
            for (i = 16; i <= 26; i = i + 1)
                if (dut.u_mem.mem[i] !== 8'hFF) begin
                    $display("ERROR: mem[%0d]=%h want FF", i,
                             dut.u_mem.mem[i]); errors=errors+1; end
            // 1200 拍预算 (自首笔到确闲)
            if ((idle_done_cycle - first_push_cycle) > 1200) begin
                $display("ERROR: total %0d cycles > 1200",
                         idle_done_cycle - first_push_cycle);
                errors=errors+1;
            end
            $display("first_push=%0d idle_done=%0d span=%0d",
                     first_push_cycle, idle_done_cycle,
                     idle_done_cycle - first_push_cycle);
        end

        // ---------------- summary.json
        $fwrite(f_sum, "{\n");
        $fwrite(f_sum, "  \"B\": %0d,\n", B);
        $fwrite(f_sum, "  \"n_entries\": %0d,\n", n_ent);
        $fwrite(f_sum, "  \"first_push_cycle\": %0d,\n", first_push_cycle);
        $fwrite(f_sum, "  \"idle_done_cycle\": %0d,\n", idle_done_cycle);
        $fwrite(f_sum, "  \"total_cycles\": %0d,\n",
                (idle_done_cycle - first_push_cycle));
        $fwrite(f_sum, "  \"within_1200\": %s,\n",
                ((idle_done_cycle - first_push_cycle) <= 1200) ?
                "true" : "false");
        $fwrite(f_sum, "  \"errors\": %0d,\n", errors);
        $fwrite(f_sum, "  \"mem\": [");
        for (i = 0; i < 256; i = i + 1)
            $fwrite(f_sum, "%s\"%02h\"", (i==0)?"":",", dut.u_mem.mem[i]);
        $fwrite(f_sum, "]\n}\n");

        $fclose(f_wave); $fclose(f_frame); $fclose(f_sum);

        if (!web_mode) begin
            if (errors == 0)
                $display("CONTROLLER TESTS: ALL PASS (span=%0d cycles)",
                         idle_done_cycle - first_push_cycle);
            else
                $display("CONTROLLER TESTS: %0d FAILURES", errors);
        end else begin
            $display("WEB RUN COMPLETE: %0d entries, span=%0d cycles",
                     n_ent, idle_done_cycle - first_push_cycle);
        end
        $finish;
    end

    // 看门狗
    initial begin
        #2000000;
        $display("FATAL: watchdog timeout");
        $finish;
    end

endmodule
