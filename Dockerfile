# syntax=docker/dockerfile:1

########## 阶段1：构建前端 ##########
# --platform=$BUILDPLATFORM 让本阶段始终在构建机的原生架构上运行（如 amd64），
# 构建 arm64 镜像时不需要 QEMU 模拟 Node，速度快且稳定
FROM --platform=$BUILDPLATFORM node:20-alpine AS frontend-builder

WORKDIR /build

# 前端源码位于 web/，构建上下文为仓库根目录
# 先只复制依赖清单，充分利用 Docker 层缓存
COPY web/package.json web/package-lock.json ./
RUN npm ci

# 复制源码并构建，产物只出现在 /build/dist
COPY web/ ./
RUN npm run build

########## 阶段2：源码构建后端 ##########
# 原方案是 FROM ghcr.io/fish2018/pansou:latest 借上游镜像取二进制，
# 现改为从仓库内 api/ 源码构建：不依赖外部镜像，PORT→PANSOU_PORT 的重命名
# （见 api/config/config.go）能立即生效，且版本完全由本仓库代码决定。
# 同样用 --platform=$BUILDPLATFORM + Go 交叉编译，多架构构建无需 QEMU 模拟。
FROM --platform=$BUILDPLATFORM golang:1.25-alpine AS backend-builder

WORKDIR /src

# 禁止 go 在版本不匹配时联网下载新工具链（构建可复现；
# 若 go.mod 要求高于镜像内版本会直接报错而非静默下载）
ENV GOTOOLCHAIN=local

# 先只复制依赖清单下载模块，源码改动不会击穿模块缓存层
COPY api/go.mod api/go.sum ./
RUN go mod download && go mod verify

# 复制源码并构建
COPY api/ ./

# buildx 自动传入的目标平台（amd64/arm64…）；
# 旧版 docker 构建器不传该值时为空，go 会退回构建机原生架构（等价于本机构建）
ARG TARGETARCH
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w -extldflags '-static'" -o pansou .

########## 阶段3：运行镜像 ##########
FROM nginx:alpine

# 安装必要的运行时依赖
RUN apk add --no-cache ca-certificates tzdata curl bash

# 设置时区
ENV TZ=Asia/Shanghai

# 设置默认环境变量
ENV PANSOU_PORT=8888
ENV PANSOU_HOST=127.0.0.1

# 数据目录统一配置（所有持久化数据都在/app/data下）
ENV CACHE_PATH=/app/data/cache
ENV LOG_PATH=/app/data/logs

# 默认插件配置
ENV ENABLED_PLUGINS=dyyjpro,duoduo,feikuai,gaoqing888,gying,hdmoli,haitunsou,hunhepan,ikantv,jutoushe,kkv,libvio,lingjisp,lou1,melost,meitizy,miosou,nyaa,ouge,panlian,pansearch,qqpd,quark4k,quarksoo,quarktv,sousou,thepiratebay,ting77,wanou,weibo,xb6v,xiaokupan,xiaozhang,xiaoyu,yunso,yunsou,zlxapp,zxzj,rrbt,quarkres,diduan,huban,labi,muou,shandian,zhizhen,clxiong,cyg,jsnoteclub,duanjuw,dyyj,nsgame,cldi,clmao,susu,u3c3,5266ys,dygang,leso,btbtlb,kpkuang,aipan,sopanya,hjzhencai,pan365,buerchen,erxiaopan,woniu

# 默认Telegram频道配置
ENV CHANNELS=tgsearchers7,Aliyun_4K_Movies,yunpanx,yp123pan,yunpanxunlei,tianyifc,peccxinpd,gotopan,PanjClub,baicaoZY,MCPH02,MCPH03,bdwpzhpd,Q66Share,ucwpzy,shareAliyun,Quark_Movies,XiangxiuNBB,ucquark,xx123pan,yingshifenxiang123,zyfb123,Lsp115,taoxgzy,Channel_Shares_115,vip115hot,wp123zy,yunpan139,yunpan189,yunpanuc,yydf_hzl,leoziyuan,yoyokuakeduanju,TG654TG,QukanMovie,yeqingjie_GJG666,movielover8888_film3,Baidu_netdisk,D_wusun,FLMdongtianfudi,KaiPanshare,rjyxfx,PikPak_Share_Channel,newproductsourcing,QuarkFree,yunpanNB,kkdj001,xxzlzn,pxyunpanxunlei,jxwpzy,kuakedongman,xiangnikanj,solidsexydoll,guoman4K,zdqxm,kduanju,cilidianying,CBduanju,SharePanFilms,dzsgx,BooksRealm,douerpan,Netdisk_Movies,yunpanquark,ciliziyuanku,jzmm_123pan,wpan8,mqte5,regengguangya,regeng115,regeng123,yy80986098,pan_guangya,guangyapan_episode,guangya_hdhive,guangyapindao,quark_res,domgmingapk,dianying4k,tgbokee,ucshare,gokuapan,WFYSFX03,gimy100,gimy115iso,fcij5,xvth5,xuexiziliaobaibaoku,phzvip,jdbigdiscount,youxigs,zhoulanziyuan,seedhub_pro,jnjy_5,xxziliao,wpzyk,ruanjianfenxiang77,jpnd5,XunLeiPinDao,a123fxme,WPpindao,kuyupan,djya5,zh_vip,gdsharing,guangyaya2026,alyp_17362,baidyunpan,yunpans,rbzhwpzy,Panzi88com

# 默认性能配置
# 注：MAX_CONCURRENCY/MAX_PAGES 后端源码并不读取（实际生效的是 CONCURRENCY，
# 未设置时按 频道数+插件数+10 自动计算），保留仅作占位说明
ENV CACHE_ENABLED=true
ENV CACHE_TTL=60
ENV MAX_CONCURRENCY=200
ENV MAX_PAGES=30

# 异步插件配置（与上游 api/Dockerfile 对齐；后端代码默认即为此值，显式声明便于调优）
ENV ASYNC_PLUGIN_ENABLED=true
ENV ASYNC_RESPONSE_TIMEOUT=4
ENV ASYNC_MAX_BACKGROUND_WORKERS=20
ENV ASYNC_MAX_BACKGROUND_TASKS=100
ENV ASYNC_CACHE_TTL_HOURS=1

# 认证默认关闭（如需启用：AUTH_ENABLED=true + AUTH_USERS=user:pass + AUTH_JWT_SECRET）
ENV AUTH_ENABLED=false

# 健康检查配置
ENV HEALTH_CHECK_INTERVAL=30
ENV HEALTH_CHECK_TIMEOUT=10
ENV HEALTH_CHECK_RETRIES=3

# 创建应用目录（所有构建产物与数据统一放在/app下）
WORKDIR /app

# 后端二进制：来自阶段2的源码构建产物（/src/pansou，静态链接，无运行时依赖）
COPY --from=backend-builder /src/pansou /app/pansou

# 前端构建产物：来自阶段1，只写入/app/frontend/dist
COPY --from=frontend-builder /build/dist /app/frontend/dist/

# 复制启动脚本与健康检查脚本
# chmod -x 兜底：Git 在 Windows 上不保留可执行位，防止 exec 时 Permission denied
COPY start.sh healthcheck.sh /app/
RUN chmod 755 /app/start.sh /app/healthcheck.sh

# 创建必要的目录结构（统一在/app/data下）
RUN mkdir -p /app/data/cache \
             /app/data/logs/backend \
             /app/data/logs/nginx \
             /app/data/ssl

# 镜像元数据（构建时用 --build-arg 注入；部分构建器不展开 FROM 前的全局 ARG，
# 故声明在阶段内部。留空不影响构建）
ARG VERSION=dev
ARG BUILD_DATE=unknown
ARG VCS_REF=unknown
LABEL org.opencontainers.image.title="PanSou Web" \
      org.opencontainers.image.description="PanSou 前后端一体化镜像（nginx + Go 后端，源码构建）" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.source="https://github.com/fish2018/pansou"

# 健康检查（检查nginx和后端）
# start-period 必须覆盖最坏冷启动：start.sh 等待后端端口监听最长 120 秒
# （插件初始化），之后才拉起 nginx；此期间健康检查失败不应计入，
# 否则 autoheal 类平台会在冷启动阶段误杀容器
HEALTHCHECK --interval=30s --timeout=10s --start-period=180s --retries=3 \
  CMD /app/healthcheck.sh || exit 1

# 暴露端口
# 实际监听端口由 start.sh 的 NGINX_PORT 决定（平台剥离 CAP_NET_BIND_SERVICE，
# 无法绑定 80/443，默认从 8080 起探测）；EXPOSE 仅作元数据声明，
# 平台按端口映射规则将外部流量导向容器内实际监听端口
EXPOSE 80 443 8080 8443

# 设置卷挂载点（只挂载/app/data，所有数据都在这里）
VOLUME ["/app/data"]

# 设置启动命令
# 用 bash 显式执行，不依赖文件可执行位（Windows checkout 的文件可能丢失 +x）
CMD ["/bin/bash", "/app/start.sh"]
