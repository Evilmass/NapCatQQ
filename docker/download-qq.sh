#!/usr/bin/env bash
set -euo pipefail

# Download LinuxQQ AppImage for the target architecture.
# Strategy:
#   1. Use the configured URL first (signing qqdl.gtimg.cn URLs via Tencent UrlSign API).
#   2. Only if the configured URL fails (e.g. HTTP 404/403 after upstream version rotation)
#      or is explicitly empty/"auto", resolve the latest official release from
#      https://im.qq.com/index/#/linux config endpoints and retry.

ARCH="${1:-}"
CONFIGURED_URL="${2:-}"
OUTPUT_PATH="${3:-linuxqq.AppImage}"

if [ -z "${ARCH}" ]; then
  ARCH="$(dpkg --print-architecture)"
fi

case "${ARCH}" in
  amd64|x86_64)
    PC_CONFIG_KEY="x64DownloadUrl"
    ARCH_REGEX="(x86_64|amd64)"
    ;;
  arm64|aarch64)
    PC_CONFIG_KEY="armDownloadUrl"
    ARCH_REGEX="(arm64|aarch64)"
    ;;
  *)
    echo "[qq-installer] Unsupported architecture: ${ARCH}" >&2
    exit 1
    ;;
esac

log_info() {
  echo "[qq-installer] $*" >&2
}

log_warn() {
  echo "[qq-installer] Warning: $*" >&2
}

log_error() {
  echo "[qq-installer] Error: $*" >&2
}

verify_appimage() {
  local file_path="$1"
  local magic=""

  if [ ! -s "${file_path}" ]; then
    return 1
  fi

  # Every Linux AppImage (Type 1 & Type 2) is an ELF executable starting with 0x7f454c46.
  magic="$(od -An -N4 -tx1 "${file_path}" 2>/dev/null | tr -d ' \r\n')"
  [ "${magic}" = "7f454c46" ]
}

sign_qq_url() {
  local raw_url="$1"
  local sign_payload sign_resp signed_url

  sign_payload="$(jq -nc --arg url "${raw_url}" '{url: $url}')"
  if ! sign_resp="$(curl --fail --silent --show-error \
    --retry 3 --retry-delay 5 --retry-connrefused \
    --connect-timeout 30 --max-time 60 \
    -X POST 'https://im.qq.com/http2rpc/gotrpc/noauth/trpc.qqntv2.urlsign.UrlSign/GetSign' \
    -H 'Content-Type: application/json' \
    -H 'x-oidb: {"uint32_command":"0x9b8e","uint32_service_type":1}' \
    -H 'Origin: https://im.qq.com' \
    -H 'Referer: https://im.qq.com/' \
    --data "${sign_payload}")"; then
    log_warn "UrlSign request failed for ${raw_url}"
    return 1
  fi

  signed_url="$(printf '%s' "${sign_resp}" | jq -r '.data.url // empty' 2>/dev/null || true)"
  if [ -z "${signed_url}" ]; then
    log_warn "UrlSign returned empty signed URL: ${sign_resp}"
    return 1
  fi

  printf '%s' "${signed_url}"
}

fetch_appimage() {
  local download_url="$1"
  local dest_path="$2"

  rm -f "${dest_path}"
  # Retry transient failures/5xx/timeouts, but fail immediately on HTTP 403/404.
  # Also guard with [ ! -s ] against curl 8.14.x bug where --fail --retry exits 0 on 403/404.
  if ! curl --fail --location \
    --retry 3 --retry-delay 5 --retry-connrefused \
    --connect-timeout 30 --max-time 600 \
    --output "${dest_path}" "${download_url}" || [ ! -s "${dest_path}" ]; then
    rm -f "${dest_path}"
    return 1
  fi

  if ! verify_appimage "${dest_path}"; then
    log_warn "Downloaded file from ${download_url} is not a valid ELF AppImage"
    rm -f "${dest_path}"
    return 1
  fi

  return 0
}

download_qq_candidate() {
  local candidate_url="$1"
  local dest_path="$2"
  local base_url signed_url

  case "${candidate_url}" in
    https://qqdl.gtimg.cn/*)
      case "${candidate_url}" in
        *sign=*)
          log_info "Downloading pre-signed LinuxQQ URL: ${candidate_url}"
          if fetch_appimage "${candidate_url}" "${dest_path}"; then
            return 0
          fi
          base_url="${candidate_url%%\?*}"
          log_warn "Pre-signed URL failed; re-signing base URL: ${base_url}"
          if signed_url="$(sign_qq_url "${base_url}")"; then
            if fetch_appimage "${signed_url}" "${dest_path}"; then
              return 0
            fi
          fi
          return 1
          ;;
        *)
          log_info "Signing LinuxQQ URL via Tencent UrlSign API: ${candidate_url}"
          if signed_url="$(sign_qq_url "${candidate_url}")"; then
            log_info "Downloading signed LinuxQQ AppImage..."
            if fetch_appimage "${signed_url}" "${dest_path}"; then
              return 0
            fi
            return 1
          fi
          log_warn "Falling back to unsigned direct download for ${candidate_url}"
          fetch_appimage "${candidate_url}" "${dest_path}"
          return $?
          ;;
      esac
      ;;
    *)
      log_info "Downloading LinuxQQ AppImage: ${candidate_url}"
      fetch_appimage "${candidate_url}" "${dest_path}"
      return $?
      ;;
  esac
}

extract_pc_config_url() {
  local json_body="$1"
  printf '%s' "${json_body}" | jq -r --arg key "${PC_CONFIG_KEY}" '.Linux[$key].appimage // empty' 2>/dev/null || true
}

resolve_official_qq_url() {
  local ts config_url config_body resolved_url json_blob
  ts="$(date +%s)"

  # 1 & 2. Official pcConfig.json endpoints used directly by https://im.qq.com/index/#/linux
  for config_url in \
    "https://qq-web.cdn-go.cn/im.qq.com_new/latest/rainbow/pcConfig.json?t=${ts}" \
    "https://im.qq.com/proxy/domain/qq-web.cdn-go.cn/im.qq.com_new/latest/rainbow/pcConfig.json?t=${ts}"; do
    if config_body="$(curl --fail --silent --show-error --location \
      --retry 3 --retry-delay 3 --retry-connrefused \
      --connect-timeout 15 --max-time 30 \
      "${config_url}")" && [ -n "${config_body}" ]; then
      resolved_url="$(extract_pc_config_url "${config_body}")"
      case "${resolved_url}" in
        http://*|https://*)
          printf '%s' "${resolved_url}"
          return 0
          ;;
      esac
      log_warn "Official config from ${config_url} did not contain a valid Linux AppImage URL"
    else
      log_warn "Failed to fetch official config from ${config_url}"
    fi
  done

  # 3. Official legacy linuxConfig.js endpoint (also used by upstream trackers)
  config_url="https://cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/linuxConfig.js?t=${ts}"
  if config_body="$(curl --fail --silent --show-error --location \
    --retry 3 --retry-delay 3 --retry-connrefused \
    --connect-timeout 15 --max-time 30 \
    "${config_url}")" && [ -n "${config_body}" ]; then
    json_blob="$(printf '%s\n' "${config_body}" \
      | sed -n 's/.*var params[[:space:]]*=[[:space:]]*\({.*}\);.*/\1/p' \
      | sed -n '1p')"
    if [ -n "${json_blob}" ]; then
      resolved_url="$(printf '%s' "${json_blob}" | jq -r --arg key "${PC_CONFIG_KEY}" '.[$key].appimage // empty' 2>/dev/null || true)"
    else
      resolved_url=""
    fi

    if [ -z "${resolved_url}" ]; then
      resolved_url="$(printf '%s\n' "${config_body}" \
        | grep -oE "https://[^\"]+${ARCH_REGEX}[^\"]*\.AppImage" \
        | sed -n '1p' || true)"
    fi

    case "${resolved_url}" in
      http://*|https://*)
        printf '%s' "${resolved_url}"
        return 0
        ;;
    esac
  else
    log_warn "Failed to fetch official config from ${config_url}"
  fi

  return 1
}

if [ -z "${CONFIGURED_URL}" ] || [ "${CONFIGURED_URL}" = "auto" ]; then
  log_info "Resolving latest official LinuxQQ AppImage (${ARCH}) from https://im.qq.com/index/#/linux ..."
  if ! OFFICIAL_URL="$(resolve_official_qq_url)"; then
    log_error "Failed to resolve latest official LinuxQQ AppImage URL for ${ARCH}"
    exit 1
  fi
  log_info "Resolved official latest LinuxQQ URL: ${OFFICIAL_URL}"
  if ! download_qq_candidate "${OFFICIAL_URL}" "${OUTPUT_PATH}"; then
    log_error "Failed to download official latest LinuxQQ AppImage: ${OFFICIAL_URL}"
    exit 1
  fi
  exit 0
fi

if download_qq_candidate "${CONFIGURED_URL}" "${OUTPUT_PATH}"; then
  exit 0
fi

log_warn "Configured LinuxQQ URL failed (${CONFIGURED_URL}); resolving latest official release from https://im.qq.com/index/#/linux ..."
if ! FALLBACK_URL="$(resolve_official_qq_url)"; then
  log_error "Failed to resolve fallback LinuxQQ AppImage URL from official Tencent endpoints"
  exit 1
fi

ALREADY_FAILED=false
if [ "${FALLBACK_URL}" = "${CONFIGURED_URL}" ]; then
  ALREADY_FAILED=true
else
  case "${CONFIGURED_URL}" in
    https://qqdl.gtimg.cn/*sign=*)
      if [ "${FALLBACK_URL}" = "${CONFIGURED_URL%%\?*}" ]; then
        ALREADY_FAILED=true
      fi
      ;;
  esac
fi

if [ "${ALREADY_FAILED}" = true ]; then
  log_error "Official latest LinuxQQ URL matches the already-failed URL (${FALLBACK_URL}); aborting"
  exit 1
fi

log_info "Falling back to official latest LinuxQQ URL: ${FALLBACK_URL}"
if ! download_qq_candidate "${FALLBACK_URL}" "${OUTPUT_PATH}"; then
  log_error "Failed to download fallback official LinuxQQ AppImage: ${FALLBACK_URL}"
  exit 1
fi
