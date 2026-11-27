#!/usr/bin/env bash
# ============================================================
# ECR 机顶盒镜像 — Ubuntu 宿主机一键构建入口
#
# 用法（把整个 box_deploy 目录拷到 Ubuntu 后）：
#   cd /path/to/box_deploy
#   sudo bash ubuntu_build.sh
#
# 这一条命令会完成：
#   1. 安装依赖（qemu-user-static / binfmt-support / curl / python3 / 基础工具）
#   2. 注册 arm64 的 binfmt，使 chroot 能直接运行 aarch64 程序
#   3. 检查磁盘空间（建议 ≥ 12GB 可用）
#   4. 调用 build_image.sh：下载 Armbian 基础镜像 → 挂载 → chroot 预装 → 压缩产出 .img.gz
#   5. 打印成品路径、大小与 SHA256
#
# 产物：out/ECR-Gateway-<内核>-<日期>.img.gz + .img.gz.sha256
# ============================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log() { printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
fail() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "请用 sudo 运行：sudo bash ubuntu_build.sh"
[ -f "$HERE/build_image.sh" ] || fail "未找到 $HERE/build_image.sh，请确认在 box_deploy 目录运行"

log "步骤 1/5：安装构建依赖"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  qemu-user-static binfmt-support curl python3 \
  util-linux coreutils gzip tar dosfstools grep sed \
  || fail "依赖安装失败，请检查 apt 源与网络"

log "步骤 2/5：注册 arm64 binfmt"
if command -v update-binfmts >/dev/null 2>&1; then
  update-binfmts --enable qemu-aarch64 2>/dev/null || true
fi
command -v qemu-aarch64-static >/dev/null 2>&1 || fail "qemu-aarch64-static 未安装"
for t in curl python3 losetup mount umount chroot grep sed tar gzip sha256sum; do
  command -v "$t" >/dev/null 2>&1 || fail "缺少命令：$t"
done

log "步骤 3/5：检查磁盘空间（基础镜像约 1GB，解压 + 成品建议 ≥ 12GB）"
AVAIL_GB=$(df -BG --output=avail "$HERE" | tail -1 | tr -dc '0-9')
[ "${AVAIL_GB:-0}" -ge 12 ] || fail "可用空间仅 ${AVAIL_GB}GB，建议至少 12GB"
log "可用空间：${AVAIL_GB}GB"

log "步骤 4/5：开始构建镜像（下载 + chroot 预装，约 20-40 分钟）"
bash "$HERE/build_image.sh"

log "步骤 5/5：成品清单"
ls -lh "$HERE/out/"
echo
for f in "$HERE/out/"*.sha256; do
  [ -f "$f" ] && cat "$f"
done
log "完成。把 .img.gz 写入 U 盘启动机顶盒（Etcher/Rufus 自动解压），详见 README.md 第 3.2 节。"
