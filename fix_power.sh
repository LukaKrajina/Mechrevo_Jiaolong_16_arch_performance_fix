#!/usr/bin/env bash
# ============================================================
#  fix_power.sh  —  蛟龙16 (RTX 3070 Ti / AMD Radeon 680M)
#                   CachyOS + Niri  · 电源性能一键修复
# ------------------------------------------------------------
#  功能:
#    status            查看当前电源/性能档位
#    performance       切到 性能/狂暴 档 (游戏/渲染)
#    balanced          切到 平衡 档 (默认/日常)
#    low-power         切到 低功耗 档 (省电)
#    balanced-performance  切到 均衡性能 档
#    drivers           检测/尝试加载社区平台驱动模块
#    ec-status         读取 EC 当前性能模式寄存器 (FED50751)
#    doctor            完整诊断 (定位性能档被 AC 检查拒绝的原因)
#    --game "CMD"      以性能档运行 CMD, 结束后自动恢复
# ============================================================
set -u

# ---------- 路径常量 ----------
PP=/sys/firmware/acpi/platform_profile
PP_C=/sys/firmware/acpi/platform_profile_choices
PD=/sys/class/platform-profile
GOV="/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"
EPP="/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference"
DRV="/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver"
EC_IO="/sys/kernel/debug/ec/ec0/io"
EC_REG="FED50751"

# ---------- 颜色 ----------
if [[ -t 1 ]]; then
  G='\033[0;32m'; Y='\033[0;33m'; R='\033[0;31m'; B='\033[0;34m'; N='\033[0m'
else
  G=""; Y=""; R=""; B=""; N=""
fi
ok(){ echo -e "  ${G}[ok]${N} $*"; }
warn(){ echo -e "  ${Y}>>>${N} $*"; }
err(){ echo -e "  ${R}[err]${N} $*"; }
info(){ echo -e "  ${B}[..]${N} $*"; }

# ---------- 权限检查 ----------
need_root(){
  if [[ $EUID -ne 0 ]]; then
    err "此操作需要 root 权限, 请使用: sudo bash $0 $*"
    exit 1
  fi
}

# ---------- debugfs 确保挂载 ----------
ensure_debugfs(){
  if [[ ! -d /sys/kernel/debug ]] || ! mountpoint -q /sys/kernel/debug 2>/dev/null; then
    info "debugfs 未挂载, 尝试挂载..."
    if mount -t debugfs none /sys/kernel/debug 2>/dev/null; then
      ok "debugfs 已挂载到 /sys/kernel/debug"
    else
      warn "debugfs 挂载失败 (需 root 权限)"
      return 1
    fi
  fi
  return 0
}

# ---------- powerprofilesctl 映射 ----------
pp_for(){
  case "$1" in
    performance)          echo "performance" ;;
    balanced-performance) echo "balanced" ;;
    balanced)             echo "balanced" ;;
    low-power)            echo "power-saver" ;;
    *)                    echo "" ;;
  esac
}

# ---------- 读取 EC 寄存器 (单字节) ----------
ec_read(){
  local reg="$1"
  ensure_debugfs || return 1
  [[ -r "$EC_IO" ]] || return 1
  # ec_io 为线性映射: 偏移 = 寄存器地址 - 0xFED50000
  local off=$(( 16#${reg#FED} - 16#50000 ))
  local val
  val=$(dd if="$EC_IO" bs=1 count=1 skip=$off 2>/dev/null | od -An -t u1 | tr -d ' ')
  [[ -n "$val" ]] && echo "$val" || return 1
} 2>/dev/null

# ---------- 写入 EC 寄存器 (单字节) ----------
ec_write(){
  local reg="$1" val="$2"
  ensure_debugfs || return 1
  [[ -w "$EC_IO" ]] || { warn "EC 调试接口不可写: $EC_IO"; return 1; }
  local off=$(( 16#${reg#FED} - 16#50000 ))
  printf "\\$(printf '%03o' "$val")" | dd of="$EC_IO" bs=1 count=1 seek=$off 2>/dev/null
}

# ---------- EC 寄存器值 -> 档位名 ----------
ec_val_to_mode(){
  case "$1" in
    16) echo "狂暴 (performance)" ;;
    0)  echo "均衡 (balanced)" ;;
    160|"0xa0"|"a0") echo "办公 (low-power)" ;;
    *)  echo "未知 ($1)" ;;
  esac
}

# ---------- 状态打印 ----------
cmd_status(){
  echo "=== fix_power 状态 (蛟龙16 / amd-pstate-epp) ==="
  if [[ -r $PP ]]; then
    echo "platform_profile  当前: $(cat "$PP")"
  else echo "platform_profile  当前: <不可用>"; fi
  [[ -r $PP_C ]] && echo "platform_profile  可选: $(cat "$PP_C")"
  if [[ -d $PD ]]; then
    local hname; hname=$(cat "$PD"/*/name 2>/dev/null | head -1)
    [[ -n "$hname" ]] && echo "platform_profile handler: $hname"
  fi
  if command -v powerprofilesctl >/dev/null 2>&1; then
    echo "powerprofilesctl: $(powerprofilesctl get 2>/dev/null || echo '<不可用>')"
  fi
  [[ -r $DRV ]] && echo "scaling_driver:   $(cat "$DRV")"
  [[ -r $GOV ]] && echo "scaling_governor: $(cat "$GOV")"
  [[ -r $EPP ]] && echo "EPP preference:   $(cat "$EPP")"
  # EC 当前档位
  local ecv; ecv=$(ec_read "$EC_REG")
  if [[ -n "$ecv" ]]; then
    echo "EC[$EC_REG]:       $(ec_val_to_mode "$ecv")  (raw=0x$(printf '%02x' "$ecv"))"
  else
    info "EC[$EC_REG]: 读取不可用 (debugfs 未挂载或非 root)"
  fi
}

# ---------- 驱动检测 ----------
cmd_drivers(){
  echo "=== 社区平台驱动检测 (mechrevo-drivers-dkms) ==="
  local mods=(bitland_mifs_wmi uniwill_wmi clevo_acpi tuxedo_io tuxedo_keyboard)
  local found=0
  for m in "${mods[@]}"; do
    if lsmod 2>/dev/null | grep -qw "$m"; then
      ok "模块已加载: $m"; found=1
    fi
  done
  if [[ $found -eq 0 ]]; then
    info "未检测到 uniwill_wmi/clevo_acpi/tuxedo_io 等社区模块"
    info "这些模块由 AUR 包 mechrevo-drivers-dkms 提供"
  fi
  if [[ -d $PD ]]; then
    ok "platform-profile handler 已注册: $(cat "$PD"/*/name 2>/dev/null || echo '(unknown)')"
  else
    warn "未注册 platform-profile handler (加载驱动后会出现)"
  fi
  echo "--- 尝试加载可用模块 ---"
  for m in "${mods[@]}"; do
    modprobe "$m" 2>/dev/null && ok "modprobe $m 成功" || info "modprobe $m 跳过(模块不存在)"
  done
  echo "--- 安装建议 ---"
  echo "  yay -S mechrevo-drivers-dkms"
  echo "  sudo modprobe uniwill_wmi"
  echo "  sudo systemctl restart power-profiles-daemon.service"
}

# ---------- 核心: 切换档位 ----------
# 用法: set_mode <platform_profile值> <EPP值> <governor> [描述]
set_mode(){
  local target="$1" eppv="$2" gov="$3" desc="$4"
  need_root "$1"

  local did_pp=0 did_ppd=0 did_epp=0 did_gov=0

  # 1) platform_profile
  if [[ -w $PP ]]; then
    if echo "$target" > "$PP" 2>/dev/null; then
      did_pp=1
      ok "platform_profile = $target"
    else
      warn "platform_profile 写入被拒绝 (target=$target)"
      if [[ "$target" == "performance" || "$target" == "balanced-performance" ]]; then
        warn "性能档被拒通常是 bitland_mifs_wmi 的 AC 电源类型检查 (-EOPNOTSUPP) 所致。"
        warn "处理: (1) 确认用原装圆形 DC 适配器(非 USB-C)供电;  (2) 安装补丁: sudo bash install-bitland.sh"
        warn "诊断: sudo bash $0 doctor"
      fi
    fi
  else
    warn "platform_profile 接口不可写: $PP"
  fi

  # 2) powerprofilesctl
  local ppd; ppd=$(pp_for "$target")
  if command -v powerprofilesctl >/dev/null 2>&1 && [[ -n "$ppd" ]]; then
    if powerprofilesctl set "$ppd" 2>/dev/null; then
      did_ppd=1
      ok "powerprofilesctl  = $ppd"
    else
      info "powerprofilesctl set $ppd 跳过"
    fi
  fi

  # 3) EPP
  if [[ -w $EPP ]]; then
    if echo "$eppv" > "$EPP" 2>/dev/null; then
      did_epp=1
      ok "EPP preference   = $eppv (amd-pstate-epp)"
    fi
  fi

  # 4) governor
  if [[ -w $GOV ]]; then
    # amd-pstate-epp 推荐: 性能档 performance, 其余 powersave
    local gset="$gov"
    if [[ "$gset" != "performance" ]]; then
      # 非性能档: 若当前驱动是 amd-pstate-epp, 用 powersave 让其以 EPP 自主决策
      gset="powersave"
    fi
    if echo "$gset" > "$GOV" 2>/dev/null; then
      did_gov=1
      ok "scaling_governor = $gset"
    fi
  fi

  # 5) 校验 platform_profile 是否真正生效
  if [[ -r $PP ]]; then
    local cur; cur=$(cat "$PP")
    if [[ "$cur" != "$target" ]]; then
      warn "platform_profile 回读为 '$cur' (请求 '$target')."
      warn "EC 可能未接受该档位; 尝试直接写 EC 寄存器强制..."
      ec_force "$target"
    else
      ok "platform_profile 回读确认 = $target"
    fi
  fi

  echo ">>> 已切到 $desc. ${B}适合游戏/渲染.${N}"
}

# ---------- EC 强制写 (按档位) ----------
ec_force(){
  local target="$1"
  local want_val
  case "$target" in
    performance)          want_val=16 ;;   # 0x10 狂暴
    balanced-performance) want_val=0 ;;    # 0x00 均衡
    balanced)             want_val=0 ;;    # 0x00 均衡
    low-power)            want_val=160 ;;   # 0xa0 办公
    *) return 0 ;;
  esac
  ensure_debugfs || return 0
  if [[ ! -w "$EC_IO" ]]; then
    warn "EC 调试接口不可写: $EC_IO"
    warn "请确保: (1) sudo 运行  (2) debugfs 已挂载  (3) 内核支持 EC 调试"
    return 0
  fi
  info "正在写 EC 寄存器 $EC_REG=0x$(printf '%02x' "$want_val") ..."
  ec_write "$EC_REG" "$want_val"
  # 回读校验
  local got; got=$(ec_read "$EC_REG" 2>/dev/null)
  if [[ -n "$got" ]]; then
    if [[ "$got" == "$want_val" ]]; then
      ok "EC[$EC_REG] 强制写入成功 -> $(ec_val_to_mode "$got")"
    else
      warn "EC[$EC_REG] 回读=0x$(printf '%02x' "$got") (期望 0x$(printf '%02x' "$want_val"))"
      warn "写未生效; 请确认 BIOS 性能键已设为'狂暴'后重启, 或安装 mechrevo-drivers-dkms"
    fi
  fi
}

# ---------- EC 状态 ----------
cmd_ec_status(){
  echo "=== EC 性能模式寄存器状态 ($EC_REG) ==="
  ensure_debugfs || return 0
  if [[ ! -r "$EC_IO" ]]; then
    warn "EC 调试接口不可读: $EC_IO"
    info "请确认: (1) 以 root 运行  (2) debugfs 已挂载 (sudo mount -t debugfs none /sys/kernel/debug)"
    return 0
  fi
  local ecv; ecv=$(ec_read "$EC_REG")
  if [[ -n "$ecv" ]]; then
    ok "EC[$EC_REG] raw = 0x$(printf '%02x' "$ecv") -> $(ec_val_to_mode "$ecv")"
    echo "  映射: 0xa0=办公 | 0x00=均衡 | 0x10=狂暴"
  else
    warn "读取 EC[$EC_REG] 失败 (接口不可读或偏移越界)"
  fi
}

# ---------- 完整诊断 ----------
cmd_doctor(){
  echo "=== fix_power 完整诊断 (doctor) ==="
  echo

  echo "[1] 内核与 CPU 驱动"
  echo "  uname          : $(uname -r)"
  [[ -r $DRV ]] && echo "  scaling_driver : $(cat "$DRV")"
  [[ -r $GOV ]] && echo "  governor       : $(cat "$GOV")"
  [[ -r $EPP ]] && echo "  EPP            : $(cat "$EPP")"
  echo

  echo "[2] platform_profile 接口"
  [[ -r $PP ]] && echo "  当前: $(cat "$PP")" || echo "  当前: <不可用>"
  [[ -r $PP_C ]] && echo "  可选: $(cat "$PP_C")"
  if [[ -r $PP_C ]] && grep -qw "balanced-performance" "$PP_C" 2>/dev/null; then
    warn "choices 仍含 balanced-performance — 会导致 daemon 状态异常(点'性能'静默失败)"
    echo "  解决: 安装补丁模块去掉该档 — sudo bash install-dkms.sh (或 install-bitland.sh)"
  fi
  if [[ -d $PD ]]; then
    echo "  handler: $(cat "$PD"/*/name 2>/dev/null | head -1)"
  fi
  echo

  echo "[3] 供电状态"
  local d n t o s
  for d in /sys/class/power_supply/*/; do
    n=$(basename "$d")
    t=$(cat "$d/type" 2>/dev/null)
    o=$(cat "$d/online" 2>/dev/null)
    s=$(cat "$d/status" 2>/dev/null)
    echo "  [$n] type=$t online=$o status=$s"
  done
  echo

  echo "[4] bitland_mifs_wmi AC 检查绕过能力"
  if [[ -r /sys/module/bitland_mifs_wmi/parameters/ignore_ac_check ]]; then
    local v; v=$(cat /sys/module/bitland_mifs_wmi/parameters/ignore_ac_check)
    echo "  ignore_ac_check 参数存在, 当前值 = $v"
    if [[ "$v" == "Y" || "$v" == "1" ]]; then
      ok "已启用绕过 (AC 检查被跳过), 性能档应可切换"
    else
      warn "参数存在但未启用 (值=$v), 性能档仍会被 AC 检查拒绝"
      echo "  解决:"
      echo "    echo 'options bitland_mifs_wmi ignore_ac_check=1' | sudo tee /etc/modprobe.d/bitland-mifs-wmi.conf"
      echo "    sudo modprobe -r bitland_mifs_wmi && sudo modprobe bitland_mifs_wmi"
    fi
  else
    warn "当前模块没有 ignore_ac_check 参数 (未打补丁的原版驱动)"
    echo "  判定: 切换到 performance 会被 AC 电源类型检查拒绝 (-EOPNOTSUPP)。"
    echo "  解决: 运行同目录的 install-bitland.sh 安装补丁模块。"
  fi
  echo

  echo "[5] 实测切换到 performance"
  if command -v powerprofilesctl >/dev/null 2>&1; then
    local out; out=$(powerprofilesctl set performance 2>&1)
    if [[ $? -eq 0 ]]; then
      ok "performance 切换成功! 当前: $(powerprofilesctl get 2>/dev/null)"
    else
      err "performance 切换失败:"
      echo "  $out"
      echo
      if echo "$out" | grep -q "Operation not supported"; then
        echo "  >>> 判定: AC 电源类型检查拒绝了 performance 档 (需圆形 DC 供电或打补丁绕过)。"
      fi
    fi
  fi
}

# ---------- 游戏包装器 ----------
cmd_game(){
  need_root "--game"
  local cmd="$*"
  [[ -z "$cmd" ]] && { err "--game 需要跟一个命令, 如: $0 --game \"steam\""; exit 1; }
  info "游戏模式: 先切到 performance, 再运行: $cmd"
  set_mode performance performance performance "性能/狂暴 档(performance)"
  echo "--- 启动程序 ---"
  eval "$cmd"
  local rc=$?
  echo "--- 程序结束 (exit=$rc), 恢复 balanced ---"
  set_mode balanced balance_performance powersave "平衡 档(balanced)"
  exit $rc
}

# ---------- 入口 ----------
main(){
  local act="${1:-status}"
  shift || true
  case "$act" in
    status)                cmd_status ;;
    performance)           set_mode performance performance performance "性能/狂暴 档(performance)" ;;
    balanced)              set_mode balanced balance_performance powersave "平衡 档(balanced)" ;;
    low-power)             set_mode low-power power balance_performance powersave "低功耗 档(low-power)" ;;
    balanced-performance)  set_mode balanced-performance balance_performance powersave "均衡性能 档(balanced-performance)" ;;
    drivers)               cmd_drivers ;;
    ec-status)             cmd_ec_status ;;
    doctor)                cmd_doctor ;;
    --game)                cmd_game "$@" ;;
    -h|--help|help)        sed -n '2,16p' "$0" ;;
    *) err "未知参数: $act"; sed -n '2,16p' "$0"; exit 1 ;;
  esac
}

main "$@"
