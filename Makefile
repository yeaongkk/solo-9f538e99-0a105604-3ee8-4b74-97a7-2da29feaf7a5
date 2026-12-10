# SPI 写控制器 — 常用目标
IVL ?= iverilog
VVP ?= vvp

.PHONY: help sim memtest synth clean web web-up web-down

help:
	@echo "make memtest  存储器模型单元测试"
	@echo "make sim      控制器规范场景仿真 (B=80)"
	@echo "make synth    Yosys 综合与锁存器/触发器统计"
	@echo "make web      本地启动 Flask 联调台"
	@echo "make web-up   Docker Compose 构建并启动"
	@echo "make web-down 停止 Compose 服务"
	@echo "make clean    清理临时产物"

memtest:
	$(IVL) -g2012 -Wall -o /tmp/sim_mem rtl/spi_mem256x8.v tb/tb_spi_mem.v
	$(VVP) /tmp/sim_mem

sim:
	bash scripts/run_sim.sh

synth:
	bash scripts/run_synth.sh

web:
	PORT=8080 python3 web/app.py

web-up:
	docker compose up --build

web-down:
	docker compose down

clean:
	rm -rf /tmp/solo-check.* /tmp/sim_* /tmp/dbg*
