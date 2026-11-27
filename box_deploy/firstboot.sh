#!/usr/bin/env bash
# ============================================================
# 机顶盒首次从 USB 镜像启动后执行一次：
# 主机名 / 静态 IP / 上行 WiFi / RTL8188EU 驱动 / 服务自检
# 成功后写 /var/lib/ecr/firstboot.done，之后不再自动执行
# ============================================================
set -u
PROV=/root/ecr-provision
# shellcheck disable=SC1091
[ -f "$PROV/config.env" ] && source "$PROV/config.env"
LOG=/var/log/ecr/firstboot.log
mkdir -p /var/log/ecr /var/lib/ecr
log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }

log "=== 首次启动配置开始 ==="

# 1. 主机名
hostnamectl set-hostname "${BOX_HOSTNAME:-ecr-gateway}" 2>/dev/null || true
log "主机名：$(hostname)"

# 2. 等待 NetworkManager 就绪
for i in $(seq 1 30); do
  systemctl is-active --quiet NetworkManager && break
  systemctl start NetworkManager 2>/dev/null || true
  sleep 1
done

# 3. IP 地址：现场自适应，不在构建时写死
#    末位固定 132、前三段随现场 WiFi 网段，由 ecr_field_setup 在现场配置。
log "IP 策略：末位 ${BOX_IP_LAST_OCTET:-132}，前三段由现场 WiFi 网段决定"
if [ -s /var/lib/ecr/site.conf ]; then
  log "已存在现场配置 /var/lib/ecr/site.conf，沿用："
  grep -E '^(BOX_IP|IP_PREFIX|GATEWAY)=' /var/lib/ecr/site.conf | tee -a "$LOG"
else
  log "尚未现场配置。ecr-netwatch 将在开机 30 秒后自动检测："
  log "  有网（有线 eth0 或无线 wlan0）-> 跳过；无网 -> 用存档 WiFi 自动重连"
  log "  重连失败 -> 在 HDMI 控制台和本地网页给出提示，接显示器+键盘执行 sudo ecr_field_setup"
  log "  不开热点、不需要手机配网；有线也可 sudo ecr_field_setup --wired"
fi

# 4. USB WiFi 驱动（RTL8188EU/ETV）
if ! ip link show wlan0 >/dev/null 2>&1; then
  log "wlan0 不存在，尝试安装 RTL8188EU/ETV 驱动"
  /usr/local/bin/rtl8188eu_install.sh >>"$LOG" 2>&1 || log "警告：驱动安装未成功，请查看 wifi-driver.log"
else
  log "wlan0 已存在，跳过驱动安装"
fi

# 5. 上行 WiFi：仅在 config.env 预填了 SSID 时自动连接；否则留给 ecr_field_setup
if [ -n "${WIFI_SSID:-}" ] && ip link show wlan0 >/dev/null 2>&1; then
  log "按 config.env 预填连接 WiFi：$WIFI_SSID"
  nmcli dev wifi rescan ifname wlan0 >/dev/null 2>&1 || true
  sleep 3
  nmcli con delete "ecr-uplink" >/dev/null 2>&1 || true
  nmcli dev wifi connect "$WIFI_SSID" password "${WIFI_PASS:-}" \
    ifname wlan0 name "ecr-uplink" >>"$LOG" 2>&1 \
    || log "警告：WiFi 连接失败，请运行 ecr_field_setup 重新配置"
else
  log "WiFi SSID 未预填（符合预期），等待现场运行 ecr_field_setup"
fi

# 6. 启动并自检服务
for svc in mosquitto chrony ecr-collector nodered; do
  systemctl enable "$svc" >/dev/null 2>&1 || true
  systemctl restart "$svc" >/dev/null 2>&1 || true
  if systemctl is-active --quiet "$svc"; then log "$svc 运行中"; else log "警告：$svc 未运行"; fi
done
systemctl enable ecr-netwatch.timer >/dev/null 2>&1 || true
systemctl start ecr-netwatch.timer >/dev/null 2>&1 || true
log "已启用开机/周期网络自检（ecr-netwatch.timer）"

# 7. 图形桌面兜底（HDMI 显示器 + USB 鼠标键盘，自动全屏打开本地面板）
if [ "${ENABLE_DESKTOP:-no}" = "yes" ]; then
  ln -sf /lib/systemd/system/graphical.target /etc/systemd/system/default.target
  ln -sf /lib/systemd/system/lightdm.service /etc/systemd/system/display-manager.service
  log "图形桌面已启用：HDMI 自动登录，全屏打开 http://127.0.0.1:${DASHBOARD_PORT:-8080}/"
else
  log "ENABLE_DESKTOP=no：HDMI 为命令行，用键盘执行 sudo ecr_field_setup 配网"
fi

log "IP 地址："; ip -4 addr show | grep inet | tee -a "$LOG" || true
log "=== 首次启动配置结束 ==="
touch /var/lib/ecr/firstboot.done
