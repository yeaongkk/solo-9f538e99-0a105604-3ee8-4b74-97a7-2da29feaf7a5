#!/usr/bin/env bash
#==============================================================================
# scripts/run_sim.sh — 编译并运行 RTL 仿真
#
# 用法:
#   run_sim.sh [输出目录] [B] [entry_file]
#     输出目录   默认 mktemp -d /tmp/solo-check.XXXXXXXX
#     B          忙态拍数 (0..120), 默认 80
#     entry_file 可选 "addr data" 十六进制写入序列文件 (每行一笔, 最多 64)
#
# 产出 (输出目录内): wave.csv frames.jsonl summary.json *.vcd 及日志
#==============================================================================
set -euo pipefail

find_bin() {
    if command -v "$1" >/dev/null 2>&1; then command -v "$1"; return 0; fi
    if [ -x "$HOME/tools/eda/bin/$1" ]; then echo "$HOME/tools/eda/bin/$1"; return 0; fi
    echo "错误: 找不到 $1 (请安装 iverilog)" >&2; exit 1
}
IVL=$(find_bin iverilog); VVP=$(find_bin vvp)

OUTDIR="${1:-$(mktemp -d /tmp/solo-check.XXXXXXXX)}"
B="${2:-80}"
ENTRY="${3:-}"
mkdir -p "$OUTDIR"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIMBIN="$OUTDIR/sim_top.vvp"

# -P 覆盖测试台 B_DEF, 使 DUT 的 B_BUSY 与 plusarg 报告值一致
"$IVL" -g2012 -Wall -P tb_spi_writer.B_DEF="$B" \
    -o "$SIMBIN" \
    "$ROOT/rtl/spi_write_ctrl.v" \
    "$ROOT/rtl/spi_mem256x8.v" \
    "$ROOT/rtl/spi_writer_top.v" \
    "$ROOT/tb/tb_spi_writer.v" 2> "$OUTDIR/build.log" || {
        cat "$OUTDIR/build.log" >&2; exit 1; }

PLUSARGS=("+B=$B" "+OUTDIR=$OUTDIR")
[ -n "$ENTRY" ] && PLUSARGS+=("+ENTRY_FILE=$ENTRY")

set +e
"$VVP" "$SIMBIN" "${PLUSARGS[@]}" 2>&1 | tee "$OUTDIR/sim.log"
RC=${PIPESTATUS[0]}
set -e

echo "输出目录: $OUTDIR"
exit $RC
