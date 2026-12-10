#!/usr/bin/env python3
#==============================================================================
# web/app.py — SPI 写控制器联调网页后端 (Flask)
#
# 功能:
#   GET  /            联调页面
#   POST /api/run     入参 B(0..120) 与至多 64 笔写入, 运行 RTL 仿真 + 综合,
#                     返回 SPI 帧、总拍数、逐拍波形、存储终态、锁存器/触发器数
#   GET  /api/health  工具链健康检查
#
# 每次请求使用独立私有临时目录, 结束清理; 不在下载/解压目录内运行解释器。
#==============================================================================
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from flask import Flask, jsonify, render_template, request

ROOT = Path(__file__).resolve().parent.parent
SIM_SH = ROOT / "scripts" / "run_sim.sh"
SYNTH_SH = ROOT / "scripts" / "run_synth.sh"

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 1 * 1024 * 1024


def _tool_available(name: str) -> bool:
    return shutil.which(name) is not None or (
        Path.home() / "tools" / "eda" / "bin" / name
    ).exists()


@app.get("/api/health")
def health():
    return jsonify(
        iverilog=_tool_available("iverilog"),
        vvp=_tool_available("vvp"),
        yosys=_tool_available("yosys"),
    )


def _validate(payload):
    """校验 B 与写入序列, 返回 (B, entries, error)。"""
    b = int(payload.get("B", 80))
    if not (0 <= b <= 120):
        return None, None, "B 必须在 0..120 之间"
    raw = payload.get("entries", [])
    if not isinstance(raw, list) or len(raw) > 64:
        return None, None, "写入笔数必须为 0..64"
    entries = []
    seen = set()
    for idx, item in enumerate(raw):
        try:
            addr = int(item["addr"], 0) if isinstance(item["addr"], str) \
                else int(item["addr"])
            data = int(item["data"], 0) if isinstance(item["data"], str) \
                else int(item["data"])
        except (KeyError, TypeError, ValueError):
            return None, None, f"第 {idx+1} 笔地址/数据格式错误"
        if not (0 <= addr <= 255 and 0 <= data <= 255):
            return None, None, f"第 {idx+1} 笔地址/数据须为 0..255"
        entries.append((addr, data))
        seen.add(addr)
    return b, entries, None


def _read_json(path):
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)


def _parse_frames(path):
    frames = []
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if line:
                frames.append(json.loads(line))
    return frames


def _parse_wave(path, limit=4000):
    """逐拍波形: 全量解析, 超过 limit 截断并标记。"""
    rows = []
    truncated = False
    with open(path, "r", encoding="utf-8") as fh:
        header = fh.readline().strip().split(",")
        for line in fh:
            parts = line.strip().split(",")
            if len(parts) != len(header):
                continue
            rows.append(parts)
            if len(rows) >= limit:
                truncated = True
                break
    return header, rows, truncated


@app.post("/api/run")
def run():
    payload = request.get_json(silent=True) or {}
    b, entries, error = _validate(payload)
    if error:
        return jsonify({"ok": False, "error": error}), 400

    work = tempfile.mkdtemp(prefix="solo-check.")
    try:
        # 写 entry 文件 (十六进制 "addr data")
        entry_path = Path(work) / "entries.txt"
        with open(entry_path, "w", encoding="utf-8") as fh:
            for addr, data in entries:
                fh.write(f"{addr:02X} {data:02X}\n")

        # ---- 仿真 ----
        sim_proc = subprocess.run(
            ["bash", str(SIM_SH), work, str(b), str(entry_path)],
            capture_output=True, text=True, cwd=str(ROOT), timeout=120,
        )
        sim_log = sim_proc.stdout + sim_proc.stderr
        if sim_proc.returncode != 0:
            return jsonify({"ok": False,
                            "error": "RTL 仿真失败", "log": sim_log[-4000:]}), 500

        summary = _read_json(Path(work) / "summary.json")
        frames = _parse_frames(Path(work) / "frames.jsonl")
        header, wave, truncated = _parse_wave(Path(work) / "wave.csv")

        # ---- 综合 ----
        synth_proc = subprocess.run(
            ["bash", str(SYNTH_SH), work],
            capture_output=True, text=True, cwd=str(ROOT), timeout=120,
        )
        synth_log = synth_proc.stdout + synth_proc.stderr
        synth = (_read_json(Path(work) / "synth_summary.json")
                 if (Path(work) / "synth_summary.json").exists() else None)
        if synth_proc.returncode != 0:
            synth = {"error": synth_log[-2000:]}

        return jsonify({
            "ok": True,
            "B": b,
            "entries": [{"addr": a, "data": d} for a, d in entries],
            "summary": summary,
            "frames": frames,
            "wave": {"header": header, "rows": wave, "truncated": truncated},
            "synth": synth,
            "sim_log_tail": sim_log[-1500:],
        })
    except subprocess.TimeoutExpired:
        return jsonify({"ok": False, "error": "工具执行超时"}), 500
    finally:
        shutil.rmtree(work, ignore_errors=True)


@app.get("/")
def index():
    return render_template("index.html")


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
