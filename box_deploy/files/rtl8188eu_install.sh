#!/usr/bin/env bash
# ============================================================
# RTL8188EU / RTL8188ETV / RTL8188EUS USB 无线网卡驱动
#
# 策略（按成功率从高到低）：
#   1) 内核 >= 6.3 自带 rtl8xxxu，先试 modprobe
#   2) 不行则装 lwfinger/rtl8xxxu（DKMS）
#   3) 仍不行则装 lwfinger/rtl8188eu（专用驱动）
#
# 由 ecr-firstboot.sh 在真实硬件上调用，镜像预装阶段不执行。
# ============================================================
set -u
LOG=/var/log/ecr/wifi-driver.log
mkdir -p "$(dirname "$LOG")"
log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }

log "=== 开始 RTL8188EU/ETV 驱动检测 ==="
VENDOR_PATTERN='0bda:(0179|8179|8176|c811|f179|a179)'
if ! command -v lsusb >/dev/null 2>&1; then
  apt-get update -qq && apt-get install -y -qq usbutils
fi
DEV=$(lsusb 2>/dev/null | grep -iE "$VENDOR_PATTERN" || true)
if [ -z "$DEV" ]; then
  log "未检测到 RTL8188EU/ETV USB 设备；lsusb 输出："
  lsusb 2>/dev/null | tee -a "$LOG" || true
  log "请确认网卡已插好，或芯片型号是否确为 RTL8188 系列"
  exit 1
fi
log "检测到网卡：$DEV"
log "内核版本：$(uname -r)"

# 关闭 USB 自动休眠，避免网卡掉线
for p in /sys/bus/usb/devices/*/power/control; do
  [ -w "$p" ] && echo on > "$p" 2>/dev/null || true
done

has_wlan() { ip link show wlan0 >/dev/null 2>&1; }

log "尝试内核自带 rtl8xxxu"
modprobe rtl8xxxu 2>>"$LOG" || true
sleep 2
if has_wlan; then
  log "成功：内核 rtl8xxxu 已驱动 wlan0"
  echo rtl8xxxu > /etc/modules-load.d/ecr-wifi.conf
  exit 0
fi

log "内核驱动未生成 wlan0，准备安装 DKMS 驱动"
apt-get update -qq
apt-get install -y -qq dkms git build-essential bc \
  linux-headers-"$(uname -r)" 2>>"$LOG" || true

# 尝试 lwfinger/rtl8xxxu（覆盖 8188EU/ETV，内核 5.4~6.16 实测可用）
if [ ! -d /usr/src/rtl8xxxu-git ]; then
  git clone --depth 1 https://github.com/lwfinger/rtl8xxxu.git /usr/src/rtl8xxxu-git >>"$LOG" 2>&1 || true
fi
if [ -f /usr/src/rtl8xxxu-git/dkms.conf ]; then
  dkms add -m rtl8xxxu-git -v 1.0 >>"$LOG" 2>&1 || true
  dkms install -m rtl8xxxu-git -v 1.0 --force >>"$LOG" 2>&1 || true
  modprobe rtl8xxxu_git 2>>"$LOG" || true
  sleep 2
  if has_wlan; then
    log "成功：lwfinger/rtl8xxxu 已驱动 wlan0"
    echo rtl8xxxu_git > /etc/modules-load.d/ecr-wifi.conf
    exit 0
  fi
fi

# 兜底：lwfinger/rtl8188eu 专用驱动
if [ ! -d /usr/src/rtl8188eu-git ]; then
  git clone --depth 1 https://github.com/lwfinger/rtl8188eu.git /usr/src/rtl8188eu-git >>"$LOG" 2>&1 || true
fi
if [ -f /usr/src/rtl8188eu-git/Makefile ]; then
  ( cd /usr/src/rtl8188eu-git && make clean all && make install ) >>"$LOG" 2>&1 || true
  depmod -a
  modprobe 8188eu 2>>"$LOG" || true
  sleep 2
  if has_wlan; then
    log "成功：lwfinger/rtl8188eu 已驱动 wlan0"
    echo 8188eu > /etc/modules-load.d/ecr-wifi.conf
    exit 0
  fi
fi

log "失败：三种驱动均未生成 wlan0，请查看 $LOG"
exit 1
