//==============================================================================
// spi_writer_top.v
// 顶层联调: 写控制器 + 256x8 SPI 存储器模型, 同一时钟/复位, B 参数统一。
//==============================================================================
`timescale 1ns/1ps

module spi_writer_top #(
    parameter integer B_BUSY = 80
) (
    input  wire       clk,
    input  wire       rst_n,

    input  wire       in_valid,
    output wire       in_ready,
    input  wire [7:0] in_addr,
    input  wire [7:0] in_data,

    output wire       spi_csn,
    output wire       spi_sclk,
    output wire       spi_mosi,
    input  wire       spi_miso,

    output wire       busy_o
);

    spi_write_ctrl #(.B_BUSY(B_BUSY)) u_ctrl (
        .clk      (clk),
        .rst_n    (rst_n),
        .in_valid (in_valid),
        .in_ready (in_ready),
        .in_addr  (in_addr),
        .in_data  (in_data),
        .spi_csn  (spi_csn),
        .spi_sclk (spi_sclk),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso),
        .busy_o   (busy_o)
    );

    spi_mem256x8 #(.B_BUSY(B_BUSY)) u_mem (
        .clk      (clk),
        .rst_n    (rst_n),
        .spi_csn  (spi_csn),
        .spi_sclk (spi_sclk),
        .spi_mosi (spi_mosi),
        .spi_miso (spi_miso)
    );

endmodule
