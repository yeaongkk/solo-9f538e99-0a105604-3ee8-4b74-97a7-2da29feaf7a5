#!/usr/bin/env bash
#==============================================================================
# scripts/run_synth.sh — Yosys 综合控制器, 检查锁存器并统计触发器位数
#
# 用法: run_synth.sh [输出目录]
# 产出: synth_stat.txt latch_check.txt ff_list.txt spi_write_ctrl_gate.v
#       synth_summary.json (解析后的锁存器数/触发器位数/是否 <=320)
#==============================================================================
set -euo pipefail

if command -v yosys >/dev/null 2>&1; then YOSYS=yosys;
elif [ -x "$HOME/tools/eda/bin/yosys" ]; then YOSYS="$HOME/tools/eda/bin/yosys";
else echo "错误: 找不到 yosys" >&2; exit 1; fi

OUTDIR="${1:-$(mktemp -d /tmp/solo-check.XXXXXXXX)}"
mkdir -p "$OUTDIR"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 用绝对结果目录跑 yosys (脚本内 tee 写 OUTDIR)
sed "s#results/#$OUTDIR/#g" "$ROOT/synth/synth_ctrl.ys" > "$OUTDIR/synth.ys"
( cd "$ROOT" && "$YOSYS" -q "$OUTDIR/synth.ys" ) 2>&1 | tee "$OUTDIR/yosys.log"

# ---- 解析触发器位数与锁存器数 (select -list 每行一个对象) ----
PYBIN=$(command -v python3 || echo python3)
"$PYBIN" "$ROOT/scripts/synth_summary.py" "$OUTDIR"

echo "输出目录: $OUTDIR"
