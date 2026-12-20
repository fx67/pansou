# syntax=docker/dockerfile:1

########## 阶段1：构建前端 ##########
# --platform=$BUILDPLATFORM 让本阶段始终在构建机的原生架构上运行（如 amd64），
# 构建 arm64 镜像时不需要 QEMU 模拟 Node，速度快且稳定
FROM --platform=$BUILDPLATFORM node:20-alpine AS frontend-builder

WORKDIR /build

# 先只复制依赖清单，充分利用 Docker 层缓存
COPY package.json package-lock.json ./
RUN npm ci

# 复制源码并构建，产物只出现在 /build/dist
COPY . .
RUN npm run build

########## 阶段2：上游后端二进制 ##########
# 直接引用上游官方镜像（多架构），后端二进制位于其 /app/pansou。
# 注：曾用 ARG + FROM 展开以便固定版本，但部分构建器（如 deplexo）
# 不展开 FROM 前的全局 ARG，故改为写死镜像名；需要固定版本时直接改这一行。
FROM ghcr.io/fish2018/pansou:latest AS pansou-backend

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
ENV CACHE_ENABLED=true
ENV CACHE_TTL=60
ENV MAX_CONCURRENCY=200
ENV MAX_PAGES=30

# 健康检查配置
ENV HEALTH_CHECK_INTERVAL=30
ENV HEALTH_CHECK_TIMEOUT=10
ENV HEALTH_CHECK_RETRIES=3

# 创建应用目录（所有构建产物与数据统一放在/app下）
WORKDIR /app

# 后端二进制：从上游官方镜像阶段复制（位于/app/pansou，见fish2018/pansou的Dockerfile）
# buildx 构建多架构时，FROM 会自动为目标平台解析对应架构的镜像
COPY --from=pansou-backend /app/pansou /app/pansou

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

# 健康检查（检查nginx和后端）
HEALTHCHECK --interval=30s --timeout=10s --start-period=40s --retries=3 \
  CMD /app/healthcheck.sh || exit 1

# 暴露端口
EXPOSE 80 443

# 设置卷挂载点（只挂载/app/data，所有数据都在这里）
VOLUME ["/app/data"]

# 设置启动命令
# 用 bash 显式执行，不依赖文件可执行位（Windows checkout 的文件可能丢失 +x）
CMD ["/bin/bash", "/app/start.sh"]
