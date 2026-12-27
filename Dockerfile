FROM python:3.12-slim

# 可选：换 pip 源。国内/慢网络下加 --build-arg PIP_INDEX_URL=https://pypi.tuna.tsinghua.edu.cn/simple
# 能从几十 kB/s 提到 MB/s 级（oci 包 38MB）。Northflank 上用默认值即可。
ARG PIP_INDEX_URL=https://pypi.org/simple
RUN pip install --no-cache-dir -i "$PIP_INDEX_URL" oci-cli

WORKDIR /app
COPY oci-arm-catcher.sh grab-loop.sh ./
RUN chmod +x /app/oci-arm-catcher.sh /app/grab-loop.sh

# 不需要端口：纯出站轮询。Northflank 建 service 时不要配 domain。
ENTRYPOINT ["/app/grab-loop.sh"]
