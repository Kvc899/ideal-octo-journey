#!/usr/bin/env bash
# ==============================================================================
# first-boot-emmc.sh — Runs once on internal eMMC after unplugging the USB drive
# Configures firewall, connects Wi-Fi, and preloads Hugging Face models.
# ==============================================================================
set -euo pipefail

STAMP="/var/lib/ai-server-emmc-init.done"
[[ -f "${STAMP}" ]] && exit 0

# shellcheck disable=SC1091
source /etc/ai-server/runtime.env

echo "[first-boot] Enabling UFW firewall (Cloudflare Tunnel is outbound-only)..."
ufw default deny incoming
ufw default allow outgoing
ufw allow ssh
ufw --force enable

if [[ -f /etc/ai-server/wifi.conf ]]; then
  # shellcheck disable=SC1091
  source /etc/ai-server/wifi.conf
  if [[ -n "${WIFI_SSID:-}" ]]; then
    echo "[first-boot] Connecting to Wi-Fi: ${WIFI_SSID}"
    nmcli device wifi connect "${WIFI_SSID}" password "${WIFI_PASSWORD}" || true
  fi
fi

# Wait up to 45s for internet connectivity before preloading models
for _ in $(seq 1 15); do
  if curl -fsS --max-time 3 https://huggingface.co >/dev/null 2>&1; then
    break
  fi
  sleep 3
done

# Preload requested Hugging Face models in background so boot & web UI aren't blocked
if [[ -n "${PRELOAD_MODELS:-}" ]]; then
  echo "[first-boot] Scheduling background Hugging Face model downloads: ${PRELOAD_MODELS}"
  (
    IFS=',' read -ra REPOS <<< "${PRELOAD_MODELS}"
    for repo in "${REPOS[@]}"; do
      repo="$(echo "${repo}" | xargs)"
      [[ -z "${repo}" ]] && continue
      echo "[preload] Pulling ${repo} (${MODEL_QUANT:-Q4_K_M})..." >> /var/log/ai-preload.log
      HF_TOKEN="${HF_TOKEN:-}" /usr/local/bin/ai-model pull "${repo}" \
        --quant "${MODEL_QUANT:-Q4_K_M}" >> /var/log/ai-preload.log 2>&1 || true
    done
  ) &
fi

touch "${STAMP}"
