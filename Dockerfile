# syntax=docker/dockerfile:1.7

# ==============================================================================
# Stage 1: Build NapCat.Shell (Frontend WebUI + Shell Core + Runtime Deps)
# ==============================================================================
FROM node:20-bookworm-slim AS builder

ARG NAPCAT_VERSION=""
ENV NAPCAT_VERSION=${NAPCAT_VERSION} \
    COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    PNPM_HOME="/pnpm" \
    PATH="/pnpm:$PATH"

WORKDIR /build

RUN corepack enable && corepack prepare pnpm@9 --activate

# Copy workspace manifests first for better dependency layer caching
COPY package.json pnpm-workspace.yaml tsconfig.base.json ./
COPY pnpm-lock.yaml* ./
COPY packages/ ./packages/

# Install workspace dependencies and build WebUI frontend + NapCat Shell
RUN --mount=type=cache,id=napcat-pnpm-store,target=/pnpm/store \
    pnpm install --no-frozen-lockfile --store-dir=/pnpm/store && \
    pnpm --filter napcat-webui-frontend run build && \
    pnpm run build:shell

# Prepare clean production distribution matching CI release layout,
# prune Windows/macOS-only artifacts, and save default config templates
RUN mkdir -p /out/napcat /out/napcat-defaults/config && \
    cp -a packages/napcat-shell/dist/. /out/napcat/ && \
    cd /out/napcat && \
    npm pkg delete devDependencies && \
    npm install --omit=dev --no-audit --no-fund && \
    rm -f package-lock.json && \
    rm -f ./*.bat ./*.ps1 ./*.exe ./*.dll && \
    rm -rf native/dpapi native/pty/win32.x64 native/napi2native/ffmpeg.dll && \
    find native -type f \( -name '*.win32.*' -o -name '*.darwin.*' \) -delete && \
    if [ -d /out/napcat/config ]; then \
      cp -a /out/napcat/config/. /out/napcat-defaults/config/; \
    fi

# ==============================================================================
# Stage 2: Download & Extract LinuxQQ (cached independently from NapCat source)
# ==============================================================================
FROM debian:bookworm-slim AS qq-installer

ARG TARGETARCH
# Default LinuxQQ URLs match .github/workflows/release-downstream.yml
# Download URLs for LinuxQQ AppImage (x86_64 and arm64) from official Tencent servers: https://im.qq.com/index/#/linux
ARG QQ_URL_X86_64="https://qqdl.gtimg.cn/qqfile/QQNTV2/9.9.37/release/816b3c79/QQ_3.2.35_261103_x86_64_01.AppImage"
ARG QQ_URL_ARM64="https://qqdl.gtimg.cn/qqfile/QQNTV2/9.9.37/release/816b3c79/QQ_3.2.35_261103_arm64_01.AppImage"

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      jq \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/qq-build

# Download LinuxQQ AppImage, sign qqdl.gtimg.cn URL via Tencent UrlSign API (see NixOS/nixpkgs#569048),
# extract without FUSE, and inject NapCat loader entrypoint
RUN set -eux; \
    ARCH="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "${ARCH}" in \
      amd64) QQ_URL="${QQ_URL_X86_64}"; PC_CONFIG_KEY="x64DownloadUrl" ;; \
      arm64) QQ_URL="${QQ_URL_ARM64}"; PC_CONFIG_KEY="armDownloadUrl" ;; \
      *) echo "Unsupported architecture: ${ARCH}" >&2; exit 1 ;; \
    esac; \
    if [ -z "${QQ_URL}" ] || [ "${QQ_URL}" = "auto" ]; then \
      QQ_URL="$(curl --fail --silent --show-error --retry 5 --retry-delay 5 --connect-timeout 30 --max-time 60 \
        'https://qq-web.cdn-go.cn/im.qq.com_new/latest/rainbow/pcConfig.json' \
        | jq -r --arg key "${PC_CONFIG_KEY}" '.Linux[$key].appimage // empty')"; \
      if [ -z "${QQ_URL}" ]; then \
        echo "Failed to resolve LinuxQQ AppImage URL from pcConfig.json" >&2; \
        exit 1; \
      fi; \
    fi; \
    DOWNLOAD_URL="${QQ_URL}"; \
    case "${QQ_URL}" in \
      https://qqdl.gtimg.cn/*) \
        case "${QQ_URL}" in \
          *sign=*) ;; \
          *) \
            SIGN_PAYLOAD="$(jq -nc --arg url "${QQ_URL}" '{url: $url}')"; \
            SIGN_RESP="$(curl --fail --silent --show-error --retry 5 --retry-delay 5 \
              --connect-timeout 30 --max-time 60 \
              -X POST 'https://im.qq.com/http2rpc/gotrpc/noauth/trpc.qqntv2.urlsign.UrlSign/GetSign' \
              -H 'Content-Type: application/json' \
              -H 'x-oidb: {"uint32_command":"0x9b8e","uint32_service_type":1}' \
              -H 'Origin: https://im.qq.com' \
              -H 'Referer: https://im.qq.com/' \
              --data "${SIGN_PAYLOAD}")"; \
            DOWNLOAD_URL="$(printf '%s' "${SIGN_RESP}" | jq -r '.data.url // empty')"; \
            if [ -z "${DOWNLOAD_URL}" ]; then \
              echo "Failed to sign LinuxQQ URL: ${SIGN_RESP}" >&2; \
              exit 1; \
            fi; \
            ;; \
        esac; \
        ;; \
    esac; \
    curl --fail --location --retry 5 --retry-delay 5 --connect-timeout 30 --max-time 600 \
      --output linuxqq.AppImage "${DOWNLOAD_URL}"; \
    chmod +x linuxqq.AppImage; \
    ./linuxqq.AppImage --appimage-extract >/dev/null; \
    if [ -d squashfs-root/opt/QQ ]; then \
      mv squashfs-root/opt/QQ /opt/QQ; \
    elif [ -d squashfs-root/resources/app ]; then \
      mv squashfs-root /opt/QQ; \
    else \
      echo "Unexpected LinuxQQ AppImage directory layout" >&2; \
      exit 1; \
    fi; \
    rm -rf /tmp/qq-build; \
    printf '%s\n' \
      "const { pathToFileURL } = require('url');" \
      "const mainPath = process.env.NAPCAT_MAIN_PATH || '/app/napcat/napcat.mjs';" \
      "(async () => {" \
      "  await import(pathToFileURL(mainPath).href);" \
      "})();" \
      > /opt/QQ/resources/app/loadNapCat.js; \
    jq '.main = "./loadNapCat.js"' /opt/QQ/resources/app/package.json > /opt/QQ/resources/app/package.json.tmp; \
    mv /opt/QQ/resources/app/package.json.tmp /opt/QQ/resources/app/package.json; \
    chmod -R a+rX /opt/QQ; \
    find /opt/QQ -type f \( -name '*.node' -o -name '*.so' -o -name '*.so.*' \) -exec chmod a+rx {} +; \
    chmod a+rx /opt/QQ/qq 2>/dev/null || true; \
    chmod a+rx /opt/QQ/chrome_crashpad_handler 2>/dev/null || true

# ==============================================================================
# Stage 3: Minimal Linux Runtime Image
# ==============================================================================
FROM debian:bookworm-slim AS runtime

LABEL org.opencontainers.image.title="NapCatQQ" \
      org.opencontainers.image.description="Modern NTQQ-based Bot protocol implementation (NapCat.Shell)" \
      org.opencontainers.image.source="https://github.com/NapNeko/NapCatQQ"

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=Asia/Shanghai \
    HOME=/app \
    XDG_CONFIG_HOME=/app/.config \
    XDG_CACHE_HOME=/app/.cache \
    XDG_DATA_HOME=/app/.local/share \
    XDG_STATE_HOME=/app/.local/state \
    NAPCAT_MAIN_PATH=/app/napcat/napcat.mjs \
    NAPCAT_UID=1000 \
    NAPCAT_GID=1000 \
    NAPCAT_WEBUI_PREFERRED_PORT=6099

# Install LinuxQQ / Electron runtime dependencies, Xvfb, FFmpeg, CJK fonts, tini & gosu
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      dbus \
      ffmpeg \
      fontconfig \
      fonts-wqy-zenhei \
      gosu \
      libasound2 \
      libatk-bridge2.0-0 \
      libatk1.0-0 \
      libatomic1 \
      libcairo2 \
      libcups2 \
      libdbus-1-3 \
      libdrm2 \
      libexpat1 \
      libgbm1 \
      libglib2.0-0 \
      libgtk-3-0 \
      libnotify4 \
      libnspr4 \
      libnss3 \
      libpango-1.0-0 \
      libsecret-1-0 \
      libx11-6 \
      libx11-xcb1 \
      libxcb1 \
      libxcomposite1 \
      libxdamage1 \
      libxext6 \
      libxfixes3 \
      libxkbcommon0 \
      libxrandr2 \
      libxrender1 \
      libxshmfence1 \
      libxss1 \
      libxtst6 \
      tini \
      tzdata \
      xauth \
      xdg-utils \
      xvfb \
    && fc-cache -f \
    && dbus-uuidgen --ensure=/etc/machine-id \
    && mkdir -p /tmp/.X11-unix \
    && chmod 1777 /tmp/.X11-unix \
    && rm -rf /var/lib/apt/lists/*

# Create non-root runtime user and group
RUN groupadd --gid 1000 napcat && \
    useradd --no-log-init --uid 1000 --gid 1000 --home-dir /app --shell /bin/bash napcat && \
    mkdir -p \
      /app/napcat/config \
      /app/napcat/logs \
      /app/napcat/plugins \
      /app/napcat/cache \
      /app/.config/QQ \
      /app/.cache/fontconfig \
      /app/.local/share \
      /app/.local/state \
      /app/.pki/nssdb

WORKDIR /app

# Copy extracted LinuxQQ and built NapCat distribution
COPY --from=qq-installer /opt/QQ /opt/QQ
COPY --from=builder /out/napcat /app/napcat
COPY --from=builder /out/napcat-defaults /app/napcat-defaults

# AppImage extraction leaves some LinuxQQ directories as 0700 (root only); the non-root
# runtime user must be able to traverse them (otherwise: major.node Permission denied).
# Only directory modes are changed, so no large file layers are duplicated.
RUN find /opt/QQ -type d -exec chmod a+rx {} +

# Copy entrypoint script and normalize line endings for Windows checkouts
COPY docker/entrypoint.sh /app/entrypoint.sh
RUN sed -i 's/\r$//' /app/entrypoint.sh && \
    chmod +x /app/entrypoint.sh && \
    chown -R 1000:1000 /app/napcat /app/.config /app/.cache /app/.local /app/.pki

# Persistent runtime directories
VOLUME ["/app/napcat/config", "/app/napcat/logs", "/app/napcat/plugins", "/app/.config/QQ"]

# Default ports: OneBot HTTP (3000), OneBot WebSocket (3001), WebUI (6099)
EXPOSE 3000 3001 6099

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${NAPCAT_WEBUI_PREFERRED_PORT:-6099}/webui/" >/dev/null || exit 1

ENTRYPOINT ["/usr/bin/tini", "--", "/app/entrypoint.sh"]
