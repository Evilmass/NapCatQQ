#!/usr/bin/env bash
set -euo pipefail

# Ensure consistent home and XDG runtime paths across UID/GID modes
export HOME="/app"
export XDG_CONFIG_HOME="/app/.config"
export XDG_CACHE_HOME="/app/.cache"
export XDG_DATA_HOME="/app/.local/share"
export XDG_STATE_HOME="/app/.local/state"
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
  /app/.config/QQ \
  /app/.cache/fontconfig \
  /app/.local/share \
  /app/.local/state \
  /app/.pki/nssdb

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

DISPLAY_NUM="${NAPCAT_DISPLAY_NUM:-99}"

# Remove stale X11 and Chromium/Electron singleton lock files left by unclean exits
rm -f \
  "/tmp/.X${DISPLAY_NUM}-lock" \
  "/tmp/.X11-unix/X${DISPLAY_NUM}" \
  /app/.config/QQ/SingletonLock \
  /app/.config/QQ/SingletonSocket \
  /app/.config/QQ/SingletonCookie \
  2>/dev/null || true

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
RUN_AS_PREFIX=()
TARGET_UID="$(id -u)"
TARGET_GID="$(id -g)"

if [ "$(id -u)" -eq 0 ]; then
  TARGET_UID="${NAPCAT_UID:-1000}"
  TARGET_GID="${NAPCAT_GID:-1000}"

  # Ensure machine-id and X11 socket dir are ready for dbus-daemon and non-root Xvfb
  if [ ! -s /etc/machine-id ] && command -v dbus-uuidgen >/dev/null 2>&1; then
    dbus-uuidgen --ensure=/etc/machine-id 2>/dev/null || true
  fi
  mkdir -p /tmp/.X11-unix
  chmod 1777 /tmp/.X11-unix

  if [ "$TARGET_UID" != "0" ]; then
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
      /app/.config \
      /app/.cache \
      /app/.local \
      /app/.pki

    RUN_AS_PREFIX=(gosu "${TARGET_UID}:${TARGET_GID}")
  fi
fi

XVFB_PID=""
DBUS_PID=""
QQ_PID=""
SHUTTING_DOWN=false

cleanup() {
  if [ -n "${DBUS_PID}" ] && kill -0 "${DBUS_PID}" 2>/dev/null; then
    kill -TERM "${DBUS_PID}" 2>/dev/null || true
  fi
  if [ -n "${XVFB_PID}" ] && kill -0 "${XVFB_PID}" 2>/dev/null; then
    kill -TERM "${XVFB_PID}" 2>/dev/null || true
  fi
  rm -f \
    "/tmp/.X${DISPLAY_NUM}-lock" \
    "/tmp/.X11-unix/X${DISPLAY_NUM}" \
    /app/.config/QQ/SingletonLock \
    /app/.config/QQ/SingletonSocket \
    /app/.config/QQ/SingletonCookie \
    2>/dev/null || true
}

handle_signal() {
  if [ "${SHUTTING_DOWN}" = true ]; then
    return
  fi
  SHUTTING_DOWN=true
  # Forward SIGTERM directly to /opt/QQ/qq while keeping Xvfb and D-Bus alive
  # so NapCat Master & Worker can flush SQLite/MMKV state and exit cleanly.
  if [ -n "${QQ_PID}" ] && kill -0 "${QQ_PID}" 2>/dev/null; then
    kill -TERM "${QQ_PID}" 2>/dev/null || true
  fi
}

trap handle_signal TERM INT
trap cleanup EXIT

# Start Xvfb directly instead of xvfb-run so SIGTERM is cleanly forwarded to /opt/QQ/qq
export DISPLAY=":${DISPLAY_NUM}"
unset XAUTHORITY
"${RUN_AS_PREFIX[@]}" Xvfb "${DISPLAY}" -screen 0 1024x768x24 -ac -nolisten tcp >/dev/null 2>&1 &
XVFB_PID=$!

xvfb_ready=false
for _ in $(seq 1 100); do
  if [ -S "/tmp/.X11-unix/X${DISPLAY_NUM}" ]; then
    xvfb_ready=true
    break
  fi
  if ! kill -0 "${XVFB_PID}" 2>/dev/null; then
    break
  fi
  sleep 0.1
done

if [ "${xvfb_ready}" != true ]; then
  echo "[entrypoint] ERROR: Xvfb failed to start on ${DISPLAY}" >&2
  exit 1
fi

# Start a session D-Bus daemon when none is provided so Chromium/libsecret do not stall
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-daemon >/dev/null 2>&1; then
  DBUS_ADDR_FILE="$(mktemp /tmp/napcat-dbus-addr.XXXXXX)"
  DBUS_PID_FILE="$(mktemp /tmp/napcat-dbus-pid.XXXXXX)"
  if [ "$(id -u)" -eq 0 ] && [ "${TARGET_UID}" != "0" ]; then
    chown "${TARGET_UID}:${TARGET_GID}" "${DBUS_ADDR_FILE}" "${DBUS_PID_FILE}"
  fi
  if "${RUN_AS_PREFIX[@]}" dbus-daemon --session --fork --nopidfile --print-address=3 --print-pid=4 3>"${DBUS_ADDR_FILE}" 4>"${DBUS_PID_FILE}" 2>/dev/null; then
    DBUS_SESSION_BUS_ADDRESS="$(tr -d '\r\n' < "${DBUS_ADDR_FILE}")"
    DBUS_PID="$(tr -d '\r\n' < "${DBUS_PID_FILE}")"
    if [ -n "${DBUS_SESSION_BUS_ADDRESS}" ]; then
      export DBUS_SESSION_BUS_ADDRESS
    fi
  fi
  rm -f "${DBUS_ADDR_FILE}" "${DBUS_PID_FILE}" 2>/dev/null || true
fi

# Launch QQ in background (gosu execs /opt/QQ/qq in place, so QQ_PID is the Electron main process)
"${RUN_AS_PREFIX[@]}" /opt/QQ/qq "${QQ_ARGS[@]}" &
QQ_PID=$!

# Loop wait because bash interrupts wait with exit code > 128 on trapped signals
EXIT_CODE=0
while true; do
  set +e
  wait "${QQ_PID}"
  rc=$?
  set -e
  if [ "${SHUTTING_DOWN}" = true ] && [ "${rc}" -gt 128 ] && kill -0 "${QQ_PID}" 2>/dev/null; then
    continue
  fi
  if [ "${SHUTTING_DOWN}" = true ] && [ "${rc}" -gt 128 ]; then
    set +e
    wait "${QQ_PID}"
    rc=$?
    set -e
  fi
  EXIT_CODE="${rc}"
  break
done

exit "${EXIT_CODE}"
