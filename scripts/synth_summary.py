#!/usr/bin/env python3
"""解析 Yosys 产物, 生成 synth_summary.json。

用法: synth_summary.py <输出目录>
读取 <输出目录>/ff_list.txt 与 latch_check.txt (每行一个对象),
统计触发器位数与锁存器数量, 校验触发器预算 (<=320) 与无锁存器。
"""
import json
import sys
from pathlib import Path


def count_nonempty(path: Path) -> int:
    if not path.exists():
        return 0
    with open(path, "r", encoding="utf-8") as fh:
        return sum(1 for line in fh if line.strip())


def main() -> int:
    if len(sys.argv) != 2:
        print("用法: synth_summary.py <输出目录>", file=sys.stderr)
        return 2
    outdir = Path(sys.argv[1])
    ff_bits = count_nonempty(outdir / "ff_list.txt")
    latch = count_nonempty(outdir / "latch_check.txt")
    summary = {
        "latch_count": latch,
        "ff_bits": ff_bits,
        "ff_budget": 320,
        "ff_within_budget": ff_bits <= 320,
        "no_latch": latch == 0,
    }
    with open(outdir / "synth_summary.json", "w", encoding="utf-8") as fh:
        json.dump(summary, fh, indent=2, ensure_ascii=False)
    print(json.dumps(summary, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
