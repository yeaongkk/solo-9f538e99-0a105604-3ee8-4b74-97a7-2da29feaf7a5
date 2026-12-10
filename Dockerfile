#==============================================================================
# Dockerfile — SPI 写控制器联调台
# 内含 Icaris Verilog (iverilog/vvp) 与 Yosys, Flask 后端, 全部 RTL/脚本
#==============================================================================
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PORT=8080

# 工具链: iverilog (仿真) + yosys (综合) + python3/flask
RUN apt-get update && apt-get install -y --no-install-recommends \
        iverilog \
        yosys \
        python3 \
        python3-pip \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Python 依赖
COPY web/requirements.txt /app/web/requirements.txt
RUN pip3 install --no-cache-dir --break-system-packages -r /app/web/requirements.txt

# 工程文件
COPY rtl        /app/rtl
COPY tb         /app/tb
COPY synth      /app/synth
COPY scripts    /app/scripts
COPY web        /app/web

RUN chmod +x /app/scripts/run_sim.sh /app/scripts/run_synth.sh \
    && mkdir -p /app/results

EXPOSE 8080

# 轻量健康检查: Flask 路由
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
    CMD python3 -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/api/health').status==200 else 1)"

CMD ["python3", "/app/web/app.py"]
