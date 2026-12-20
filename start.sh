#!/bin/bash
set -e

# 环境变量默认值
export PANSOU_PORT=${PANSOU_PORT:-8888}
export PANSOU_HOST=${PANSOU_HOST:-127.0.0.1}
export DOMAIN=${DOMAIN:-localhost}
export CACHE_PATH=${CACHE_PATH:-/app/data/cache}
export LOG_PATH=${LOG_PATH:-/app/data/logs}

# 健康检查配置
export HEALTH_CHECK_INTERVAL=${HEALTH_CHECK_INTERVAL:-30}
export HEALTH_CHECK_TIMEOUT=${HEALTH_CHECK_TIMEOUT:-10}
export HEALTH_CHECK_RETRIES=${HEALTH_CHECK_RETRIES:-3}

# nginx 监听端口：必须用非特权端口（>1024）！
# deplexo 平台容器剥离了 CAP_NET_BIND_SERVICE，即使 root 也无法绑定 80/443。
# 且平台疑似共享网络命名空间，固定端口可能被邻居占用（Address in use）。
# 若 NGINX_PORT 未显式配置，启动时从候选端口中探测第一个可用的。
export NGINX_PORT=${NGINX_PORT:-}
export NGINX_SSL_PORT=${NGINX_SSL_PORT:-8443}

# 端口探测：给定候选列表，返回第一个可绑定（未被占用）的端口
find_free_port() {
    local candidates="$1"
    local p
    for p in $candidates; do
        # 用 bash 内建 /dev/tcp 试连接：能连上=被占用，连不上=可能空闲
        if (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
            exec 3>&- 3<&-
            continue  # 被占用，试下一个
        fi
        echo "$p"
        return 0
    done
    return 1
}

if [ -z "$NGINX_PORT" ]; then
    NGINX_PORT=$(find_free_port "8080 8081 8082 9090 18080") || {
        echo "❌ 错误: 候选端口 8080 8081 8082 9090 18000 全部被占用"
        exit 1
    }
    echo "ℹ 8080 被占用，nginx 将使用端口 ${NGINX_PORT}"
fi

# （端口写入文件的操作放在下方 mkdir 之后，目录先于文件存在）

echo "========================================"
echo "正在启动PanSou服务"
echo "========================================"
echo "配置信息："
echo "- 后端地址: ${PANSOU_HOST}:${PANSOU_PORT}"
echo "- 域名: ${DOMAIN}"
echo "- 前端目录: /app/frontend/dist"
echo "- 缓存目录: ${CACHE_PATH}"
echo "- 日志目录: ${LOG_PATH}"
echo "- 健康检查间隔: ${HEALTH_CHECK_INTERVAL}秒"
echo "========================================"

# 创建必要的目录（统一在/app/data下）
# 不触碰 /etc、/var 等镜像目录，兼容只读rootfs（read_only: true）
mkdir -p /app/data/cache \
         /app/data/logs/backend \
         /app/data/logs/nginx \
         /app/data/ssl \
         /app/data/conf \
         /app/data/run

# 把实际端口写入文件：HEALTHCHECK 进程不继承本脚本的环境变量，
# healthcheck.sh 通过此文件获知 nginx 真实监听端口
echo "$NGINX_PORT" > /app/data/conf/nginx_port

# nginx 临时目录（rootfs只读时必须可写；放宽权限让 worker 进程也能写入）
mkdir -p /app/data/tmp/nginx/client_body \
         /app/data/tmp/nginx/proxy \
         /app/data/tmp/nginx/fastcgi \
         /app/data/tmp/nginx/uwsgi \
         /app/data/tmp/nginx/scgi
# 权限放宽到 0777：平台容器可能剥离 root 的 CAP_CHOWN，
# 无法 chown 给 nginx 用户，只能让所有用户都可写
chmod -R 777 /app/data/tmp /app/data/run /app/data/logs

# 平台容器虽以 root 运行但被剥离 CAP_CHOWN/CAP_SETUID/CAP_SETGID：
# - nginx(root) 默认 worker 用户是 nginx，启动时 chown(temp目录) 会失败
# - 降权运行（su-exec）因缺 SETUID/SETGID 也会失败
# 最终方案：配置里写 user root，worker uid 与目录属主(root)一致，
# nginx 源码中 st_uid != user 的 chown 分支被跳过。见生成的 nginx.conf 注释。

# 检测SSL证书是否存在
SSL_AVAILABLE=false
if [ -f "/app/data/ssl/fullchain.pem" ] && [ -f "/app/data/ssl/privkey.pem" ]; then
    SSL_AVAILABLE=true
    echo "✓ 检测到SSL证书，将启用HTTPS"
else
    echo "○ 未检测到SSL证书，将仅使用HTTP"
fi

# 动态生成完整的Nginx配置（写入/app/data/conf，不写/etc）
NGINX_CONF=/app/data/conf/nginx.conf
cat > "$NGINX_CONF" << EOF
# 由start.sh在启动时动态生成
# user root：nginx(root) 默认会把 worker 设为 nginx 用户并对 temp 目录 chown，
# 而平台剥离了 CAP_CHOWN/CAP_SETUID，chown 与降权都会失败。
# 显式声明 user root 后 worker uid=目录属主(root)，chown 分支直接跳过。
user root;
worker_processes auto;
pid /app/data/run/nginx.pid;
error_log /app/data/logs/nginx/error.log warn;

events {
    worker_connections 1024;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    # 所有可写路径都在 /app/data 下（兼容只读rootfs）
    client_body_temp_path /app/data/tmp/nginx/client_body;
    proxy_temp_path       /app/data/tmp/nginx/proxy;
    fastcgi_temp_path     /app/data/tmp/nginx/fastcgi;
    uwsgi_temp_path       /app/data/tmp/nginx/uwsgi;
    scgi_temp_path        /app/data/tmp/nginx/scgi;

    sendfile on;
    tcp_nopush on;
    keepalive_timeout 65;

    # 设置客户端最大请求体大小
    client_max_body_size 50M;

    # 压缩
    gzip on;
    gzip_buffers 32 4K;
    gzip_comp_level 9;
    gzip_min_length 100;
    gzip_types text/plain application/xml application/json application/javascript text/css text/xml application/x-javascript;
    gzip_disable "MSIE [1-6]\."; #配置禁用gzip条件，支持正则。此处表示ie6及以下不启用gzip（因为ie低版本不支持gzip）
    gzip_vary on;

    # 日志配置（统一到/app/data/logs/nginx）
    access_log /app/data/logs/nginx/access.log;
    error_log /app/data/logs/nginx/error.log warn;

# HTTP服务器
# 以非 root 运行时无法绑定 <1024 端口，监听端口通过 NGINX_PORT 控制
server {
    listen ${NGINX_PORT};
    server_name ${DOMAIN};

$(if [ "$SSL_AVAILABLE" = true ]; then
    echo "    # 如果SSL可用，重定向到HTTPS"
    echo "    return 301 https://\$host\$request_uri;"
    echo "}"
    echo ""
    echo "# HTTPS服务器"
    echo "server {"
    echo "    listen ${NGINX_SSL_PORT} ssl http2;"
    echo "    server_name ${DOMAIN};"
    echo ""
    echo "    # SSL配置"
    echo "    ssl_certificate /app/data/ssl/fullchain.pem;"
    echo "    ssl_certificate_key /app/data/ssl/privkey.pem;"
    echo "    ssl_protocols TLSv1.2 TLSv1.3;"
    echo "    ssl_prefer_server_ciphers on;"
    echo "    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384;"
    echo "    ssl_session_timeout 1d;"
    echo "    ssl_session_cache shared:SSL:10m;"
    echo "    ssl_session_tickets off;"
    echo ""
    echo "    # 安全头部"
    echo "    add_header Strict-Transport-Security \"max-age=63072000; includeSubDomains; preload\" always;"
    echo "    add_header X-Content-Type-Options nosniff;"
    echo "    add_header X-Frame-Options SAMEORIGIN;"
    echo "    add_header X-XSS-Protection \"1; mode=block\";"
else
    echo "    # HTTP配置"
fi)

    # API健康检查 - 优先级最高
    location = /api/health {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/api/health;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_connect_timeout 5s;
        proxy_read_timeout 10s;
        proxy_send_timeout 5s;
        proxy_buffering off;
    }

    # API搜索接口 - 优先级第二
    location = /api/search {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/api/search;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_connect_timeout 15s;
        proxy_read_timeout 60s;
        proxy_send_timeout 15s;
        proxy_buffering off;
    }

    # QQPD插件请求 - 代理到Go后端
    location /qqpd/ {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/qqpd/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_buffering off;
    }

    location /gying/ {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/gying/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_connect_timeout 15s;
        proxy_read_timeout 180s;
        proxy_send_timeout 30s;
        proxy_buffering off;
    }

    location /weibo/ {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/weibo/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_buffering off;
    }

    location /panlian/ {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/panlian/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_buffering off;
    }

    # 蜗牛插件请求 - 代理到Go后端
    # 缺这一块时 /woniu/xxx 会落进下面 location / 的 SPA 回退（try_files ... /index.html），
    # 返回 200 的 index.html，后端根本没收到请求，前端拿不到 302 里的 hash。
    # 登录与测试搜索要等站点在 Cloudflare 后面握手并抓详情页，超时向 gying 看齐。
    location /woniu/ {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/woniu/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_connect_timeout 15s;
        proxy_read_timeout 180s;
        proxy_send_timeout 30s;
        proxy_buffering off;
    }

    # 其他API请求 - 代理到Go后端
    location /api/ {
        proxy_pass http://${PANSOU_HOST}:${PANSOU_PORT}/api/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Referer \$http_referer;
        proxy_buffering off;
    }

    # 静态资源 - 启用缓存
    location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)$ {
        root /app/frontend/dist;
        expires 30d;
        add_header Cache-Control "public, max-age=2592000";
        add_header X-Content-Type-Options nosniff;
    }

    # 前端应用 - SPA路由支持
    location / {
        root /app/frontend/dist;
        index index.html;
        try_files \$uri \$uri/ /index.html;

        # 防止缓存HTML文件
        location ~* \.html$ {
            add_header Cache-Control "no-cache, no-store, must-revalidate";
            add_header Pragma "no-cache";
            add_header Expires "0";
        }
    }
}
}
EOF

echo "✓ Nginx配置已生成: ${NGINX_CONF}"

# 后端进程启动函数
start_backend() {
    echo "========================================"
    echo "启动PanSou后端服务..."
    echo "========================================"
    cd /app

    # 将后端日志输出到统一的日志目录
    ./pansou > /app/data/logs/backend/pansou.log 2>&1 &
    BACKEND_PID=$!

    echo "✓ 后端服务已启动 (PID: $BACKEND_PID)"
    echo "✓ 日志文件: /app/data/logs/backend/pansou.log"

    return 0
}

# 等待后端就绪（仅探测 TCP 端口是否开始监听，不等 /api/health 返回 200）
# 说明：/api/health 可能要等 68 个插件全部初始化完成才能响应，冷启动
# 会超过 30 秒；只要 gin 开始监听端口就认为后端活着，nginx 反代会处理
# 个别尚未就绪的请求
wait_backend_ready() {
    local timeout=$1
    local i
    for i in $(seq 1 $timeout); do
        # 进程已死直接失败
        if ! kill -0 $BACKEND_PID 2>/dev/null; then
            return 1
        fi
        # TCP 探测：能建立连接即认为端口在监听（不管 HTTP 返回什么）
        # curl 对已监听端口返回 0（2xx/3xx）或 22（4xx/5xx HTTP code 错误），
        # 只有连不上才是 7（连接拒绝/超时）
        local rc
        rc=$(curl -s -o /dev/null --max-time 2 \
             http://${PANSOU_HOST}:${PANSOU_PORT}/api/health 2>/dev/null; echo $?)
        if [ "$rc" != "7" ]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# 后端进程监控函数（增强版）
monitor_backend() {
    local consecutive_failures=0
    local max_consecutive_failures=$HEALTH_CHECK_RETRIES

    echo "========================================"
    echo "后端监控进程已启动"
    echo "- 检查间隔: ${HEALTH_CHECK_INTERVAL}秒"
    echo "- 超时时间: ${HEALTH_CHECK_TIMEOUT}秒"
    echo "- 最大失败次数: ${max_consecutive_failures}次"
    echo "========================================"

    while true; do
        sleep ${HEALTH_CHECK_INTERVAL}

        # 检查进程是否存在
        if ! kill -0 $BACKEND_PID 2>/dev/null; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] ⚠️  警告: 后端进程已退出，准备重启..."
            consecutive_failures=$((consecutive_failures + 1))

            # 记录最后几行日志
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] 最后的日志输出:"
            tail -n 20 /app/data/logs/backend/pansou.log

            start_backend

            # 等待端口监听（最多120秒，插件初始化冷启动可能超过30秒）
            if wait_backend_ready 120; then
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✓ 后端服务重启成功"
                consecutive_failures=0
            fi

        else
            # 进程存在，检查端口是否仍在监听（TCP层面）
            # 注意：不用 /api/health 200 判定——插件初始化期间 health 不响应，
            # 会被误判为不健康并反复重启后端；TCP 可连即视为存活
            if (exec 3<>"/dev/tcp/${PANSOU_HOST}/${PANSOU_PORT}") 2>/dev/null; then
                exec 3>&- 3<&-
                # 端口可连，健康；重置失败计数
                if [ $consecutive_failures -gt 0 ]; then
                    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✓ 后端恢复监听"
                    consecutive_failures=0
                fi
            else
                consecutive_failures=$((consecutive_failures + 1))
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] ⚠️  警告: 端口不可达 ($consecutive_failures/${max_consecutive_failures})"

                # 连续失败达到阈值才重启
                if [ $consecutive_failures -ge $max_consecutive_failures ]; then
                    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ❌ 端口连续不可达${consecutive_failures}次，强制重启后端服务..."

                    # 记录最后几行日志
                    echo "[$(date '+%Y-%m-%d %H:%M:%S')] 最后的日志输出:"
                    tail -n 20 /app/data/logs/backend/pansou.log

                    # 强制结束进程
                    kill -9 $BACKEND_PID 2>/dev/null || true
                    sleep 2

                    start_backend

                    # 等待端口监听（最多120秒，插件初始化冷启动可能超过30秒）
                    if wait_backend_ready 120; then
                        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ✓ 后端服务重启成功"
                        consecutive_failures=0
                    fi
                fi
            fi
        fi
    done
}

# 优雅关闭处理
cleanup() {
    echo ""
    echo "========================================"
    echo "接收到停止信号，正在优雅关闭服务..."
    echo "========================================"

    # 停止监控进程
    if [ ! -z "$MONITOR_PID" ]; then
        echo "✓ 停止监控进程 (PID: $MONITOR_PID)"
        kill $MONITOR_PID 2>/dev/null || true
    fi

    # 停止后端服务
    if [ ! -z "$BACKEND_PID" ]; then
        echo "✓ 停止后端服务 (PID: $BACKEND_PID)"
        kill -TERM $BACKEND_PID 2>/dev/null || true
        wait $BACKEND_PID 2>/dev/null || true
    fi

    # 停止nginx
    echo "✓ 停止Nginx服务"
    nginx -s quit -c /app/data/conf/nginx.conf 2>/dev/null || true

    echo "========================================"
    echo "所有服务已停止"
    echo "========================================"
    exit 0
}

# 注册信号处理
trap cleanup SIGTERM SIGINT SIGQUIT

# 启动后端服务
start_backend

# 等待后端服务启动（最多120秒：插件初始化冷启动可能超过30秒）
echo "等待后端服务启动..."
if wait_backend_ready 120; then
    echo "✓ 后端服务已监听端口"
else
    echo "❌ 错误: 后端服务启动失败（超时120秒）"
    echo "最后的日志输出:"
    tail -n 50 /app/data/logs/backend/pansou.log
    exit 1
fi

# 在后台启动监控进程
monitor_backend &
MONITOR_PID=$!
echo "✓ 后端监控进程已启动 (PID: $MONITOR_PID)"

# 测试nginx配置
echo "========================================"
echo "测试Nginx配置..."
nginx -t -c "$NGINX_CONF" 2>&1
echo "✓ Nginx配置测试通过"
echo "========================================"

# 启动nginx（前台运行）
# 不再 su-exec 降权：平台同时剥离了 CAP_SETGID/CAP_SETUID，降权本身会失败。
# 通过配置里的 user root 让 nginx 跳过 chown（见上方注释），master/worker 均 root。
echo "启动Nginx服务..."

# 绑定前检查 NGINX_PORT 是否被占用
# 平台疑似共享网络命名空间：占用者PID不可见（netstat 显示 "-"），
# 无法 pkill。被占时先探测占用者身份（curl 看响应），再自动降级到空闲端口。
port_is_busy() {
    (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && { exec 3>&- 3<&-; return 0; } || return 1
}

if [ -n "$NGINX_PORT" ] && port_is_busy "$NGINX_PORT"; then
    echo "⚠ 端口 ${NGINX_PORT} 已被占用（占用者PID不可见，非本容器进程），探测占用者身份："
    echo "--- HTTP 响应头 ---"
    curl -sI --max-time 3 "http://127.0.0.1:${NGINX_PORT}/" 2>&1 | head -15 || true
    echo "--- 响应内容前300字节 ---"
    curl -s --max-time 3 "http://127.0.0.1:${NGINX_PORT}/" 2>&1 | head -c 300 || true
    echo ""
    echo "--- 探测结束 ---"

    # 自动降级：从候选端口选一个空闲的，重新生成配置
    NEW_PORT=""
    for p in 18080 18081 28080 9090; do
        if ! port_is_busy "$p"; then
            NEW_PORT=$p
            break
        fi
    done
    if [ -z "$NEW_PORT" ]; then
        echo "❌ 候选降级端口也全部被占用，放弃启动"
        netstat -tlnp 2>/dev/null || true
        exit 1
    fi
    echo "⚠ nginx 改用降级端口 ${NEW_PORT}（原 ${NGINX_PORT} 被占）"
    NGINX_PORT=$NEW_PORT
    # 重新生成配置（监听端口变了）：改 listen 行（不动 ssl 那行）
    sed -i "s/^\( *listen \)[0-9]*; /\1${NGINX_PORT}; /; s/^\( *listen \)[0-9]*;$/\1${NGINX_PORT};/" "$NGINX_CONF"
    echo "$NGINX_PORT" > /app/data/conf/nginx_port
fi

exec nginx -c "$NGINX_CONF" -g "daemon off;"