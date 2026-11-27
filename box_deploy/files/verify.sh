#!/usr/bin/env bash
# 在机顶盒上执行：部署后自检
echo "=== 系统 ==="
uname -a
hostnamectl 2>/dev/null | head -5
echo
echo "=== 网络 ==="
ip -4 addr show | grep inet
if [ -s /var/lib/ecr/site.conf ]; then
  echo "--- 现场配置 ---"
  grep -E '^(WIFI_SSID|BOX_IP|IP_PREFIX|GATEWAY|DNS)=' /var/lib/ecr/site.conf
  TARGET=$(awk -F= '/^IP_PREFIX=/{p=$2} /^LAST_OCTET=/{o=$2} END{print p"."o}' /var/lib/ecr/site.conf)
  echo "机顶盒应为 $TARGET（末位固定 132）"
else
  echo "!! 尚未现场配置：开机自检会自动检测；也可手动 sudo ecr_field_setup"
fi
echo
echo "=== 网络自检服务（本机键鼠配网，不开热点）==="
systemctl is-active ecr-netwatch.timer 2>/dev/null || echo "ecr-netwatch.timer 未启用"
[ -f /var/lib/ecr/net_alert ] && { echo "!! 当前无网络，HDMI 显示器/网页有配网提示"; cat /var/lib/ecr/net_alert; } || echo "无网络提示：无"
tail -15 /var/log/ecr/netwatch.log 2>/dev/null
echo
echo "=== RTL8188EU 网卡 ==="
lsusb 2>/dev/null | grep -iE '0bda:(0179|8179|8176|c811)' || echo "未检测到 USB 网卡"
ip link show wlan0 2>/dev/null || echo "wlan0 不存在"
echo
echo "=== 监听端口（1883/1884/1880/8080）==="
ss -lntp 2>/dev/null | grep -E ':(1883|1884|1880|8080)' || echo "!! 端口不全，链路可能未起"
echo
echo "=== 服务状态（nodered 必须 active，否则整条链路断）==="
for s in mosquitto chrony nodered ecr-collector; do
  printf '%-16s ' "$s"
  if [ "$s" = nodered ] && ! systemctl is-active --quiet "$s" 2>/dev/null; then
    echo "!! 致命：Node-RED 未运行，无人发布 processed，8080 面板不会有数据"
    echo "   排查：systemctl status nodered / journalctl -u nodered -n 50 / tail -50 /var/log/ecr/nodered.log"
  else
    systemctl is-active "$s" 2>/dev/null || echo inactive
  fi
done
echo
echo "=== Node-RED 数据处理中心（交接单固定架构）==="
if [ -f /etc/systemd/system/nodered.service ]; then
  grep -H 'ExecStart' /etc/systemd/system/nodered.service
else
  echo "!! 致命：缺少 nodered.service 主单元（npm 全局安装不会自动创建）"
fi
if [ -f /etc/systemd/system/nodered.service.d/limit.conf ]; then
  grep -H 'NODE_OPTIONS' /etc/systemd/system/nodered.service.d/limit.conf
else
  echo "!! 缺少 Node-RED 内存限制 drop-in"
fi
echo -n "1880 编辑器 HTTP: "
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:1880/ 2>/dev/null || echo "不可达"
echo "数据链路：ESP32 -> telemetry -> Node-RED -> processed -> 采集服务 -> 8080 面板"
echo -n "规整数据 processed（5 秒内）: "
mosquitto_sub -h 127.0.0.1 -p 1884 -t 'ecr/microwave/processed' -C 1 -W 5 2>/dev/null \
  && echo "已收到（Node-RED 清洗链路正常）" || echo "无消息（设备未上报，或 Node-RED 未启动/流程未部署）"
echo
echo "=== Web 面板（只读大屏）==="
curl -s -o /dev/null -w 'HTTP %{http_code}\n' http://127.0.0.1:8080/ || echo "面板不可达"
echo
echo "=== HDMI 图形桌面 ==="
if command -v chromium >/dev/null 2>&1; then
  systemctl is-active lightdm 2>/dev/null || echo "lightdm 未运行"
  readlink -f /etc/systemd/system/default.target 2>/dev/null
  for f in /home/ecr/.config/autostart/ecr-kiosk.desktop \
           /home/ecr/Desktop/ecr-editor.desktop \
           /home/ecr/Desktop/ecr-dashboard.desktop \
           /home/ecr/Desktop/ecr-desktop-setup.desktop \
           /usr/local/bin/ecr-open-editor; do
    [ -e "$f" ] && echo "OK  $f" || echo "!! 缺失 $f"
  done
else
  echo "未安装图形桌面（ENABLE_DESKTOP=no 或安装失败）"
fi
echo
echo "=== 数据入库 ==="
python3 -c "import sqlite3;c=sqlite3.connect('/var/lib/ecr/ecr.db');print('telemetry 行数:',c.execute('select count(*) from telemetry').fetchone()[0]);print('status 行数:',c.execute('select count(*) from status').fetchone()[0])"
echo
echo "=== 日志 ==="
tail -20 /var/log/ecr/firstboot.log 2>/dev/null
tail -20 /var/log/ecr/wifi-driver.log 2>/dev/null
