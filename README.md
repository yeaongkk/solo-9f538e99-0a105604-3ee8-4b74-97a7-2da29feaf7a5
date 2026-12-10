# SPI 256 字节存储器写控制器（单时钟同步复位 · 可综合 Verilog）

面向每页 16 字节、上电初值 `0xFF` 的 256 字节 SPI 存储器，提供一个**单时钟域、
同步低有效复位、无锁存器**的可综合写控制器，以及 Icarus Verilog 仿真、
Yosys 综合统计和 Docker Compose 一键启动的网页联调台。

## 1. 设计要点

### 接口与缓冲
- 8 位地址 / 8 位数据走 **valid/ready 握手**，地址数据保持至握手当拍。
- 内部 **8 深环形缓冲**：`in_ready` 仅在缓冲满时拉低，故空闲态可**连收 8 笔不反压**。
- **同址后写覆盖先写**：新笔地址命中已缓冲槽位时就地更新数据，不新增表项。
- 同步复位清空全部缓冲与状态；复位电平 **CSN=1、SCLK=0**。

### SPI 时序（Mode 0，CPOL=0/CPHA=0）
- 高位先传（MSB first），**每位占 2 个系统时钟拍**（低拍放数据、高拍从机采样）。
- 帧间 **CSN 拉高至少 2 拍**。
- 指令：
  - `0x06` WREN：写使能；
  - `0x02` WRITE：`0x02 + 首址 + 1~16 数据字节`，控制器按 16 字节页边界自动拆帧，
    存储器侧同页越界**回卷到页首**；结帧清写使能并进入 **B 拍忙态**；
  - `0x05` RDSR：状态字节末位为忙标志（1 忙 / 0 闲），忙态时忽略其它指令。
- 攒批调度：连续突发尽量合并为整页帧，避免逐笔单帧各自承担 B 拍忙态。

### 资源与达标情况（Yosys 综合，仅控制器）
| 指标 | 结果 | 约束 |
| --- | --- | --- |
| 锁存器 | **0** | 无锁存器 |
| 控制器触发器位数 | **265 bit** | ≤ 320 bit |

### 规范场景（B=80，空闲起连写地址 27~36 再改 32）
- 自首笔到忙完确闲 **438 拍**（要求 ≤ 1200 拍）；
- 地址 27~36 全部落准，其中 **32 为后写的新值 0x77**；
- 地址 16~26 保持初值 **0xFF**；
- 拆为两帧：`27..31` 一帧、页边界后 `32..36` 一帧（见 `results/frames.jsonl`）。

## 2. 目录结构

```
rtl/
  spi_write_ctrl.v    # 可综合写控制器（参与综合）
  spi_mem256x8.v      # SPI 存储器行为模型（仅仿真，不参与综合）
  spi_writer_top.v    # 控制器 + 存储器顶层联调
tb/
  tb_spi_mem.v        # 存储器模型单元测试（WREN/WRITE/RDSR/回卷/忙态忽略）
  tb_spi_writer.v     # 控制器联调测试台（帧监视/逐拍波形/终态/1200 拍预算）
synth/synth_ctrl.ys   # Yosys 综合脚本（锁存器与触发器统计）
scripts/
  run_sim.sh          # 编译并运行仿真，支持指定输出目录、B、写入序列文件
  run_synth.sh        # Yosys 综合并产出统计 JSON
  synth_summary.py    # 综合结果解析
web/
  app.py              # Flask 后端（调度仿真+综合，私有临时目录隔离）
  templates/index.html# 联调页面
  requirements.txt
Dockerfile
docker-compose.yml
results/              # 规范场景与综合的权威产物（随仓库交付）
```

## 3. 本地运行

依赖：`iverilog`（含 `vvp`）、`yosys`、`python3`。

```bash
# 存储器模型单元测试
iverilog -g2012 -o /tmp/sim_mem rtl/spi_mem256x8.v tb/tb_spi_mem.v
vvp /tmp/sim_mem

# 控制器规范场景（默认 B=80，输出到自动生成的私有临时目录）
./scripts/run_sim.sh

# 指定输出目录、忙态拍数，以及自定义写入序列文件（每行 "addr data"，十六进制）
./scripts/run_sim.sh /tmp/out 80 my_entries.txt

# 综合（锁存器 / 触发器统计）
./scripts/run_synth.sh /tmp/synth-out
cat /tmp/synth-out/synth_summary.json
```

脚本默认用 `mktemp -d /tmp/solo-check.XXXXXXXX` 建立私有临时目录存放副本与
缓存，不污染工作区；自定义写入序列通过文件路径传入。

## 4. 网页联调台（Docker Compose）

```bash
docker compose up --build
# 浏览器打开 http://localhost:8080
```

页面支持：
- 设置忙态拍数 **B（0~120）**；
- 编辑**至多 64 笔**写入（地址/数据，十六进制），内置规范场景、跨页回卷、同址覆写预设；
- 经 RTL 仿真 + Yosys 综合后展示：
  - **SPI 帧**解码（WREN/WRITE/RDSR 与字节流）；
  - **总拍数**与 1200 拍预算判定；
  - **逐拍波形**（CSN/SCLK/MOSI/MISO/状态/busy/valid/ready）；
  - **存储器 256 字节终态**（已写 / 同址覆写 / 未写 0xFF 分色）；
  - **锁存器数量与触发器位数**（含 320 位预算判定）。

后端每次请求在独立私有临时目录中运行工具并在结束后清理；`/tmp` 在容器内以
tmpfs 挂载隔离。

## 5. 仿真产物说明

| 文件 | 内容 |
| --- | --- |
| `frames.jsonl` | 每个 CSN 低区间解码出的帧字节流 |
| `wave.csv` | 逐拍波形，含状态机编码与握手信号 |
| `summary.json` | B、笔数、首笔/确闲拍、总拍数、1200 判定、256 字节终态 |
| `synth_summary.json` | 锁存器数、触发器位数、预算判定 |
| `spi_write_ctrl_gate.v` | 综合后门级网表 |
