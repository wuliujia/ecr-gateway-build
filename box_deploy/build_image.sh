#!/usr/bin/env bash
# ============================================================
# ECR 机顶盒镜像定制 — 宿主机端（需要 Linux + root）
#
# 用法：
#   sudo bash build_image.sh
#
# 流程：
#   1. 从 ophub/amlogic-s9xxx-armbian 下载 bookworm arm64 镜像
#   2. 用 losetup 挂载镜像分区
#   3. 把部署文件复制进 rootfs，用 qemu-aarch64-static chroot
#   4. 在 chroot 内安装并配置 Mosquitto / Node-RED / 采集服务 /
#      RTL8188EU 驱动 / NTP / 首启动脚本
#   5. 卸载、压缩并输出 .img.gz + sha256
#
# 产物：out/ECR-Gateway-<kernel>-<日期-时分>.img.gz + .img.gz.sha256
# ============================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$HERE/config.env"

OUT_DIR="$HERE/out"
WORK_DIR="$HERE/work"
STAGE="$WORK_DIR/rootfs"
BOOT="$STAGE/boot"
LOOP=""
MNT_ROOT=0
MNT_BOOT=0
MNT_PROC=0
MNT_SYS=0
MNT_PTS=0

log() { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
fail() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

cleanup() {
  set +e
  if [ "$MNT_BOOT" = 1 ]; then umount "$BOOT" 2>/dev/null; fi
  if [ "$MNT_PTS" = 1 ]; then umount "$STAGE/dev/pts" 2>/dev/null; fi
  if [ "$MNT_SYS" = 1 ]; then umount "$STAGE/sys" 2>/dev/null; fi
  if [ "$MNT_PROC" = 1 ]; then umount "$STAGE/proc" 2>/dev/null; fi
  if [ "$MNT_ROOT" = 1 ]; then umount "$STAGE" 2>/dev/null; fi
  if [ -n "$LOOP" ]; then losetup -d "$LOOP" 2>/dev/null; fi
  set -e
}
trap cleanup EXIT

log "环境检查"
[ "$(id -u)" -eq 0 ] || fail "请用 sudo / root 运行"
for t in curl python3 sfdisk losetup mount umount chroot grep sed tar gzip sha256sum mknod; do
  command -v "$t" >/dev/null 2>&1 || fail "缺少命令：$t"
done
if ! command -v qemu-aarch64-static >/dev/null 2>&1; then
  log "安装 qemu-user-static（用于 chroot 运行 arm64）"
  apt-get update -qq
  apt-get install -y -qq qemu-user-static binfmt-support
fi

mkdir -p "$OUT_DIR" "$WORK_DIR" "$STAGE"

# ---------- 1. 定位并下载基础镜像 ----------
log "查询 ophub release 资产：$ARMBIAN_TAG / kernel $ARMBIAN_KERNEL"
API="https://api.github.com/repos/ophub/amlogic-s9xxx-armbian/releases/tags/${ARMBIAN_TAG}"
ASSET_JSON="$WORK_DIR/assets.json"
curl -fsSL --retry 3 "$API" -o "$ASSET_JSON" \
  || fail "无法访问 GitHub API，请检查网络或 ARMBIAN_TAG"

IMG_NAME=$(python3 - "$ASSET_JSON" "$ARMBIAN_KERNEL" "$DTB_NAME" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding='utf-8'))
kernel = sys.argv[2]
dtb = sys.argv[3]                      # meson-g12a-s905l3a-m401a.dtb
board = dtb.replace('meson-g12a-', '').replace('.dtb', '')   # s905l3a-m401a
assets = [a['name'] for a in data.get('assets', []) if a['name'].endswith('.img.gz')]

# 1) 板型专用镜像（最稳：出厂已带该板 DTB/U-Boot）
dedicated = [n for n in assets
             if 'bookworm' in n and board in n and kernel in n and 'amlogic' in n]
# 2) 通用 trunk 镜像（手工钉 DTB/U-Boot 已由下方 uEnv.txt 处理）
trunk = [n for n in assets
         if 'bookworm_arm64' in n and 'trunk' in n and kernel in n]

if dedicated:
    print('DEDICATED|' + sorted(dedicated)[-1])
elif trunk:
    print('TRUNK|' + sorted(trunk)[-1])
else:
    sys.exit('未找到匹配镜像（专用/通用均无），请调整 ARMBIAN_KERNEL 或 ARMBIAN_TAG')
PY
) || fail "镜像资产解析失败"
IMG_KIND="${IMG_NAME%%|*}"
IMG_NAME="${IMG_NAME#*|}"
log "选中镜像[$IMG_KIND]：$IMG_NAME"
if [ "$IMG_KIND" = "TRUNK" ]; then
  log "专用镜像在该内核版本不存在，使用通用 trunk + 手工固定 DTB/U-Boot（见 uEnv.txt）"
fi

IMG_GZ="$WORK_DIR/$IMG_NAME"
if [ ! -f "$IMG_GZ" ]; then
  URL="https://github.com/ophub/amlogic-s9xxx-armbian/releases/download/${ARMBIAN_TAG}/${IMG_NAME}"
  log "下载镜像（约 1GB，请耐心）"
  curl -fL --retry 3 --progress-bar "$URL" -o "$IMG_GZ" \
    || fail "镜像下载失败"
else
  log "复用已下载镜像：$IMG_GZ"
fi

IMG_FILE="${IMG_GZ%.gz}"
if [ ! -f "$IMG_FILE" ]; then
  log "解压镜像"
  gzip -dkf "$IMG_GZ"
fi

# ---------- 2. 挂载镜像分区 ----------
log "按分区表偏移挂载 rootfs（不依赖 loop 分区节点）"
# GitHub Actions runner 上 losetup -fP 偶发扫描不出 p1/p2，
# 表现为 mount(2) system call failed: No such file or directory。
# 改为从分区表读出起始扇区并用 offset 直接映射，行为确定、与 runner 无关。
part_offset() {  # 1=BOOT(FAT), 2=rootfs(ext4)
  sfdisk --json "$IMG_FILE" 2>/dev/null | python3 -c "
import sys, json
d = json.load(sys.stdin)['partitiontable']
p = d['partitions'][int(sys.argv[1]) - 1]
print(p['start'] * d.get('sectorsize', 512))
" "$1"
}
ROOT_OFF=$(part_offset 2) || fail "读取 rootfs 分区偏移失败"
BOOT_OFF=$(part_offset 1) || true
[ -n "$ROOT_OFF" ] || fail "rootfs 分区偏移为空"
LOOP=$(losetup -o "$ROOT_OFF" -f --show "$IMG_FILE") || fail "losetup 失败"
[ -n "$LOOP" ] || fail "losetup 失败"
# ophub 镜像：p1=BOOT(FAT), p2=rootfs(ext4)
mount "$LOOP" "$STAGE" || fail "挂载 rootfs 失败，分区布局可能不同"
MNT_ROOT=1
mkdir -p "$BOOT"
if [ -n "${BOOT_OFF:-}" ] && mount -o loop,offset="$BOOT_OFF" "$IMG_FILE" "$BOOT" 2>/dev/null; then
  MNT_BOOT=1
  # ---------- 固定 UNT403A 启动参数 ----------
  # ophub 镜像默认多 DTB 自适应；这里把 FDT/UBOOT 钉死为已确认版型，
  # 避免开机选错 DTB 导致黑屏或网卡不可用。
  UENV="$BOOT/uEnv.txt"
  if [ -f "$UENV" ]; then
    log "固定启动参数：FDT=$DTB_NAME  UBOOT=$U_BOOT"
    if grep -q '^FDT=' "$UENV"; then
      sed -i "s|^FDT=.*|FDT=/dtb/amlogic/${DTB_NAME}|" "$UENV"
    else
      echo "FDT=/dtb/amlogic/${DTB_NAME}" >> "$UENV"
    fi
    if grep -q '^UBOOT=' "$UENV"; then
      sed -i "s|^UBOOT=.*|UBOOT=/${U_BOOT}|" "$UENV"
    else
      echo "UBOOT=/${U_BOOT}" >> "$UENV"
    fi
  else
    log "警告：未找到 $UENV，跳过 DTB 固定（镜像可能用其它启动布局）"
  fi
else
  log "警告：BOOT 分区挂载失败，跳过 DTB 固定（不影响软件预装）"
fi

# ---------- 3. 复制部署文件进镜像 ----------
log "注入部署脚本与配置"
PROV_DIR="$STAGE/root/ecr-provision"
mkdir -p "$PROV_DIR/files"
cp "$HERE/config.env" "$PROV_DIR/config.env"
cp "$HERE/provision_inside.sh" "$PROV_DIR/provision_inside.sh"
cp "$HERE/firstboot.sh" "$PROV_DIR/firstboot.sh"
cp "$HERE/files/"* "$PROV_DIR/files/"
chmod +x "$PROV_DIR/provision_inside.sh" "$PROV_DIR/firstboot.sh" "$PROV_DIR/files/"*.sh 2>/dev/null || true

cp /usr/bin/qemu-aarch64-static "$STAGE/usr/bin/qemu-aarch64-static"

# DNS for chroot
# 基础镜像里 /etc/resolv.conf 常是符号链接；若指向宿主机绝对路径，
# 直接 cp 会报 "are the same file"（GitHub Actions runner 上实测失败）。
# 先记录原状态 -> 移除目标 -> 写入宿主机 DNS -> chroot 结束后原样恢复。
mkdir -p "$STAGE/etc"
RESOLV_LINK="$WORK_DIR/resolv.conf.link"
RESOLV_BAK="$WORK_DIR/resolv.conf.bak"
rm -f "$RESOLV_LINK" "$RESOLV_BAK"
if [ -L "$STAGE/etc/resolv.conf" ]; then
  readlink "$STAGE/etc/resolv.conf" > "$RESOLV_LINK"
  rm -f "$STAGE/etc/resolv.conf"
elif [ -f "$STAGE/etc/resolv.conf" ]; then
  cp -a "$STAGE/etc/resolv.conf" "$RESOLV_BAK"
fi
cp --remove-destination /etc/resolv.conf "$STAGE/etc/resolv.conf"

# ---------- 3.5 修复 chroot 内的基础设备节点 ----------
# ophub 镜像打包后 /dev/null 等设备节点常退化成普通文件。实测在 Actions 上会导致：
#   apt-key: cannot create /dev/null: Permission denied
#   E: gpgv ... neither seems installed  ->  apt update 拿到过期索引
#   E: Failed to fetch .../chromium_..._arm64.deb 404 -> 图形桌面安装失败
# 因此强制把关键节点重建为字符设备，并挂载 proc/sys/devpts。
log "修复 chroot /dev 设备节点并挂载虚拟文件系统"
mkdir -p "$STAGE/proc" "$STAGE/sys" "$STAGE/dev/pts"
mkdev() {  # name type major minor mode
  local d="$STAGE/dev/$1"
  if [ ! -c "$d" ] && [ ! -b "$d" ]; then
    rm -f "$d"
    mknod -m "$5" "$d" "$2" "$3" "$4" || fail "创建 $d 失败"
  fi
}
mkdev null    c 1 3 666
mkdev zero    c 1 5 666
mkdev random  c 1 8 666
mkdev urandom c 1 9 666
mkdev tty     c 5 0 666
mkdev ptmx    c 5 2 666
if mount -t proc   proc   "$STAGE/proc";    then MNT_PROC=1; else log "警告：proc 挂载失败"; fi
if mount -t sysfs  sysfs  "$STAGE/sys";     then MNT_SYS=1;  else log "警告：sysfs 挂载失败"; fi
if mount -t devpts devpts "$STAGE/dev/pts"; then MNT_PTS=1;  else log "警告：devpts 挂载失败"; fi

# ---------- 4. chroot 内安装全部环境与软件 ----------
log "在 chroot 内安装并配置（这一步耗时最长）"
chroot "$STAGE" /usr/bin/qemu-aarch64-static /bin/bash \
  /root/ecr-provision/provision_inside.sh \
  || fail "chroot 预装失败，请查看上方日志"

# 恢复镜像自身的 resolv.conf（符号链接或普通文件，按原样还原）
rm -f "$STAGE/etc/resolv.conf"
if [ -f "$RESOLV_LINK" ]; then
  ln -s "$(cat "$RESOLV_LINK")" "$STAGE/etc/resolv.conf"
elif [ -f "$RESOLV_BAK" ]; then
  cp -a "$RESOLV_BAK" "$STAGE/etc/resolv.conf"
fi
rm -f "$STAGE/usr/bin/qemu-aarch64-static"

# ---------- 4.5 镜像内容自检（不信日志，只信文件） ----------
# 只要在镜像里少了任何一个关键组件，就当场失败，绝不产出"看起来成功"的残次镜像。
log "镜像内容自检"
[ -f "$STAGE/etc/systemd/system/nodered.service" ] || fail "缺少 Node-RED systemd unit"
grep -q '^ExecStart=.*node-red' "$STAGE/etc/systemd/system/nodered.service" \
  || fail "Node-RED unit 的 ExecStart 异常"
[ -f "$STAGE/usr/local/bin/ecr_collector.py" ]     || fail "缺少采集与 Web 面板服务"
[ -f "$STAGE/root/.node-red/flows.json" ]          || fail "缺少 Node-RED flow.json"
[ -f "$STAGE/etc/mosquitto/mosquitto.conf" ]       || fail "缺少 Mosquitto 配置"
if [ "${ENABLE_DESKTOP:-no}" = "yes" ]; then
  [ -x "$STAGE/usr/bin/chromium" ]                 || fail "缺少 Chromium（HDMI 面板无法显示）"
  [ -f "$STAGE/etc/lightdm/lightdm.conf" ]        || fail "缺少 LightDM 自动登录配置"
  readlink "$STAGE/etc/systemd/system/default.target" | grep -q 'graphical.target' \
    || fail "默认启动目标未切到 graphical.target"
  [ -f "$STAGE/usr/local/bin/ecr-open-editor" ]   || fail "缺少 Node-RED 编辑器桌面入口"
else
  log "ENABLE_DESKTOP=no：跳过图形组件检查（纯命令行镜像）"
fi
log "自检通过"

# ---------- 5. 卸载并输出成品 ----------
log "卸载并生成校验值"
if [ "$MNT_BOOT" = 1 ]; then umount "$BOOT"; MNT_BOOT=0; fi
if [ "$MNT_PTS" = 1 ]; then umount "$STAGE/dev/pts"; MNT_PTS=0; fi
if [ "$MNT_SYS" = 1 ]; then umount "$STAGE/sys"; MNT_SYS=0; fi
if [ "$MNT_PROC" = 1 ]; then umount "$STAGE/proc"; MNT_PROC=0; fi
umount "$STAGE"; MNT_ROOT=0
losetup -d "$LOOP"; LOOP=""

# 带时分：同一天多次重建也不会覆盖上一次归档固件（主线要求每次定稿独立留档）
FINAL="$OUT_DIR/ECR-Gateway-${ARMBIAN_KERNEL}-$(date +%Y%m%d-%H%M).img"
mv -f "$IMG_FILE" "$FINAL"

# 关键：GitHub Release 单资产上限 2GB，裸 .img 常有 4-8GB，必须先压缩。
# gzip 默认删除源文件，压缩后只留 .img.gz，也省 GitHub Actions 磁盘。
# 工作流的 `gh release create ... *.img.gz *.sha256` 依赖这个产物名。
log "压缩成品镜像（产出 .img.gz，约数分钟）"
gzip -6 -f "$FINAL"
FINAL_GZ="${FINAL}.gz"
( cd "$OUT_DIR" && sha256sum "$(basename "$FINAL_GZ")" > "$(basename "$FINAL_GZ").sha256" )

log "完成：$FINAL_GZ"
cat "${FINAL_GZ}.sha256"
log "写盘：Windows 用 balenaEtcher/Rufus（支持 .gz 自动解压）；Linux 用 gunzip -c ${FINAL_GZ} | dd of=/dev/sdX bs=4M status=progress"
log "首次从 USB 启动后，在盒子上执行 armbian-install 写入 eMMC（详见 README）"
