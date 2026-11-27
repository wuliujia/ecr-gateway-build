#!/usr/bin/env bash
# ============================================================
# 在 Armbian rootfs 的 chroot 内执行：安装并配置全部环境
# 由 build_image.sh 调用，不要单独在宿主机运行
# ============================================================
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PROV=/root/ecr-provision
# shellcheck disable=SC1091
source "$PROV/config.env"

log() { printf '\n[chroot %s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

log "更新软件源"
apt-get update -qq

log "安装基础包"
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl wget git jq \
  mosquitto mosquitto-clients \
  python3 python3-paho-mqtt \
  nodejs npm \
  chrony wireless-tools wpasupplicant rfkill \
  network-manager net-tools iproute2 \
  device-tree-compiler \
  build-essential dkms \
  || { echo "基础包安装失败"; exit 1; }

log "配置 Mosquitto（外网认证 1883 + 本地免认证 1884）"
install -d -o mosquitto -g mosquitto /var/lib/mosquitto /var/log/mosquitto
install -m 0644 -o mosquitto -g mosquitto "$PROV/files/mosquitto.conf" /etc/mosquitto/mosquitto.conf
mosquitto_passwd -b -c /etc/mosquitto/passwd "$MQTT_USER" "$MQTT_PASS"
chown mosquitto:mosquitto /etc/mosquitto/passwd
chmod 0640 /etc/mosquitto/passwd
rm -f /etc/mosquitto/conf.d/*.conf 2>/dev/null || true

log "安装 Node-RED（数据处理中心，交接单固定架构，必须有）"
if ! command -v node-red >/dev/null 2>&1; then
  # 采集服务只订阅 Node-RED 规整后的数据；Node-RED 缺失会导致整条链路断掉，
  # 因此这里必须失败退出，绝不能带着坏链路出镜像。
  npm install -g --unsafe-perm node-red >/dev/null 2>&1 \
    || { echo "错误：node-red 安装失败（架构核心组件，无法继续）"; exit 1; }
fi
NR_BIN="$(command -v node-red)" || { echo "错误：找不到 node-red 可执行文件"; exit 1; }
install -d -m 0755 /root/.node-red
install -m 0644 "$PROV/files/flow.json" /root/.node-red/flows.json
install -m 0644 "$PROV/files/settings.js" /root/.node-red/settings.js

# 关键修复：npm install -g node-red 只安装全局模块与 node-red 命令，
# 并不会创建 systemd unit（Node-RED 官方 FAQ「Starting Node-RED on boot」说明
# service 由独立的 Pi 安装脚本生成）。纯净 Armbian server 镜像里
# /lib/systemd/system/nodered.service 并不存在，若只在"文件存在时"enable，
# Node-RED 就不会开机启动 -> 无人发布 ecr/microwave/processed ->
# 采集服务与 8080 面板永远无数据。因此这里无条件生成主 unit，
# 下面的 drop-in（内存上限/自动重启）也才有依附对象。
# 不安装 @flowfuse/node-red-dashboard：flow.json 中没有任何 Dashboard 节点，
# 装了也用不上，只会白占 2GB 内存与 eMMC（Web 面板由 ecr-collector 在 8080 提供）。
# unit 的日志与 CSV 都落在 /var/log/ecr，先建目录（systemd 的 append: 只建文件不建目录）
install -d -m 0755 /var/log/ecr /var/lib/ecr
install -d -m 0755 /etc/systemd/system/nodered.service.d
cat > /etc/systemd/system/nodered.service <<EOF
[Unit]
Description=Node-RED ECR data processing center
After=network-online.target mosquitto.service
Wants=network-online.target
Requires=mosquitto.service

[Service]
Type=simple
User=root
WorkingDirectory=/root/.node-red
ExecStart=${NR_BIN} --userDir /root/.node-red/ --port ${NODE_RED_PORT}
Restart=always
RestartSec=5
StandardOutput=append:/var/log/ecr/nodered.log
StandardError=append:/var/log/ecr/nodered.log

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 /etc/systemd/system/nodered.service
# 交接单要求保留 Node-RED；用 systemd drop-in 限制堆内存，防止长时间运行膨胀
install -m 0644 "$PROV/files/nodered.service.d-limit.conf" \
  /etc/systemd/system/nodered.service.d/limit.conf

log "安装数据采集与 Web 面板服务"
install -d -m 0755 /var/lib/ecr /var/log/ecr
install -m 0755 "$PROV/files/ecr_collector.py" /usr/local/bin/ecr_collector.py
install -m 0644 "$PROV/files/ecr-collector.service" /etc/systemd/system/ecr-collector.service

log "安装 RTL8188EU/ETV 驱动脚本（首启动按硬件探测结果执行）"
install -m 0755 "$PROV/files/rtl8188eu_install.sh" /usr/local/bin/rtl8188eu_install.sh

log "安装现场配置与开机自动网络自检（本机键鼠配网，不开热点）"
install -m 0755 "$PROV/files/ecr_field_setup.sh" /usr/local/bin/ecr_field_setup
install -m 0755 "$PROV/files/ecr_netwatch.sh" /usr/local/bin/ecr_netwatch.sh
install -m 0644 "$PROV/files/ecr-netwatch.service" /etc/systemd/system/ecr-netwatch.service
install -m 0644 "$PROV/files/ecr-netwatch.timer" /etc/systemd/system/ecr-netwatch.timer

if [ "${ENABLE_DESKTOP:-no}" = "yes" ]; then
  log "安装轻量图形桌面（XFCE + Chromium + 鼠标配网，HDMI 本机操作）"
  # HDMI 本机显示是交付必需功能，安装失败必须让整次构建失败，绝不静默降级。
  # Debian security 的 chromium 迭代很快，旧索引会 404；装前刷新索引并重试一次。
  DESKTOP_PKGS="xfce4 xfce4-terminal lightdm lightdm-gtk-greeter chromium \
    fonts-wqy-microhei network-manager-gnome dbus-x11 sudo"
  DESKTOP_OK=0
  for attempt in 1 2; do
    # 上一轮若因空间不足中断，先修复 dpkg 状态并清缓存再重试
    dpkg --configure -a 2>/dev/null || true
    apt-get clean || true
    apt-get update -qq || true
    if apt-get install -y -qq --no-install-recommends $DESKTOP_PKGS; then
      DESKTOP_OK=1; break
    fi
    log "桌面安装第 $attempt 次失败，刷新索引后以 --fix-missing 重试"
    if apt-get install -y -qq --no-install-recommends --fix-missing $DESKTOP_PKGS; then
      DESKTOP_OK=1; break
    fi
  done
  if [ "$DESKTOP_OK" != 1 ]; then
    # 绝不能留下 graphical.target 却没有显示管理器，否则上电会卡在图形目标。
    ln -sf /lib/systemd/system/multi-user.target /etc/systemd/system/default.target
    rm -f /etc/systemd/system/display-manager.service
    echo "错误：图形桌面安装失败（HDMI 本机显示为必需功能，不静默降级）" >&2
    exit 1
  fi
  # 普通用户自动登录（免密 sudo 便于一键配网；现场实验室设备）
  groupadd sudo 2>/dev/null || true
  id -u "$DESKTOP_USER" >/dev/null 2>&1 \
    || useradd -m -s /bin/bash -G sudo,netdev "$DESKTOP_USER"
  printf '%s:%s\n' "$DESKTOP_USER" "$DESKTOP_PASS" | chpasswd
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$DESKTOP_USER" > /etc/sudoers.d/ecr-desktop
  chmod 0440 /etc/sudoers.d/ecr-desktop
  # 自动登录 + 图形模式（用符号链接，避免 chroot 内 systemctl 不可用）
  install -d -m 0755 /etc/lightdm
  cat > /etc/lightdm/lightdm.conf <<EOF
[Seat:*]
autologin-user=${DESKTOP_USER}
autologin-user-timeout=0
user-session=xfce
greeter-session=lightdm-gtk-greeter
EOF
  ln -sf /lib/systemd/system/graphical.target /etc/systemd/system/default.target
  ln -sf /lib/systemd/system/lightdm.service /etc/systemd/system/display-manager.service
  # zram：2GB 内存跑桌面 + Chromium 时提供压缩交换，避免内存吃紧卡顿
  apt-get install -y -qq --no-install-recommends zram-tools >/dev/null 2>&1 \
    || echo "警告：zram-tools 安装失败（不影响基本功能）"
  if [ -f /etc/default/zramswap ]; then
    sed -i 's/^#\?ALGO=.*/ALGO=lz4/' /etc/default/zramswap
    sed -i 's/^#\?PERCENT=.*/PERCENT=25/' /etc/default/zramswap
    sed -i 's/^#\?SIZE=.*/SIZE=512/' /etc/default/zramswap
    systemctl enable zramswap >/dev/null 2>&1 || true
  fi
  # 全屏监控面板 + 桌面配网图标 + 维护入口（8080 面板是只读的，
  # 要改数据处理逻辑必须能从本机鼠标进 1880 编辑器；kiosk 全屏没有地址栏）
  install -m 0755 "$PROV/files/ecr-open-dashboard" /usr/local/bin/ecr-open-dashboard
  install -m 0755 "$PROV/files/ecr-open-editor" /usr/local/bin/ecr-open-editor
  install -m 0755 "$PROV/files/ecr-desktop-setup" /usr/local/bin/ecr-desktop-setup
  install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" \
    "/home/${DESKTOP_USER}/.config/autostart" "/home/${DESKTOP_USER}/Desktop"
  install -m 0644 -o "$DESKTOP_USER" -g "$DESKTOP_USER" \
    "$PROV/files/ecr-kiosk.desktop" \
    "/home/${DESKTOP_USER}/.config/autostart/ecr-kiosk.desktop"
  for f in ecr-desktop-setup.desktop ecr-editor.desktop ecr-dashboard.desktop; do
    install -m 0644 -o "$DESKTOP_USER" -g "$DESKTOP_USER" \
      "$PROV/files/$f" "/home/${DESKTOP_USER}/Desktop/$f"
  done
else
  log "ENABLE_DESKTOP=no：保持纯 server，不装图形桌面"
fi

log "配置 NTP（对公网同步，同时向局域网授时）"
cat > /etc/chrony/chrony.conf <<EOF
pool ${NTP_SERVER} iburst
driftfile /var/lib/chrony/chrony.drift
local stratum 10
allow ${NTP_ALLOW_NET}
bindacqaddress 0.0.0.0
cmdport 323
logdir /var/log/chrony
EOF
timedatectl set-timezone Asia/Shanghai 2>/dev/null || true

log "配置首启动服务（静态 IP / WiFi / 驱动 / 主机名）"
install -m 0755 "$PROV/firstboot.sh" /usr/local/bin/ecr-firstboot.sh
cat > /etc/systemd/system/ecr-firstboot.service <<'EOF'
[Unit]
Description=ECR gateway first boot provisioning
After=network-online.target
Wants=network-online.target
ConditionPathExists=!/var/lib/ecr/firstboot.done

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ecr-firstboot.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

log "设置 root 密码"
printf 'root:%s\n' "$ROOT_PASS" | chpasswd

log "启用服务"
# nodered.service 已由本脚本无条件生成，必须一起 enable；
# 否则 Node-RED 不开机启动，整条 processed 数据链路会静默断开。
systemctl enable mosquitto chrony ecr-collector ecr-firstboot ecr-netwatch.timer nodered 2>/dev/null || true

log "清理缓存"
apt-get clean -qq
rm -rf /var/lib/apt/lists/*

log "chroot 预装完成"
