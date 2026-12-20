#!/bin/bash
# 健康检查脚本 - 检查nginx和后端服务是否正常

# 环境变量默认值
# 注意：HEALTHCHECK 进程只继承 Dockerfile ENV / docker run -e 的变量，
# 不继承 start.sh 运行时 export 的变量
PANSOU_HOST=${PANSOU_HOST:-127.0.0.1}
PANSOU_PORT=${PANSOU_PORT:-8888}
HEALTH_CHECK_TIMEOUT=${HEALTH_CHECK_TIMEOUT:-10}

# nginx 实际监听端口：优先读取 start.sh 写入的端口文件；
# 文件存在但内容为空时同样回退（原实现 `elif [ ! -z "$NGINX_PORT" ]` 分支
# 在文件存在的场景永远走不到，空内容会直接导致 curl 打到 http://localhost:/）
NGINX_PORT_FILE=/app/data/conf/nginx_port
if [ -f "$NGINX_PORT_FILE" ]; then
    NGINX_PORT=$(tr -d '[:space:]' < "$NGINX_PORT_FILE")
fi
if [ -z "$NGINX_PORT" ]; then
    NGINX_PORT=8080
fi

# 检查nginx进程是否存在
# 不用 pgrep：nginx:alpine 未安装 procps（busybox 不提供 pgrep），
# 原 `if ! pgrep nginx` 因 command not found 恒为真 → 健康检查永远失败。
# 改读 nginx pid 文件（start.sh 生成的配置里 pid 已指向 /app/data/run/nginx.pid，
# 位于持久卷内，rootfs 只读也可用）
NGINX_PID_FILE=/app/data/run/nginx.pid
if [ ! -f "$NGINX_PID_FILE" ]; then
    echo "❌ Nginx进程不存在（无pid文件，服务尚未启动）"
    exit 1
fi
NGINX_PID=$(tr -d '[:space:]' < "$NGINX_PID_FILE")
if [ -z "$NGINX_PID" ] || ! kill -0 "$NGINX_PID" 2>/dev/null; then
    echo "❌ Nginx进程不存在"
    exit 1
fi

# 检查nginx是否响应（经由nginx反代访问后端健康端点，一条链路同时验证前后端）
if ! curl -sf --max-time ${HEALTH_CHECK_TIMEOUT} "http://localhost:${NGINX_PORT}/api/health" >/dev/null 2>&1; then
    echo "❌ Nginx无法访问健康检查端点 (port ${NGINX_PORT})"
    exit 1
fi

# 检查后端服务是否响应（直连，绕过nginx，便于区分故障位置）
if ! curl -sf --max-time ${HEALTH_CHECK_TIMEOUT} "http://${PANSOU_HOST}:${PANSOU_PORT}/api/health" >/dev/null 2>&1; then
    echo "❌ 后端服务健康检查失败"
    exit 1
fi

# 所有检查通过
exit 0
