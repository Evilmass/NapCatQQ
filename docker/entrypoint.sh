#!/usr/bin/env bash
set -euo pipefail

# Ensure consistent home and XDG config paths across UID/GID modes
export HOME="/app"
export XDG_CONFIG_HOME="/app/.config"
export NAPCAT_MAIN_PATH="${NAPCAT_MAIN_PATH:-/app/napcat/napcat.mjs}"

# Compatibility aliases with community NapCat-Docker conventions
if [ -n "${WEBUI_TOKEN:-}" ] && [ -z "${NAPCAT_WEBUI_SECRET_KEY:-}" ]; then
  export NAPCAT_WEBUI_SECRET_KEY="${WEBUI_TOKEN}"
fi

if [ -n "${ACCOUNT:-}" ] && [ -z "${NAPCAT_QUICK_ACCOUNT:-}" ]; then
  export NAPCAT_QUICK_ACCOUNT="${ACCOUNT}"
fi

# Ensure runtime directories exist (handles fresh host bind mounts)
mkdir -p \
  /app/napcat/config \
  /app/napcat/logs \
  /app/napcat/plugins \
  /app/napcat/cache \
  /app/.config/QQ

# Seed default config files without overwriting existing user configs
if [ -d /app/napcat-defaults/config ]; then
  for default_file in /app/napcat-defaults/config/*; do
    [ -e "$default_file" ] || continue
    target_file="/app/napcat/config/$(basename "$default_file")"
    if [ ! -e "$target_file" ]; then
      cp -a "$default_file" "$target_file"
    fi
  done
fi

# Remove stale Xvfb lock files after unclean container restarts
rm -f /tmp/.X*-lock 2>/dev/null || true

# Assemble QQ launch arguments
QQ_ARGS=("--no-sandbox")

# Append quick-login flag when configured via environment variable and not already passed via CLI
has_quick_arg=false
for arg in "$@"; do
  if [ "$arg" = "-q" ] || [ "$arg" = "--qq" ]; then
    has_quick_arg=true
    break
  fi
done

if [ "$has_quick_arg" = false ] && [ -n "${NAPCAT_QUICK_ACCOUNT:-}" ]; then
  QQ_ARGS+=("-q" "${NAPCAT_QUICK_ACCOUNT}")
fi

if [ "$#" -gt 0 ]; then
  QQ_ARGS+=("$@")
fi

# Handle dynamic UID/GID when container starts as root
if [ "$(id -u)" -eq 0 ]; then
  TARGET_UID="${NAPCAT_UID:-1000}"
  TARGET_GID="${NAPCAT_GID:-1000}"

  if [ "$TARGET_UID" = "0" ]; then
    exec xvfb-run -a /opt/QQ/qq "${QQ_ARGS[@]}"
  fi

  # Sync napcat group/user IDs if customized
  if [ "$(id -g napcat)" != "$TARGET_GID" ]; then
    groupmod -o -g "$TARGET_GID" napcat
  fi
  if [ "$(id -u napcat)" != "$TARGET_UID" ]; then
    usermod -o -u "$TARGET_UID" -g "$TARGET_GID" napcat
  fi

  # Fix ownership on writable runtime directories
  chown -R "${TARGET_UID}:${TARGET_GID}" \
    /app/napcat/config \
    /app/napcat/logs \
    /app/napcat/plugins \
    /app/napcat/cache \
    /app/.config

  exec gosu "${TARGET_UID}:${TARGET_GID}" xvfb-run -a /opt/QQ/qq "${QQ_ARGS[@]}"
fi

# Container started directly as a non-root user (--user)
exec xvfb-run -a /opt/QQ/qq "${QQ_ARGS[@]}"
