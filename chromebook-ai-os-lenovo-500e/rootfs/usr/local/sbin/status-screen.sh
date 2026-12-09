#!/usr/bin/env bash
# ==============================================================================
# status-screen.sh — Live Chromebook screen dashboard showing Cloudflare URL
# ==============================================================================
set -u

while true; do
  clear
  LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
  TUNNEL_URL="$(journalctl -u cloudflared-tunnel -n 100 --no-pager 2>/dev/null \
    | grep -oE 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' | tail -n 1 || true)"

  if [[ -z "${TUNNEL_URL}" ]]; then
    if grep -q '^CLOUDFLARE_TUNNEL_TOKEN=.\+' /etc/ai-server/runtime.env 2>/dev/null; then
      TUNNEL_URL="(Using your custom Cloudflare Zero Trust domain)"
    else
      TUNNEL_URL="(Starting Cloudflare Tunnel... wait a few seconds)"
    fi
  fi

  RAM_INFO="$(free -h | awk '/^Mem:/ {printf "%s / %s used", $3, $2}')"
  MODELS_LIST="$(/usr/local/bin/ai-model list --short 2>/dev/null || echo 'Downloading...')"

  cat <<EOF
========================================================================
   Chromebook AI Server OS (x86_64) — LIVE STATUS
========================================================================

  Public HTTPS URL:   ${TUNNEL_URL}
  Local LAN IP:       ${LOCAL_IP:-Connecting...}
  Authentication:     Password-protected (Web UI + OpenAI API)

  Memory Usage:       ${RAM_INFO}
  Loaded Models:      ${MODELS_LIST}

  Quick Tips:
   • Open the Public HTTPS URL in any browser to Chat or Pull HF models
   • SSH: ssh aiadmin@${LOCAL_IP:-chromebook-ai.local}
   • CLI: ai-model pull Qwen/Qwen2.5-7B-Instruct-GGUF
   • Lid can be closed safely — server stays awake!

========================================================================
  Refreshing every 5s... (Switch to tty2 with Ctrl+Alt+F2 for shell)
EOF
  sleep 5
done
