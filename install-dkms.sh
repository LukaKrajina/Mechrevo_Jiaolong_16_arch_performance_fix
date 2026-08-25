#!/usr/bin/env bash
# ============================================================
#  install-dkms.sh — 以 DKMS 方式安装补丁后的 bitland_mifs_wmi
# ------------------------------------------------------------
#  补丁作用:
#    1) ignore_ac_check 参数 — 跳过 AC 电源类型检查, 使 performance
#       档在任意电源(含 USB-C)下可切换;
#    2) 只暴露 3 个标准 platform_profile 档 (去掉 balanced-performance),
#       修复 power-profiles-daemon 因不识别该档而导致的
#       "set performance 静默失败" 问题。
#
#  DKMS 优点: 内核升级后自动重新编译安装 (AUTOINSTALL=yes)。
#
#  用法:  sudo bash install-dkms.sh
# ============================================================
set -euo pipefail

G='\033[0;32m'; Y='\033[0;33m'; R='\033[0;31m'; B='\033[0;34m'; N='\033[0m'
ok(){ echo -e "  ${G}[ok]${N} $*"; }
warn(){ echo -e "  ${Y}>>>${N} $*"; }
err(){ echo -e "  ${R}[err]${N} $*"; }
info(){ echo -e "  ${B}[..]${N} $*"; }

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DKMS_SRC="$SRC_DIR/bitland-mifs-wmi-dkms"
PKG_NAME="bitland-mifs-wmi"
PKG_VER="1.0"
MOD_NAME="bitland_mifs_wmi"
CONF="/etc/modprobe.d/bitland-mifs-wmi.conf"
DST="/usr/src/${PKG_NAME}-${PKG_VER}"

if [[ $EUID -ne 0 ]]; then
  err "需要 root 权限: sudo bash $0"
  exit 1
fi

for t in dkms modprobe depmod zstd; do
  command -v "$t" >/dev/null 2>&1 || { err "缺少工具: $t"; exit 1; }
done

[[ -f "$DKMS_SRC/dkms.conf" ]] || { err "找不到 DKMS 源: $DKMS_SRC"; exit 1; }

# ---------- 1) 复制 DKMS 源 ----------
info "复制 DKMS 源到 $DST ..."
rm -rf "$DST"
mkdir -p "$DST"
cp -v "$DKMS_SRC/dkms.conf" "$DKMS_SRC/Makefile" "$DKMS_SRC/bitland-mifs-wmi.c" "$DST/"
ok "DKMS 源已就位"

# ---------- 2) dkms add / build / install ----------
# 无条件清理旧残留: "added"(未 build) 状态下 dkms remove 会静默失败,
# 直接 rm 目录最可靠。
info "清理旧 DKMS 残留 ..."
dkms remove "$PKG_NAME/$PKG_VER" --all 2>/dev/null || true
rm -rf "/var/lib/dkms/${PKG_NAME}"
ok "旧残留已清理"

info "dkms add ..."
dkms add "$PKG_NAME/$PKG_VER"

info "dkms build (LLVM=1, 内核 $(uname -r)) ..."
dkms build "$PKG_NAME/$PKG_VER"

info "dkms install ..."
dkms install "$PKG_NAME/$PKG_VER"

# ---------- 3) modprobe 参数 ----------
info "写入 modprobe 参数: $CONF"
echo "options $MOD_NAME ignore_ac_check=1" > "$CONF"
ok "$CONF 内容: $(cat "$CONF")"

# ---------- 4) 重载模块 ----------
info "停止 power-profiles-daemon ..."
systemctl stop power-profiles-daemon.service 2>/dev/null && ok "已停止" || warn "未运行"

info "卸载旧模块 ..."
modprobe -r "$MOD_NAME" 2>/dev/null && ok "已卸载" || warn "旧模块未加载"

info "加载新模块 $MOD_NAME (ignore_ac_check=1) ..."
modprobe "$MOD_NAME"
ok "模块已加载"

info "启动 power-profiles-daemon ..."
systemctl start power-profiles-daemon.service 2>/dev/null && ok "已启动" || warn "启动失败"

# ---------- 5) 验证 ----------
echo
echo "=== 验证结果 ==="
echo "  ignore_ac_check = $(cat /sys/module/$MOD_NAME/parameters/ignore_ac_check 2>/dev/null || echo 'N/A')"
echo "  platform_profile choices = $(cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null || echo 'N/A')"
echo "  platform_profile 当前    = $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo 'N/A')"
echo
echo -e "${G}>>> 安装完成.${N} 现在:"
echo -e "    ${B}powerprofilesctl set performance${N}  或直接在桌面 UI 点'性能'"
echo -e "    若 UI 仍异常, 运行: ${B}sudo bash $SRC_DIR/fix_power.sh doctor${N}"
echo
echo "  提示: DKMS 会在内核升级后自动重编译 (AUTOINSTALL=yes)。"
echo "        手动重编: sudo dkms build ${PKG_NAME}/${PKG_VER} -k \$(uname -r)"