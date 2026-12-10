//==============================================================================
// tb_spi_mem.v — spi_mem256x8 行为模型单元测试
// 覆盖: WREN/WRITE/RDSR、页内回卷、忙态忽略他令、初值 0xFF
//==============================================================================
`timescale 1ns/1ps

module tb_spi_mem;

    localparam integer B = 400;

    reg        clk = 1'b0;
    reg        rst_n;
    reg        csn, sclk, mosi;
    wire       miso;

    always #5 clk = ~clk;     // 100MHz

    spi_mem256x8 #(.B_BUSY(B)) dut (
        .clk(clk), .rst_n(rst_n),
        .spi_csn(csn), .spi_sclk(sclk), .spi_mosi(mosi), .spi_miso(miso)
    );

    integer errors = 0;
    integer n;

    // 每位 2 个系统时钟拍 (与控制器一致): 低拍放数据, 高拍采样
    task send_byte(input [7:0] d);
        integer b;
        begin
            for (b = 7; b >= 0; b = b - 1) begin
                @(posedge clk);
                #1 sclk = 1'b0; mosi = d[b];
                @(posedge clk);
                #1 sclk = 1'b1;
            end
            @(posedge clk); #1 sclk = 1'b0;
        end
    endtask

    task read_byte(output [7:0] d);
        integer b;
        reg bitv;
        begin
            d = 8'h00;
            for (b = 7; b >= 0; b = b - 1) begin
                @(posedge clk); #1 sclk = 1'b0;   // 低半拍: MISO 已稳定
                #3 bitv = miso;                   // 低电平中部采样
                d[b] = bitv;
                @(posedge clk); #1 sclk = 1'b1;   // 上升沿: 模型推进
            end
            @(posedge clk); #1 sclk = 1'b0;
        end
    endtask

    task cs_frame_start; begin #1 csn = 1'b0; end endtask
    task cs_frame_end;   begin #1 csn = 1'b1;
                                 repeat (2) @(posedge clk); end endtask
    task wait_idle; begin
        @(posedge clk);
        while (dut.busy_cnt != 11'd0) @(posedge clk);
        repeat (2) @(posedge clk);
    end endtask

    reg [7:0] stat;

    initial begin
        $dumpfile("results/tb_spi_mem.vcd");
        $dumpvars(0, tb_spi_mem);

        csn=1; sclk=0; mosi=1; rst_n=0;
        repeat (4) @(posedge clk);
        rst_n=1;
        repeat (2) @(posedge clk);

        // 1) 初值检查
        for (n = 0; n < 256; n = n+1)
            if (dut.mem[n] !== 8'hFF) begin
                $display("ERROR: mem[%0d] init=%h", n, dut.mem[n]);
                errors=errors+1;
            end
        $display("[1] power-up 0xFF: %s", (errors==0)?"PASS":"FAIL");

        // 2) 无 WREN 直接 WRITE 应被忽略 (WEL=0)
        cs_frame_start;
        send_byte(8'h02); send_byte(8'h10); send_byte(8'hA5);
        cs_frame_end;
        if (dut.mem[16] !== 8'hFF) begin
            $display("ERROR: write without WREN not ignored"); errors=errors+1;
        end
        $display("[2] write without WREN ignored: %s",
                 (dut.mem[16]===8'hFF)?"PASS":"FAIL");

        // 3) WREN + WRITE 单字节
        cs_frame_start; send_byte(8'h06); cs_frame_end;
        if (dut.wel !== 1'b1) begin
            $display("ERROR: WEL not set"); errors=errors+1; end
        cs_frame_start; send_byte(8'h02); send_byte(8'h10);
        send_byte(8'hA5); cs_frame_end;
        if (dut.mem[16] !== 8'hA5) begin
            $display("ERROR: mem[16]=%h", dut.mem[16]); errors=errors+1; end
        if (dut.wel !== 1'b0) begin
            $display("ERROR: WEL not cleared after frame"); errors=errors+1; end
        $display("[3] WREN+WRITE single byte: %s",
                 (dut.mem[16]===8'hA5)?"PASS":"FAIL");

        // 4) 忙态 RDSR 低位=1, 忙时他令被忽略
        wait_idle;
        cs_frame_start; send_byte(8'h06); cs_frame_end;
        cs_frame_start; send_byte(8'h02); send_byte(8'h11);
        send_byte(8'h5A); cs_frame_end;     // 启动 B 拍忙态
        cs_frame_start; send_byte(8'h05); read_byte(stat); cs_frame_end;
        if (stat[0] !== 1'b1) begin
            $display("ERROR: busy status=%b", stat); errors=errors+1; end
        // 忙态发 WREN 应被忽略
        cs_frame_start; send_byte(8'h06); cs_frame_end;
        // 忙态发 WRITE 应被忽略
        cs_frame_start; send_byte(8'h02); send_byte(8'h12);
        send_byte(8'h3C); cs_frame_end;
        // 等忙完
        wait (dut.busy_cnt == 11'd0);
        repeat (2) @(posedge clk);
        cs_frame_start; send_byte(8'h05); read_byte(stat); cs_frame_end;
        if (stat[0] !== 1'b0) begin
            $display("ERROR: idle status=%b", stat); errors=errors+1; end
        if (dut.mem[17] !== 8'h5A) begin
            $display("ERROR: mem[17]=%h", dut.mem[17]); errors=errors+1; end
        if (dut.mem[18] !== 8'hFF) begin
            $display("ERROR: busy write not ignored mem[18]=%h",
                     dut.mem[18]); errors=errors+1; end
        $display("[4] RDSR busy/idle + ignore during busy: %s",
                 ((stat[0]==1'b0)&&(dut.mem[18]===8'hFF))?"PASS":"FAIL");

        // 5) 页内回卷: 自 0x1E 写 4 字节 -> 1E,1F,10,11 (页 0x10 回卷)
        wait_idle;
        cs_frame_start; send_byte(8'h06); cs_frame_end;
        cs_frame_start;
        send_byte(8'h02); send_byte(8'h1E);
        send_byte(8'hE1); send_byte(8'hE2);
        send_byte(8'hE3); send_byte(8'hE4);
        cs_frame_end;
        wait (dut.busy_cnt == 11'd0);
        if (dut.mem[30]!==8'hE1 || dut.mem[31]!==8'hE2 ||
            dut.mem[16]!==8'hE3 || dut.mem[17]!==8'hE4) begin
            $display("ERROR: wrap mem 1E=%h 1F=%h 10=%h 11=%h",
                     dut.mem[30], dut.mem[31], dut.mem[16], dut.mem[17]);
            errors=errors+1;
        end
        $display("[5] page wrap to page head: %s",
                 ((dut.mem[30]===8'hE1)&&(dut.mem[16]===8'hE3))?"PASS":"FAIL");

        // 6) 16 字节整页写
        wait_idle;
        cs_frame_start; send_byte(8'h06); cs_frame_end;
        cs_frame_start;
        send_byte(8'h02); send_byte(8'h00);
        for (n=0;n<16;n=n+1) send_byte(n[7:0]);
        cs_frame_end;
        wait (dut.busy_cnt == 11'd0);
        begin : blk6
            integer m;
            for (m=0;m<16;m=m+1)
                if (dut.mem[m] !== m[7:0]) begin
                    $display("ERROR: page mem[%0d]=%h", m, dut.mem[m]);
                    errors=errors+1;
                end
        end
        $display("[6] full 16-byte page write: PASS (checked above)");

        if (errors == 0) $display("SPI MEM TESTS: ALL PASS");
        else             $display("SPI MEM TESTS: %0d FAILURES", errors);
        $finish;
    end
endmodule
