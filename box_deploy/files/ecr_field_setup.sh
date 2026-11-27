#!/usr/bin/env bash
# ============================================================
# ECR 网关现场配置：连接有线/无线 + 自动把本机 IP 设为「网段.132」
#
# 用法：
#   sudo ecr_field_setup                     # 交互：自动选接口，WiFi 时扫描+输入
#   sudo ecr_field_setup "SSID" "PASS"       # 非交互：指定 WiFi 凭据
#   sudo ecr_field_setup --wired             # 强制有线 eth0（DHCP 探网段后设静态）
#
# 设计依据（用户 2026-11-26 确认）：
#   现场只知道机顶盒 IP 末位固定 132，前三段取决于现场网段，构建镜像时无法确定。
#   机顶盒是完整 Linux 系统，接 HDMI 显示器 + USB 键鼠即可本机配网，
#   不需要开热点让手机配网。本脚本先 DHCP 取网段/网关/DNS，
#   再切成静态「网段.132」，ESP32 用「自身 IP 前三段 + 132」自动找到 broker。
# ============================================================
set -euo pipefail

LAST_OCTET="${BOX_IP_LAST_OCTET:-132}"
CONF="/var/lib/ecr/site.conf"

log()  { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
fail() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "请用 sudo / root 运行"

# ---------- 1. 选择网络接口与模式 ----------
MODE="wifi"
IFACE="wlan0"
CON="ecr-uplink"
if [ "${1:-}" = "--wired" ]; then
  MODE="wired"
  shift
fi
if [ "$MODE" = "wifi" ] && ! ip link show wlan0 >/dev/null 2>&1; then
  if ip link show eth0 >/dev/null 2>&1; then
    log "未检测到 wlan0，自动改用有线 eth0"
    MODE="wired"
  fi
fi
if [ "$MODE" = "wired" ]; then
  IFACE="eth0"
fi
ip link show "$IFACE" >/dev/null 2>&1 \
  || fail "未找到 $IFACE。无线请确认 RTL8188EU/ETV 已插入且驱动已加载（lsusb / dmesg | grep rtl）；有线请确认网线已插好。"

SSID="${1:-${WIFI_SSID:-}}"
PASS="${2:-${WIFI_PASS:-}}"

# ---------- 2. WiFi 扫描 / 输入（仅无线模式）----------
if [ "$MODE" = "wifi" ]; then
  if [ -z "$SSID" ]; then
    log "扫描现场 WiFi（约 5 秒）"
    nmcli dev wifi rescan ifname "$IFACE" >/dev/null 2>&1 || true
    sleep 5
    echo "--------------------------------------------"
    echo " 序号  SSID                     信号"
    echo "--------------------------------------------"
    nmcli -t -f SSID,SIGNAL dev wifi list ifname "$IFACE" 2>/dev/null \
      | awk -F: 'NF>=2 && !seen[$1]++ {printf " %3d   %-24s %s%%\n", NR, $1, $2}' | head -20
    echo "--------------------------------------------"
    printf '请输入要连接的 WiFi SSID: '
    read -r SSID
    [ -n "$SSID" ] || fail "SSID 不能为空"
  fi
  if [ -z "$PASS" ]; then
    printf '请输入 WiFi 密码（无密码直接回车）: '
    read -rs PASS
    echo
  fi
else
  log "有线模式：无需 WiFi 凭据"
fi

# ---------- 3. DHCP 连接，探测网段 ----------
if [ "$MODE" = "wifi" ]; then
  log "用 DHCP 连接现场 WiFi：$SSID"
  nmcli con delete "$CON" >/dev/null 2>&1 || true
  if [ -n "$PASS" ]; then
    nmcli dev wifi connect "$SSID" password "$PASS" ifname "$IFACE" name "$CON" \
      >/dev/null 2>&1 || fail "WiFi 连接失败，请核对 SSID/密码或信号强度"
  else
    nmcli dev wifi connect "$SSID" ifname "$IFACE" name "$CON" \
      >/dev/null 2>&1 || fail "WiFi 连接失败（开放网络），请检查 SSID"
  fi
else
  log "用 DHCP 连接有线网络：$IFACE"
  ip link set "$IFACE" up 2>/dev/null || true
  nmcli dev connect "$IFACE" >/dev/null 2>&1 || true
  CON=$(nmcli -t -f GENERAL.CONNECTION dev show "$IFACE" 2>/dev/null | cut -d: -f2)
  [ -n "$CON" ] || fail "未找到 $IFACE 的活动连接，请检查 NetworkManager"
fi

DHCP_IP=""
for i in $(seq 1 20); do
  DHCP_IP=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null \
            | awk '{split($4,a,"/"); print a[1]}' | head -1)
  [ -n "$DHCP_IP" ] && [ "$DHCP_IP" != "127.0.0.1" ] && break
  sleep 1
done
[ -n "${DHCP_IP:-}" ] || fail "DHCP 未取得地址，无法推导网段"

PREFIX=$(echo "$DHCP_IP" | cut -d. -f1-3)
GW=$(ip route show default dev "$IFACE" 2>/dev/null | awk '/default/{print $3; exit}')
[ -n "${GW:-}" ] || GW="${PREFIX}.1"
DNS=$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null)
[ -n "${DNS:-}" ] || DNS="$GW"

log "探测结果：DHCP=$DHCP_IP  网段=$PREFIX.x  网关=$GW  DNS=$DNS"

# ---------- 4. 冲突预检（提示，不阻断）----------
TARGET="${PREFIX}.${LAST_OCTET}"
if ping -c 1 -W 1 "$TARGET" >/dev/null 2>&1; then
  log "警告：$TARGET 已有主机响应 ping，可能存在 IP 冲突；如连接异常请改 LAST_OCTET"
fi

# ---------- 5. 切换为静态「网段.132」----------
log "切换为静态 IP：$TARGET"
nmcli con modify "$CON" \
  ipv4.method manual \
  ipv4.addresses "${TARGET}/24" \
  ipv4.gateway "$GW" \
  ipv4.dns "$DNS" \
  connection.autoconnect yes || fail "写入静态 IP 失败"
nmcli con down "$CON" >/dev/null 2>&1 || true
nmcli con up "$CON" >/dev/null 2>&1 || fail "静态 IP 连接失败"

FINAL_IP=$(ip -4 -o addr show dev "$IFACE" 2>/dev/null \
           | awk '{split($4,a,"/"); print a[1]}' | head -1)
[ "${FINAL_IP:-}" = "$TARGET" ] || log "警告：当前 IP=$FINAL_IP，与目标 $TARGET 不符"

# ---------- 6. 落盘配置 + 更新 NTP 放行网段 ----------
mkdir -p /var/lib/ecr
cat > "$CONF" <<EOF
# 由 ecr_field_setup 生成 $(date '+%F %T')
NET_MODE=$MODE
NET_IFACE=$IFACE
WIFI_SSID=$(printf '%q' "$SSID")
BOX_IP=$FINAL_IP
IP_PREFIX=$PREFIX
GATEWAY=$GW
DNS=$DNS
LAST_OCTET=$LAST_OCTET
EOF
chmod 0600 "$CONF"
rm -f /var/lib/ecr/net_alert   # 配网成功，清除本机显示器/网页上的无网提示

if [ -f /etc/chrony/chrony.conf ]; then
  sed -i -E 's|^allow .*|allow '"${PREFIX}.0/24"'|' /etc/chrony/chrony.conf
  systemctl restart chrony >/dev/null 2>&1 || true
fi

# ---------- 7. 重启服务并自检 ----------
for svc in mosquitto chrony ecr-collector nodered; do
  systemctl restart "$svc" >/dev/null 2>&1 || true
done

log "现场配置完成"
echo "--------------------------------------------"
echo " 接入方式 : $MODE（$IFACE）"
echo " SSID     : ${SSID:-（有线，无）}"
echo " 机顶盒 IP: $FINAL_IP  （末位固定 $LAST_OCTET）"
echo " 网关/DNS : $GW / $DNS"
echo " ESP32 应连同一网络，其 broker 自动推导为 $TARGET"
echo " 配置已保存: $CONF"
echo "--------------------------------------------"
