#!/usr/bin/env bash
# ============================================================
#  install-bitland.sh — 安装补丁后的 bitland_mifs_wmi 驱动
#                       (直接编译覆盖方式, 非 DKMS)
# ------------------------------------------------------------
#  补丁解决两个问题:
#   1) 切换 performance 档时被 AC 电源类型检查拒绝 (-EOPNOTSUPP)
#      -> 新增 ignore_ac_check=1 参数跳过该检查;
#   2) 驱动暴露了 power-profiles-daemon 不认识的 balanced-performance
#      第 4 档, 导致 daemon 状态异常、点"性能"静默失败
#      -> 只保留 low-power/balanced/performance 3 个标准档。
#
#  本脚本会: 编译补丁模块 -> 备份并替换内核原模块 ->
#            写入 modprobe 参数 ignore_ac_check=1 -> 重载模块 ->
#            重启 power-profiles-daemon。
#
#  提示: 推荐使用 DKMS 方式(内核升级自动重编): sudo bash install-dkms.sh
#  用法:  sudo bash install-bitland.sh
# ============================================================
set -euo pipefail

# ---------- 常量 ----------
KVER="$(uname -r)"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOD_NAME="bitland_mifs_wmi"
MOD_FILE="bitland_mifs_wmi.ko"
KDIR="/lib/modules/$KVER"
DEST="$KDIR/kernel/drivers/platform/x86"
CONF="/etc/modprobe.d/bitland-mifs-wmi.conf"

G='\033[0;32m'; Y='\033[0;33m'; R='\033[0;31m'; B='\033[0;34m'; N='\033[0m'
ok(){ echo -e "  ${G}[ok]${N} $*"; }
warn(){ echo -e "  ${Y}>>>${N} $*"; }
err(){ echo -e "  ${R}[err]${N} $*"; }
info(){ echo -e "  ${B}[..]${N} $*"; }

# ---------- 权限 ----------
if [[ $EUID -ne 0 ]]; then
  err "需要 root 权限: sudo bash $0"
  exit 1
fi

cd "$SRC_DIR"

# ---------- 工具检查 ----------
for t in make clang ld.lld llvm-ar zstd; do
  command -v "$t" >/dev/null 2>&1 || { err "缺少工具: $t"; exit 1; }
done

# ---------- 1) 编译 ----------
info "编译补丁模块 (内核 $KVER, LLVM=1)..."
make LLVM=1
[[ -f "$MOD_FILE" ]] || { err "编译失败, 未生成 $MOD_FILE"; exit 1; }
ok "编译完成: $MOD_FILE"

# ---------- 2) 定位并备份原模块 ----------
ORIG=""
for p in "$DEST/bitland-mifs-wmi.ko.zst" "$DEST/bitland-mifs-wmi.ko.xz" "$DEST/bitland-mifs-wmi.ko"; do
  [[ -f "$p" ]] && { ORIG="$p"; break; }
done

if [[ -z "$ORIG" ]]; then
  warn "未找到内核原模块 (可能已内建), 将直接安装到 $DEST"
else
  if [[ ! -f "$ORIG.bak" ]]; then
    cp -v "$ORIG" "$ORIG.bak"
    ok "已备份原模块 -> $ORIG.bak"
  else
    warn "备份已存在, 跳过: $ORIG.bak"
  fi
fi

# ---------- 3) 压缩并安装 ----------
info "安装模块到 $DEST ..."
zstd -f -q "$MOD_FILE" -o "$DEST/bitland-mifs-wmi.ko.zst"
ok "已写入 $DEST/bitland-mifs-wmi.ko.zst"

# ---------- 4) 刷新模块依赖 ----------
info "运行 depmod $KVER ..."
depmod "$KVER"
ok "depmod 完成"

# ---------- 5) 写入 modprobe 参数 ----------
info "写入 modprobe 参数: $CONF"
echo "options $MOD_NAME ignore_ac_check=1" > "$CONF"
ok "$CONF 内容: $(cat "$CONF")"

# ---------- 6) 停 daemon 并重载模块 ----------
info "停止 power-profiles-daemon ..."
systemctl stop power-profiles-daemon.service 2>/dev/null && ok "daemon 已停止" || warn "daemon 未运行"

info "卸载旧模块 (如已加载)..."
modprobe -r "$MOD_NAME" 2>/dev/null && ok "已卸载" || warn "旧模块未加载或无法卸载"

info "加载新模块 $MOD_NAME (ignore_ac_check=1)..."
modprobe "$MOD_NAME"
ok "模块已加载"

# ---------- 7) 启动 power-profiles-daemon ----------
info "启动 power-profiles-daemon ..."
systemctl start power-profiles-daemon.service 2>/dev/null && ok "daemon 已启动" || warn "daemon 启动失败"

# ---------- 8) 验证 ----------
echo
echo "=== 验证结果 ==="
modinfo "$MOD_NAME" 2>/dev/null | grep -E 'filename|parm' || true
echo
if [[ -r /sys/module/$MOD_NAME/parameters/ignore_ac_check ]]; then
  echo "  ignore_ac_check = $(cat /sys/module/$MOD_NAME/parameters/ignore_ac_check)"
fi
if [[ -r /sys/firmware/acpi/platform_profile_choices ]]; then
  echo "  platform_profile 可选: $(cat /sys/firmware/acpi/platform_profile_choices)"
fi

echo
echo -e "${G}>>> 安装完成.${N} 现在可以尝试:"
echo -e "    ${B}powerprofilesctl set performance${N}  (或直接在桌面 UI 点'性能')"
echo -e "    若 UI 仍无法切换, 运行: ${B}sudo bash $SRC_DIR/fix_power.sh doctor${N}"
echo
echo "  提示: 内核升级后需重新执行本脚本重新编译安装。"