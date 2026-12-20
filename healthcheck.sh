#!/bin/bash
# 健康检查脚本 - 检查nginx和后端服务是否正常

# 环境变量默认值
PANSOU_HOST=${PANSOU_HOST:-127.0.0.1}
PANSOU_PORT=${PANSOU_PORT:-8888}
HEALTH_CHECK_TIMEOUT=${HEALTH_CHECK_TIMEOUT:-10}

# nginx 实际监听端口：HEALTHCHECK 进程不继承 start.sh 的运行时环境，
# 优先读取 start.sh 写入的端口文件；回退顺序：环境变量 → 8080
NGINX_PORT_FILE=/app/data/conf/nginx_port
if [ -f "$NGINX_PORT_FILE" ]; then
    NGINX_PORT=$(cat "$NGINX_PORT_FILE" | tr -d '[:space:]')
elif [ ! -z "$NGINX_PORT" ]; then
    :
else
    NGINX_PORT=8080
fi

# 检查nginx是否运行
if ! pgrep nginx >/dev/null 2>&1; then
    echo "❌ Nginx进程不存在"
    exit 1
fi

# 检查nginx是否响应（nginx以非root运行，监听NGINX_PORT）
if ! curl -sf --max-time ${HEALTH_CHECK_TIMEOUT} http://localhost:${NGINX_PORT}/api/health >/dev/null 2>&1; then
    echo "❌ Nginx无法访问健康检查端点"
    exit 1
fi

# 检查后端服务是否响应
if ! curl -sf --max-time ${HEALTH_CHECK_TIMEOUT} http://${PANSOU_HOST}:${PANSOU_PORT}/api/health >/dev/null 2>&1; then
    echo "❌ 后端服务健康检查失败"
    exit 1
fi

# 所有检查通过
exit 0
