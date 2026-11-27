#!/usr/bin/env bash
# ============================================================
# ECR 网关网络自检（每次上电 + 每 5 分钟）
#   有网络（eth0 或 wlan0 任一有全局 IPv4 且链路 UP）-> 清提示、退出
#   无网络但有存档 WiFi            -> 自动重连并校正「网段.132」
#   无网络且无存档/重连失败        -> 在 HDMI 控制台与本地网页提示，
#                                     等待现场用 USB 键鼠本地配网（不开热点）
#
# 判据说明：ESP32 与机顶盒在同一网段，MQTT 走二层直连，不依赖网关/公网；
#           因此「有 IPv4 且链路 UP」即视为可用，网关不可 ping 不算断网。
# 关键约束：机顶盒上电后不需要开热点让手机配网——它是完整 Linux 系统，
#           接 HDMI 显示器 + USB 键鼠就能直接操作网络（用户 2026-11-26 明确）。
# ============================================================
set -u
CONF=/var/lib/ecr/site.conf
LOG=/var/log/ecr/netwatch.log
ALERT=/var/lib/ecr/net_alert
LAST_OCTET="${BOX_IP_LAST_OCTET:-132}"
mkdir -p /var/log/ecr /var/lib/ecr
log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }

ipof() {
  ip -4 -o addr show dev "$1" 2>/dev/null \
    | awk '{split($4,a,"/"); print a[1]}' | head -1
}

ACTIVE=""
net_ok() {
  local i
  for i in eth0 wlan0; do
    ip link show "$i" 2>/dev/null | grep -q 'state UP' || continue
    [ -n "$(ipof "$i")" ] || continue
    ACTIVE="$i"
    return 0
  done
  return 1
}

clear_alert() {
  if [ -f "$ALERT" ]; then
    rm -f "$ALERT"
    log "已清除无网络提示"
  fi
}

show_alert() {
  local ip
  ip=$(ip -4 addr show 2>/dev/null | awk '/inet /{print $2}' | grep -v '^127\.' | head -1)
  [ -n "$ip" ] || ip="未获取"
  cat > "$ALERT" <<EOF
机顶盒当前未连接到网络（IP: $ip）。
请用 HDMI 显示器 + USB 键盘在机顶盒本机执行：
    sudo ecr_field_setup
交互方式可扫描现场 WiFi 并输入密码；也可一步执行：
    sudo ecr_field_setup "现场SSID" "现场密码"
若使用网线，请确认网线已插好；脚本同样支持有线接口。
配置完成后机顶盒 IP 设为「现场网段.${LAST_OCTET}」，ESP32 连同一 WiFi 即可自动找到网关。
EOF
  chmod 0644 "$ALERT"
  # HDMI 控制台提示；若被登录界面覆盖，登录后 cat /var/lib/ecr/net_alert 或看本地网页横幅
  for t in /dev/tty1 /dev/ttyS0; do
    [ -w "$t" ] || continue
    {
      echo
      echo "===== ECR 网关：未检测到网络 ====="
      echo "请用 HDMI 显示器 + USB 键盘执行： sudo ecr_field_setup"
      echo "详情见 /var/log/ecr/netwatch.log"
      echo
    } > "$t" 2>/dev/null || true
  done
  log "已写入本地配网提示：$ALERT（HDMI 控制台同步提示，未开热点）"
}

log "=== 网络自检开始 ==="

if net_ok; then
  IP=$(ipof "$ACTIVE")
  PREFIX=$(echo "$IP" | cut -d. -f1-3)
  TARGET="${PREFIX}.${LAST_OCTET}"
  log "网络正常 接口=$ACTIVE IP=$IP，跳过配网"
  if [ "$IP" != "$TARGET" ]; then
    log "警告：当前 IP 不是目标 $TARGET，ESP32 可能无法找到网关；请运行 sudo ecr_field_setup"
  fi
  clear_alert
  exit 0
fi

log "未检测到可用网络（eth0 / wlan0 均无有效 IPv4）"

# ---------- 1. 有线口：尝试恢复 DHCP ----------
if ip link show eth0 >/dev/null 2>&1; then
  log "检测到 eth0，尝试重新获取 DHCP"
  nmcli dev connect eth0 >/dev/null 2>&1 || true
  ip link set eth0 up 2>/dev/null || true
  for _ in $(seq 1 10); do net_ok && break; sleep 1; done
  if net_ok; then
    log "有线网络恢复 IP=$(ipof eth0)"
    clear_alert
    exit 0
  fi
fi

# ---------- 2. 存档 WiFi 自动重连 ----------
SSID=""
DNS_SERVER=""
if [ -s "$CONF" ]; then
  # shellcheck disable=SC1090
  . "$CONF" 2>/dev/null || true
  SSID="${WIFI_SSID:-}"
  DNS_SERVER="${DNS:-}"
fi
if [ -n "$SSID" ] && ip link show wlan0 >/dev/null 2>&1; then
  log "尝试用存档 WiFi 自动重连：$SSID"
  nmcli con up ecr-uplink >/dev/null 2>&1 \
    || nmcli dev wifi connect "$SSID" ifname wlan0 name ecr-uplink >/dev/null 2>&1 \
    || true
  for _ in $(seq 1 20); do net_ok && break; sleep 1; done
  if net_ok; then
    IP=$(ipof wlan0)
    PREFIX=$(echo "$IP" | cut -d. -f1-3)
    TARGET="${PREFIX}.${LAST_OCTET}"
    if [ "$IP" != "$TARGET" ]; then
      GW=$(ip route show default dev wlan0 2>/dev/null | awk '/default/{print $3; exit}')
      [ -n "$GW" ] || GW="${PREFIX}.1"
      [ -n "$DNS_SERVER" ] || DNS_SERVER="$GW"
      log "校正静态 IP：$IP -> $TARGET"
      nmcli con modify ecr-uplink ipv4.method manual ipv4.addresses "${TARGET}/24" \
        ipv4.gateway "$GW" ipv4.dns "$DNS_SERVER" connection.autoconnect yes >/dev/null 2>&1 || true
      nmcli con down ecr-uplink >/dev/null 2>&1 || true
      nmcli con up ecr-uplink >/dev/null 2>&1 || true
    fi
    for svc in mosquitto chrony ecr-collector nodered; do
      systemctl restart "$svc" >/dev/null 2>&1 || true
    done
    log "自动恢复成功，当前 IP=$(ipof wlan0)"
    clear_alert
    exit 0
  fi
  log "存档 WiFi 重连失败"
fi

# ---------- 3. 不开热点：提示现场用 HDMI + 键鼠本地配网 ----------
show_alert
exit 0
