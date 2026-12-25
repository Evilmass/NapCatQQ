# NapCatQQ Docker 构建与部署指南

本文档介绍如何直接从本仓库源码构建 NapCatQQ（`NapCat.Shell`）Docker 镜像，并通过 Docker Compose 或 Docker CLI 运行与维护容器。

## 架构说明

本仓库根目录提供的 [`Dockerfile`](../Dockerfile) 采用三阶段构建（Multi-stage Build），支持 **`linux/amd64`** 与 **`linux/arm64`** 双架构：

1. **Builder 阶段（`node:20-bookworm-slim`）**：使用 `pnpm@9` 安装工作区依赖，构建 `napcat-webui-frontend` 与 `napcat-shell`，清理开发依赖与非 Linux 二进制产物。
2. **LinuxQQ 阶段（`debian:bookworm-slim`）**：根据构建架构优先下载配置或默认的 LinuxQQ AppImage（对 `qqdl.gtimg.cn` 链接会在构建时通过腾讯官方 `UrlSign/GetSign` 接口动态签名，避免新版 `QQNTV2` 下载链接返回 HTTP 403；若指定链接失效返回 404/403 或校验失败，则自动回退到腾讯官网 `https://im.qq.com/index/#/linux` 的官方配置解析最新正式版并重试），无 FUSE 解压至 `/opt/QQ` 并注入 `loadNapCat.js` 启动入口。该阶段与 NapCat 源码解耦，修改 NapCat 代码重建镜像时可直接复用缓存。
3. **Runtime 阶段（`debian:bookworm-slim`）**：仅包含 LinuxQQ / Electron 运行依赖、`xvfb`、`ffmpeg`、中文字体、`tini` 与 `gosu`，默认以非 root 用户（UID/GID `1000:1000`）运行，并内置 WebUI 健康检查。

> **FFmpeg 说明**：镜像默认使用 NapCat 内置的 Linux Native FFmpeg Addon，同时也预装了系统 `ffmpeg` / `ffprobe`。如需强制切换为命令行 FFmpeg，可通过环境变量 `FFMPEG_PATH=/usr/bin/ffmpeg`、`FFPROBE_PATH=/usr/bin/ffprobe` 指定。

---

## 环境要求

- Docker `>= 20.10`（推荐启用 BuildKit，Docker `>= 23.0` 默认开启）
- Docker Compose `v2`（`docker compose` 子命令）
- 建议宿主机至少预留 2GB 可用内存与 3GB 磁盘空间（首次构建需下载 Node 依赖与 LinuxQQ）

---

## 快速开始（Docker Compose）

### 1. 准备环境变量文件

在仓库根目录复制示例配置：

```bash
cp .env.example .env
```

按需编辑 `.env`（常用项示例）：

```dotenv
# 建议与宿主机当前用户 UID/GID 一致（Linux 下可通过 `id -u` / `id -g` 查看）
NAPCAT_UID=1000
NAPCAT_GID=1000

# 自定义 WebUI 登录密钥（留空则首次启动自动生成随机密钥并在日志中打印）
NAPCAT_WEBUI_SECRET_KEY=your_strong_secret_key

# 宿主机端口映射
ONEBOT_HTTP_PORT=3000
ONEBOT_WS_PORT=3001
WEBUI_PORT=6099
```

### 2. 构建并启动容器

```bash
docker compose up -d --build
```

### 3. 查看日志并登录 QQ

查看实时启动日志（获取 WebUI 访问地址、Token 或终端二维码）：

```bash
docker compose logs -f napcat
```

首次启动后，在浏览器访问：

```text
http://<宿主机IP>:6099/webui
```

使用日志中输出的 Token（或 `.env` 中设置的 `NAPCAT_WEBUI_SECRET_KEY`）登录 WebUI，完成 QQ 扫码登录并配置 OneBot 网络连接。

> 完成首次扫码登录后，可将对应 QQ 号写入 `.env` 中的 `NAPCAT_QUICK_ACCOUNT`，后续容器重启将自动尝试快速登录。

---

## 使用 Docker CLI 构建与运行

### 本地构建镜像

```bash
# 使用默认参数构建（自动匹配当前宿主机架构）
docker build -t napcatqq:local .

# 指定 NapCat 版本号或自定义 LinuxQQ 下载地址（支持填 auto 自动获取最新版；指定链接失效时也会自动回退到官方最新版）
docker build \
  --build-arg NAPCAT_VERSION=4.10.7 \
  --build-arg QQ_URL_X86_64="https://qqdl.gtimg.cn/qqfile/QQNTV2/9.9.38/release/1f13231a/QQ_3.2.36_261216_x86_64_01.AppImage" \
  -t napcatqq:local .
```

### 多架构构建（Docker Buildx）

```bash
docker buildx build \
  --platform linux/amd64,linux/arm64 \
  --build-arg NAPCAT_VERSION=4.10.7 \
  -t your-registry/napcatqq:latest \
  --push .
```

### 运行容器

```bash
docker run -d \
  --name napcat \
  --restart unless-stopped \
  --shm-size=512m \
  -e TZ=Asia/Shanghai \
  -e NAPCAT_UID=1000 \
  -e NAPCAT_GID=1000 \
  -e NAPCAT_WEBUI_SECRET_KEY="your_strong_secret_key" \
  -p 3000:3000 \
  -p 3001:3001 \
  -p 6099:6099 \
  -v "$(pwd)/docker-data/config:/app/napcat/config" \
  -v "$(pwd)/docker-data/logs:/app/napcat/logs" \
  -v "$(pwd)/docker-data/plugins:/app/napcat/plugins" \
  -v "$(pwd)/docker-data/qq:/app/.config/QQ" \
  napcatqq:local
```

---

## 构建参数（`--build-arg`）

| 参数名 | 默认值 | 说明 |
| --- | --- | --- |
| `NAPCAT_VERSION` | 空 | 注入到构建产物中的 SemVer 版本号（如 `4.10.7`）；留空时构建插件会自动尝试获取最新 GitHub Tag，离线时回退为 `1.0.0-dev` |
| `QQ_URL_X86_64` | 见 `Dockerfile` | `amd64` 架构 LinuxQQ AppImage 下载地址（优先使用指定链接；若链接失效返回 404/403 或设为 `auto`，则自动从官方 `https://im.qq.com/index/#/linux` 配置解析最新版；`qqdl.gtimg.cn` 链接会自动动态签名） |
| `QQ_URL_ARM64` | 见 `Dockerfile` | `arm64` 架构 LinuxQQ AppImage 下载地址（优先使用指定链接；若链接失效返回 404/403 或设为 `auto`，则自动从官方 `https://im.qq.com/index/#/linux` 配置解析最新版；`qqdl.gtimg.cn` 链接会自动动态签名） |

---

## 环境变量说明

### 基础与权限配置

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `TZ` | `Asia/Shanghai` | 容器时区 |
| `NAPCAT_UID` | `1000` | 容器内运行进程的 UID；设为 `0` 时以 `root` 运行 |
| `NAPCAT_GID` | `1000` | 容器内运行进程的 GID |

### WebUI 与登录配置

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `NAPCAT_WEBUI_SECRET_KEY` | 空（自动生成） | 指定 WebUI 登录密钥（同时兼容社区常用别名 `WEBUI_TOKEN`） |
| `NAPCAT_WEBUI_PREFERRED_PORT` | `6099` | WebUI 容器内优先监听端口 |
| `NAPCAT_WEBUI_JWT_SECRET_KEY` | 随机生成 | 自定义 WebUI JWT 签名密钥（重启后保持登录会话有效） |
| `NAPCAT_QUICK_ACCOUNT` | 空 | 启动时自动快速登录的 QQ 号（同时兼容社区常用别名 `ACCOUNT`） |
| `NAPCAT_QUICK_PASSWORD` | 空 | 快速登录失败时的回退登录密码（仅在内存中计算 MD5，不落盘） |
| `NAPCAT_QUICK_PASSWORD_MD5` | 空 | 回退登录密码的 32 位小写 MD5（与明文密码同时设置时优先） |

### 代理与高级调试配置

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `NAPCAT_PROXY_ADDRESS` | `127.0.0.1` | SOCKS5 代理服务器地址（需配合 `NAPCAT_PROXY_PORT` 使用） |
| `NAPCAT_PROXY_PORT` | 空 | SOCKS5 代理端口，设置后启用代理 |
| `NAPCAT_DISABLE_MULTI_PROCESS` | 未启用 | 设为 `1` 时禁用主从多进程模式，改用单进程运行 |
| `NAPCAT_DISABLE_BYPASS` | 未启用 | 设为 `1` 时禁用内置 Bypass 模块 |
| `NAPCAT_DISABLE_TIME_SYNC` | 未启用 | 设为 `1` 时禁用自动时间同步 |
| `NAPCAT_ENABLE_VERBOSE_LOG` | 未启用 | 设为 `1` 时输出更详细的底层日志 |
| `FFMPEG_PATH` / `FFPROBE_PATH` | 未设置 | 显式指定系统 FFmpeg 路径（设置后强制使用 CLI 适配器而非 Native Addon） |

---

## 数据持久化与目录挂载

容器内所有需要持久化的数据均已归集到以下目录（[`docker-compose.yml`](../docker-compose.yml) 默认映射到 `./docker-data/`）：

| 容器内路径 | 默认宿主机映射 | 用途说明 |
| --- | --- | --- |
| `/app/napcat/config` | `./docker-data/config` | `napcat.json`、`webui.json`、`onebot11_<QQ>.json` 等核心配置（首次挂载空目录时会自动填充默认配置模板，不会覆盖已有配置） |
| `/app/napcat/logs` | `./docker-data/logs` | NapCat 运行日志文件 |
| `/app/napcat/plugins` | `./docker-data/plugins` | NapCat 插件目录与插件数据 |
| `/app/.config/QQ` | `./docker-data/qq` | LinuxQQ 登录态、数据库与媒体缓存，保留此目录可在重建容器后免重新扫码 |

> **安全提醒**：`docker-data/` 与 `.env` 已加入 `.gitignore`，包含 QQ 登录凭证与 WebUI 密钥，请勿提交到代码仓库或对外泄露。

---

## 端口与多容器网络互联

### 端口说明

- **`6099`**：NapCat WebUI 管理面板（默认监听 `::`，同时支持 IPv4/IPv6）。
- **`3000`**：OneBot HTTP 服务常用端口。
- **`3001`**：OneBot WebSocket 服务常用端口。

> **重要提示**：在 WebUI 中新增 OneBot **HTTP 服务器** 或 **WebSocket 服务器** 时，默认 Host 为 `127.0.0.1`。在 Docker 桥接网络下，**必须将其修改为 `0.0.0.0`**，宿主机或其他容器才能正常连接。

### 与下游 Bot 框架（AstrBot / NoneBot / Koishi 等）互联

`docker-compose.yml` 已自动创建名为 `napcat-net` 的桥接网络。下游 Bot 容器只要加入同一网络，即可直接通过服务名 `napcat` 访问，无需暴露 OneBot 端口到公网：

- 正向 HTTP：`http://napcat:3000`
- 正向 WebSocket：`ws://napcat:3001`
- 反向 WebSocket：在 NapCat WebUI 中填写下游 Bot 的容器服务名，例如 `ws://astrbot:6199/ws`

---

## 常用维护命令

```bash
# 查看容器状态与健康检查结果
docker compose ps

# 查看实时日志
docker compose logs -f --tail=200 napcat

# 拉取最新代码后重建并无缝重启（保留登录态与配置）
git pull
docker compose up -d --build

# 停止并移除容器（数据保留在 ./docker-data）
docker compose down
```

---

## 常见问题（FAQ）

### 1. 挂载目录报权限不足（Permission Denied）

确认宿主机上 `./docker-data` 目录的属主与 `.env` 中的 `NAPCAT_UID` / `NAPCAT_GID` 一致。容器默认以 root 进入 `entrypoint.sh`，会自动将挂载目录 `chown` 到 `NAPCAT_UID:NAPCAT_GID` 后通过 `gosu` 降权启动；若使用了 `docker run --user` 直接以非 root 启动，请提前在宿主机修正目录权限。

### 2. 宿主机无法访问 OneBot 3000 / 3001 端口

1. 确认已在 WebUI 的 OneBot 网络配置中启用对应服务，并将监听地址（`host`）改为 **`0.0.0.0`**（而不是 `127.0.0.1`）。
2. 确认 `docker-compose.yml` 的 `ports` 映射与 WebUI 中配置的端口一致。

### 3. 在配置中禁用了 WebUI 后，容器健康检查显示 `unhealthy`

镜像默认通过访问 `http://127.0.0.1:${NAPCAT_WEBUI_PREFERRED_PORT:-6099}/webui/` 检测容器健康状态。如果你在 `webui.json` 中设置了 `"disableWebUI": true`，请在 `docker-compose.yml` 的 `napcat` 服务下禁用健康检查：

```yaml
    healthcheck:
      disable: true
```

### 4. 修改了 LinuxQQ 版本后需要强制刷新下载层

更新 `.env` 中的 `QQ_URL_X86_64` / `QQ_URL_ARM64` 后重新执行 `docker compose build` 即可；Docker 会因 `ARG` 变化自动重新执行 `qq-installer` 阶段，无需清空其他构建缓存。
