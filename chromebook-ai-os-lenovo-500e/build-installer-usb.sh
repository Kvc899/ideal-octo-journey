#!/usr/bin/env bash
# ==============================================================================
# build-installer-usb.sh — Build a bootable UEFI x86_64 Self-Installing AI OS
# image for Lenovo 500e Yoga Chromebook Gen 4 (Intel N100/N200, MrChromebox).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/build.conf"

OUT_DIR="${SCRIPT_DIR}/out"
WORK_DIR="${SCRIPT_DIR}/work"
ROOTFS_DIR="${WORK_DIR}/rootfs"
IMG_PATH="${OUT_DIR}/${OS_NAME}.img"

if [[ $EUID -ne 0 ]]; then
  echo "ERROR: Run as root (sudo ./build-installer-usb.sh)." >&2
  exit 1
fi

for cmd in debootstrap parted mkfs.vfat mkfs.ext4 losetup curl rsync; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Missing host tool: $cmd" >&2
    exit 1
  fi
done

LOOP_DEV=""
cleanup() {
  set +e
  for mnt in "${ROOTFS_DIR}/boot/efi" "${ROOTFS_DIR}/dev/pts" "${ROOTFS_DIR}/dev" "${ROOTFS_DIR}/proc" "${ROOTFS_DIR}/sys" "${ROOTFS_DIR}"; do
    if mountpoint -q "$mnt" 2>/dev/null; then
      umount -lf "$mnt"
    fi
  done
  if [[ -n "${LOOP_DEV}" ]]; then
    losetup -d "${LOOP_DEV}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

mkdir -p "${OUT_DIR}" "${WORK_DIR}" "${ROOTFS_DIR}"

echo "[1/7] Creating ${USB_IMAGE_SIZE_GB} GB UEFI x86_64 installer image: ${IMG_PATH}"
rm -f "${IMG_PATH}"
truncate -s "${USB_IMAGE_SIZE_GB}G" "${IMG_PATH}"

echo "[2/7] Partitioning image (GPT: 256 MiB EFI System Partition + ext4 Root)"
parted -s "${IMG_PATH}" mklabel gpt
parted -s "${IMG_PATH}" mkpart ESP fat32 1MiB 257MiB
parted -s "${IMG_PATH}" set 1 esp on
parted -s "${IMG_PATH}" mkpart primary ext4 257MiB 100%

LOOP_DEV="$(losetup --find --show --partscan "${IMG_PATH}")"
partprobe "${LOOP_DEV}" || sleep 2

EFI_PART="${LOOP_DEV}p1"
ROOT_PART="${LOOP_DEV}p2"

mkfs.vfat -F 32 -n AI_EFI "${EFI_PART}"
mkfs.ext4 -F -L AI_INSTALLER "${ROOT_PART}"

mount "${ROOT_PART}" "${ROOTFS_DIR}"
mkdir -p "${ROOTFS_DIR}/boot/efi"
mount "${EFI_PART}" "${ROOTFS_DIR}/boot/efi"

echo "[3/7] Bootstrapping minimal Debian ${DEBIAN_RELEASE} (amd64) base"
debootstrap --arch=amd64 --variant=minbase \
  "${DEBIAN_RELEASE}" "${ROOTFS_DIR}" http://deb.debian.org/debian

mount --bind /dev "${ROOTFS_DIR}/dev"
mount --bind /dev/pts "${ROOTFS_DIR}/dev/pts"
mount -t proc proc "${ROOTFS_DIR}/proc"
mount -t sysfs sys "${ROOTFS_DIR}/sys"

# Prevent daemons from starting during chroot package installation
printf '#!/bin/sh\nexit 101\n' > "${ROOTFS_DIR}/usr/sbin/policy-rc.d"
chmod +x "${ROOTFS_DIR}/usr/sbin/policy-rc.d"

echo "[4/7] Installing x86_64 Linux kernel, firmware, NetworkManager, and GRUB-EFI"
cat > "${ROOTFS_DIR}/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian ${DEBIAN_RELEASE} main contrib non-free non-free-firmware
deb http://deb.debian.org/debian ${DEBIAN_RELEASE}-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security ${DEBIAN_RELEASE}-security main contrib non-free non-free-firmware
EOF

chroot "${ROOTFS_DIR}" /bin/bash -euo pipefail -c "
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    systemd systemd-sysv udev dbus ca-certificates curl wget gnupg sudo \
    openssh-server network-manager wpasupplicant wireless-regdb zram-tools \
    ufw python3 e2fsprogs dosfstools parted rsync htop jq \
    git cmake build-essential pkg-config libcurl4-openssl-dev \
    linux-image-amd64 grub-efi-amd64 grub-efi-amd64-bin efibootmgr \
    firmware-iwlwifi firmware-misc-nonfree intel-microcode
  apt-get clean
"

rm -f "${ROOTFS_DIR}/usr/sbin/policy-rc.d"

echo "[5/7] Compiling llama.cpp (llama-server) natively for Intel x86_64"
chroot "${ROOTFS_DIR}" /bin/bash -euo pipefail -c "
  git clone --depth 1 https://github.com/ggml-org/llama.cpp.git /tmp/llama.cpp
  cmake -S /tmp/llama.cpp -B /tmp/llama.cpp/build \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_SERVER=ON
  cmake --build /tmp/llama.cpp/build --target llama-server -j\$(nproc)
  install -m 0755 /tmp/llama.cpp/build/bin/llama-server /usr/local/bin/llama-server
  rm -rf /tmp/llama.cpp
"

echo "[6/7] Installing cloudflared (amd64) & OS overlay"
curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" \
  -o "${ROOTFS_DIR}/usr/local/bin/cloudflared"
chmod 0755 "${ROOTFS_DIR}/usr/local/bin/cloudflared"

cp -a "${SCRIPT_DIR}/rootfs/." "${ROOTFS_DIR}/"
chmod 0755 "${ROOTFS_DIR}/opt/ai-server/ai_gateway.py"
chmod 0755 "${ROOTFS_DIR}/usr/local/bin/ai-model"
chmod 0755 "${ROOTFS_DIR}/usr/local/sbin/install-to-emmc.sh"
chmod 0755 "${ROOTFS_DIR}/usr/local/sbin/first-boot-emmc.sh"
chmod 0755 "${ROOTFS_DIR}/usr/local/sbin/status-screen.sh"

mkdir -p "${ROOTFS_DIR}/etc/ai-server" "${ROOTFS_DIR}/opt/ai-server/models"
cp "${SCRIPT_DIR}/build.conf" "${ROOTFS_DIR}/etc/ai-server/installer-defaults.conf"

echo "${HOSTNAME}" > "${ROOTFS_DIR}/etc/hostname"
cat > "${ROOTFS_DIR}/etc/hosts" <<EOF
127.0.0.1 localhost
127.0.1.1 ${HOSTNAME}
EOF

cat > "${ROOTFS_DIR}/etc/fstab" <<EOF
LABEL=AI_INSTALLER / ext4 defaults,noatime 0 1
LABEL=AI_EFI /boot/efi vfat umask=0077 0 2
EOF

cat > "${ROOTFS_DIR}/etc/default/zramswap" <<EOF
ALGO=zstd
PERCENT=75
PRIORITY=100
EOF

cat > "${ROOTFS_DIR}/etc/sysctl.d/99-ai-server.conf" <<EOF
vm.swappiness=100
vm.vfs_cache_pressure=50
EOF

chroot "${ROOTFS_DIR}" /bin/bash -euo pipefail -c "
  id -u ${ADMIN_USER} >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo ${ADMIN_USER}
  echo '${ADMIN_USER}:chromebook' | chpasswd
  systemctl enable NetworkManager ssh zramswap chromebook-installer
  systemctl disable getty@tty1 ai-gateway cloudflared-tunnel chromebook-status first-boot-emmc || true
"

echo "[7/7] Installing UEFI GRUB bootloader (EFI/BOOT/BOOTX64.EFI)"
chroot "${ROOTFS_DIR}" /bin/bash -euo pipefail -c "
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=chromebook-ai --removable --no-nvram
"

mkdir -p "${ROOTFS_DIR}/boot/grub"
cat > "${ROOTFS_DIR}/boot/grub/grub.cfg" <<'EOF'
set default=0
set timeout=2

menuentry "Chromebook AI Server OS — Install to Internal Storage" {
    search --no-floppy --label --set=root AI_INSTALLER
    linux /vmlinuz root=LABEL=AI_INSTALLER rootwait rw quiet zswap.enabled=1
    initrd /initrd.img
}
EOF

sync
echo "=============================================================================="
echo "SUCCESS! Bootable x86_64 UEFI self-installer image built:"
echo "  ${IMG_PATH}"
echo "=============================================================================="
