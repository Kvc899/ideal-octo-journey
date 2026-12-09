#!/usr/bin/env bash
# ==============================================================================
# install-to-emmc.sh — Effortless USB-to-eMMC UEFI installer for Lenovo 500e Gen 4
# Auto-runs on tty1 when booting from the installer USB.
# ==============================================================================
set -euo pipefail

# shellcheck disable=SC1091
[[ -f /etc/ai-server/installer-defaults.conf ]] && source /etc/ai-server/installer-defaults.conf

clear
cat <<'BANNER'
========================================================================
   Chromebook AI Server OS (x86_64) — Effortless Internal Installer
========================================================================
This wizard installs the AI Server OS onto your Lenovo 500e's internal
storage so you can unplug the USB drive and run it standalone with a
password-protected Cloudflare Tunnel & Hugging Face model downloader.
BANNER
echo ""

ROOT_PART="$(findmnt -n -o SOURCE /)"
BOOT_DISK="$(lsblk -no PKNAME "${ROOT_PART}" | head -n 1)"
BOOT_DISK="/dev/${BOOT_DISK}"

TARGET_DISK=""
for dev in /dev/mmcblk[0-9] /dev/nvme[0-9]n1; do
  [[ -b "${dev}" ]] || continue
  if [[ "${dev}" != "${BOOT_DISK}" ]]; then
    TARGET_DISK="${dev}"
    break
  fi
done

if [[ -z "${TARGET_DISK}" ]]; then
  echo "Available internal disks:"
  lsblk -d -o NAME,SIZE,MODEL,TRAN
  read -r -p "Enter target internal disk (e.g. /dev/mmcblk0): " TARGET_DISK
fi

TARGET_SIZE="$(lsblk -dn -o SIZE "${TARGET_DISK}")"
echo "Detected Boot USB:       ${BOOT_DISK}"
echo "Detected Internal Disk:  ${TARGET_DISK} (${TARGET_SIZE})"
echo ""
read -r -p "WARNING: This erases ${TARGET_DISK}. Type 'INSTALL' to continue: " CONFIRM
if [[ "${CONFIRM}" != "INSTALL" ]]; then
  echo "Cancelled. Dropping to shell."
  exec /bin/bash
fi

echo ""
echo "--- Step 1/4: Wi-Fi Setup ---"
nmcli device wifi rescan 2>/dev/null || true
sleep 2
nmcli -f SSID,SIGNAL,SECURITY device wifi list 2>/dev/null | head -n 15 || true
read -r -p "Wi-Fi SSID [${DEFAULT_WIFI_SSID:-}]: " WIFI_SSID
WIFI_SSID="${WIFI_SSID:-${DEFAULT_WIFI_SSID:-}}"
WIFI_PASSWORD="${DEFAULT_WIFI_PASSWORD:-}"
if [[ -n "${WIFI_SSID}" && -z "${WIFI_PASSWORD}" ]]; then
  read -r -s -p "Wi-Fi Password: " WIFI_PASSWORD
  echo ""
fi

echo ""
echo "--- Step 2/4: Server Password (Locks Web UI, API & SSH) ---"
SERVER_PASSWORD="${DEFAULT_SERVER_PASSWORD:-}"
while [[ -z "${SERVER_PASSWORD}" ]]; do
  read -r -s -p "Choose a strong server password: " SERVER_PASSWORD
  echo ""
  if [[ ${#SERVER_PASSWORD} -lt 6 ]]; then
    echo "Please use at least 6 characters."
    SERVER_PASSWORD=""
  fi
done

echo ""
echo "--- Step 3/4: Hugging Face Models to Preload ---"
read -r -p "Models [${DEFAULT_PRELOAD_MODELS:-Qwen/Qwen2.5-7B-Instruct-GGUF,bartowski/gemma-1.1-7b-it-GGUF}]: " PRELOAD_MODELS
PRELOAD_MODELS="${PRELOAD_MODELS:-${DEFAULT_PRELOAD_MODELS:-Qwen/Qwen2.5-7B-Instruct-GGUF,bartowski/gemma-1.1-7b-it-GGUF}}"
read -r -p "Quantization (Q4_K_M for 8GB RAM, Q2_K for 4GB RAM) [${DEFAULT_QUANT:-Q4_K_M}]: " MODEL_QUANT
MODEL_QUANT="${MODEL_QUANT:-${DEFAULT_QUANT:-Q4_K_M}}"
read -r -p "Hugging Face Token (optional, press Enter to skip): " HF_TOKEN
HF_TOKEN="${HF_TOKEN:-${DEFAULT_HF_TOKEN:-}}"

echo ""
echo "--- Step 4/4: Cloudflare Tunnel (Internet Access) ---"
echo "Leave blank for an instant free https://*.trycloudflare.com URL,"
echo "or paste a persistent Cloudflare Zero Trust tunnel token."
read -r -p "Cloudflare Tunnel Token [blank = quick HTTPS URL]: " CF_TOKEN
CF_TOKEN="${CF_TOKEN:-${DEFAULT_CLOUDFLARE_TOKEN:-}}"

echo ""
echo "========================================================================"
echo "Installing Chromebook AI Server OS to ${TARGET_DISK}..."
echo "========================================================================"

PART_PREFIX="${TARGET_DISK}"
if [[ "${TARGET_DISK}" =~ [0-9]$ ]]; then
  PART_PREFIX="${TARGET_DISK}p"
fi

for p in "${PART_PREFIX}"*; do
  [[ -b "$p" && "$p" != "${TARGET_DISK}" ]] && umount -lf "$p" 2>/dev/null || true
done

parted -s "${TARGET_DISK}" mklabel gpt
parted -s "${TARGET_DISK}" mkpart ESP fat32 1MiB 257MiB
parted -s "${TARGET_DISK}" set 1 esp on
parted -s "${TARGET_DISK}" mkpart primary ext4 257MiB 100%
partprobe "${TARGET_DISK}" || sleep 2

EFI_PART="${PART_PREFIX}1"
ROOT_PART_EMMC="${PART_PREFIX}2"

echo "[1/4] Formatting internal EFI & rootfs..."
mkfs.vfat -F 32 -n AI_EMMC_EFI "${EFI_PART}"
mkfs.ext4 -F -L AI_ROOTFS "${ROOT_PART_EMMC}"

MNT="/mnt/emmc_target"
mkdir -p "${MNT}"
mount "${ROOT_PART_EMMC}" "${MNT}"
mkdir -p "${MNT}/boot/efi"
mount "${EFI_PART}" "${MNT}/boot/efi"

echo "[2/4] Copying AI Server OS to internal storage..."
rsync -aHAX --info=progress2 \
  --exclude='/dev/*' \
  --exclude='/proc/*' \
  --exclude='/sys/*' \
  --exclude='/tmp/*' \
  --exclude='/run/*' \
  --exclude='/mnt/*' \
  --exclude='/media/*' \
  --exclude='/boot/efi/*' \
  --exclude='/lost+found' \
  / "${MNT}/"

mkdir -p "${MNT}/dev" "${MNT}/proc" "${MNT}/sys" "${MNT}/tmp" "${MNT}/run" "${MNT}/mnt"

echo "[3/4] Writing runtime config, password, and enabling AI Server services..."
cat > "${MNT}/etc/fstab" <<EOF
LABEL=AI_ROOTFS / ext4 defaults,noatime,commit=60 0 1
LABEL=AI_EMMC_EFI /boot/efi vfat umask=0077 0 2
EOF

cat > "${MNT}/etc/default/grub" <<EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=2
GRUB_DISTRIBUTOR="Chromebook AI OS"
GRUB_CMDLINE_LINUX_DEFAULT="quiet zswap.enabled=1"
GRUB_CMDLINE_LINUX="root=LABEL=AI_ROOTFS rootwait rw"
EOF

mkdir -p "${MNT}/etc/ai-server"
cat > "${MNT}/etc/ai-server/runtime.env" <<EOF
SERVER_PASSWORD=${SERVER_PASSWORD}
GATEWAY_HOST=127.0.0.1
GATEWAY_PORT=8080
LLAMA_PORT=8081
LLAMA_THREADS=${LLAMA_THREADS:-4}
LLAMA_CTX_SIZE=${LLAMA_CTX_SIZE:-4096}
MODELS_DIR=/opt/ai-server/models
PRELOAD_MODELS=${PRELOAD_MODELS}
MODEL_QUANT=${MODEL_QUANT}
HF_TOKEN=${HF_TOKEN}
CLOUDFLARE_TUNNEL_TOKEN=${CF_TOKEN}
EOF
chmod 0600 "${MNT}/etc/ai-server/runtime.env"

if [[ -n "${WIFI_SSID}" ]]; then
  cat > "${MNT}/etc/ai-server/wifi.conf" <<EOF
WIFI_SSID=${WIFI_SSID}
WIFI_PASSWORD=${WIFI_PASSWORD}
EOF
  chmod 0600 "${MNT}/etc/ai-server/wifi.conf"
fi

echo "[4/4] Installing UEFI GRUB bootloader on internal storage..."
mount --bind /dev "${MNT}/dev"
mount --bind /dev/pts "${MNT}/dev/pts"
mount -t proc proc "${MNT}/proc"
mount -t sysfs sys "${MNT}/sys"

chroot "${MNT}" /bin/bash -euo pipefail -c "
  echo '${ADMIN_USER:-aiadmin}:${SERVER_PASSWORD}' | chpasswd
  systemctl disable chromebook-installer || true
  systemctl enable first-boot-emmc ai-gateway cloudflared-tunnel chromebook-status NetworkManager ssh zramswap
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=chromebook-ai --removable
  update-grub
"

umount -lf "${MNT}/dev/pts" "${MNT}/dev" "${MNT}/proc" "${MNT}/sys" "${MNT}/boot/efi" "${MNT}"
sync

clear
cat <<'DONE'
========================================================================
   INSTALL COMPLETE!
========================================================================

  1. UNPLUG the USB drive now.
  2. Press ENTER to reboot into your installed AI Server OS.
  3. On boot, your Chromebook will connect to Wi-Fi, start your
     password-protected Cloudflare HTTPS Tunnel, download your chosen
     Hugging Face models, and display the live HTTPS URL on screen!

========================================================================
DONE
read -r -p "Unplug USB drive, then press ENTER to reboot... " _
reboot -f
