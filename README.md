# 蛟龙16 电源性能档修复

> Mechrevo 蛟龙16（RTX 3070 Ti / AMD Radeon 680M）+ CachyOS + Niri + Noctalia
> 解决桌面 UI「性能」档无法切换的问题。

## 背景

蛟龙16 使用 Bitland EC 控制器，内核主线驱动 `bitland_mifs_wmi` 通过标准的
`platform_profile` 接口暴露性能档，供 `power-profiles-daemon`（以及桌面电源 UI、
Noctalia 的电源按钮）调用。

但在本机环境下，桌面 UI 点「性能」始终无效，表现为：

- 按钮停在「平衡」，点了变不了「性能」，循环切换时「性能」被跳过；
- `powerprofilesctl set performance` 返回成功（exit 0）但实际没生效。

## 根因

问题出在 `bitland_mifs_wmi` 驱动与 `power-profiles-daemon` 的兼容性上，共两层：

### 1. AC 电源类型检查（`-EOPNOTSUPP`）

驱动在切换到 `performance` / `balanced-performance` 前会调用
`bitland_check_performance_capability()`，要求系统由「圆形 DC 插孔」供电（非 USB-C），
否则返回 `-EOPNOTSUPP`：

```c
/* Full-speed/performance mode requires DC power (not USB-C) */
if (!power_supply_is_system_supplied())
    return -EOPNOTSUPP;
if (output.data[0] != WMI_SYSTEM_AC_CIRCULARHOLE)   /* 必须 == 2 */
    return -EOPNOTSUPP;
```

蛟龙16 的固件在 WMI 查询 `WMI_FN_SYSTEM_AC_TYPE` 时返回了非预期值，导致性能档
被永久拒绝，daemon 报 `Operation not supported`。

### 2. `balanced-performance` 第 4 档（daemon 状态机崩溃）

驱动暴露了 4 个档位：`low-power balanced balanced-performance performance`，
但 `power-profiles-daemon` 0.30 只支持 3 个标准档。它的映射函数用精确字符串匹配，
遇到 `balanced-performance` 时命中 `g_assert_not_reached()`：

```
PlatformDriver file .../ppd-driver-platform-profile.c: line 100
    (acpi_platform_profile_value_to_profile): should not be reached
```

release 编译下该断言不终止进程，而是返回一个**垃圾值**，污染 daemon 缓存的
「当前档位」。此后 daemon 收到「切到 performance」时误判「已经在 performance」，
直接返回成功但**不写 sysfs** —— 这正是「`powerprofilesctl` 返回 0 却没生效」的原因。

## 解决方案

给 `bitland_mifs_wmi` 打补丁（见 `bitland-mifs-wmi-ignore-ac-check.patch`），共三处改动：

| 改动 | 位置 | 作用 |
|---|---|---|
| 新增 `ignore_ac_check` 模块参数 | `bitland_check_performance_capability()` 前 | 默认 `0` 保持原行为，加载时传 `ignore_ac_check=1` 跳过 AC 检查 |
| 去掉 `balanced-performance` 档 | `platform_profile_probe()` | 只暴露 `low-power balanced performance` 3 个标准档 |
| 均衡性能档合并到 balanced | `laptop_profile_get()` | 避免 `get` 返回不在 `choices` 里的值 |

## 文件说明

```
.
├── bitland-mifs-wmi.c                    # 补丁后的驱动源码
├── bitland-mifs-wmi-ignore-ac-check.patch# 补丁文件（可复现 / 提交上游）
├── bitland-mifs-wmi-dkms/                # DKMS 源（内核升级自动重编译）
│   ├── dkms.conf
│   ├── Makefile
│   └── bitland-mifs-wmi.c
├── install-dkms.sh                       # 【推荐】DKMS 一键安装
├── install-bitland.sh                    # 直接编译覆盖方式（备用，非 DKMS）
├── fix_power.sh                          # 电源档位管理脚本（含 doctor 诊断）
├── Makefile                              # 手动 out-of-tree 编译配置
└── bitland_mifs_wmi.ko                   # 已编译好的模块（当前内核）
```

## 安装

### 方式一：DKMS（推荐，内核升级自动重编译）

```bash
sudo bash install-dkms.sh
```

### 方式二：直接编译覆盖

```bash
sudo bash install-bitland.sh
```

两种方式都会：

1. 编译补丁模块（`LLVM=1`，CachyOS 内核为 clang 构建）；
2. 写入 `/etc/modprobe.d/bitland-mifs-wmi.conf`（`ignore_ac_check=1`）；
3. 重载模块并重启 `power-profiles-daemon`。

## 验证

```bash
# 补丁参数已生效
cat /sys/module/bitland_mifs_wmi/parameters/ignore_ac_check   # Y

# 只暴露 3 个标准档（不再有 balanced-performance）
cat /sys/firmware/acpi/platform_profile_choices   # low-power balanced performance

# 切换到性能档（三选一）
powerprofilesctl set performance
# 或直接在桌面 UI / Noctalia 点「性能」
# 或 sudo bash fix_power.sh performance
```

## 使用 fix_power.sh

```bash
sudo bash fix_power.sh status                 # 查看当前电源/性能档位
sudo bash fix_power.sh performance            # 切到性能/狂暴档
sudo bash fix_power.sh balanced               # 切到平衡档
sudo bash fix_power.sh low-power              # 切到低功耗档
sudo bash fix_power.sh balanced-performance   # 切到均衡性能档（已合并到 balanced）
sudo bash fix_power.sh doctor                 # 完整诊断，定位性能档失败原因
sudo bash fix_power.sh ec-status              # 读取 EC 性能模式寄存器
sudo bash fix_power.sh --game "steam"         # 以性能档运行命令，结束后自动恢复
```

## 内核升级

- DKMS 方式：`AUTOINSTALL=yes`，内核升级后自动重新编译；
- 直接方式：升级后需重新执行 `sudo bash install-bitland.sh`。

手动重编 DKMS：

```bash
sudo dkms build bitland-mifs-wmi/1.0 -k $(uname -r)
sudo dkms install bitland-mifs-wmi/1.0 -k $(uname -r)
```

## 卸载 / 回滚

```bash
# 移除 DKMS 模块
sudo dkms remove bitland-mifs-wmi/1.0 --all

# 恢复原始驱动行为（去掉 ignore_ac_check 参数）
sudo rm -f /etc/modprobe.d/bitland-mifs-wmi.conf

# 直接方式安装的，可还原备份的原模块（install-bitland.sh 会生成 .bak）
sudo mv /lib/modules/$(uname -r)/kernel/drivers/platform/x86/bitland-mifs-wmi.ko.zst.bak \
        /lib/modules/$(uname -r)/kernel/drivers/platform/x86/bitland-mifs-wmi.ko.zst
sudo depmod $(uname -r)
sudo modprobe -r bitland_mifs_wmi && sudo modprobe bitland_mifs_wmi
```

> 注意：`ignore_ac_check=1` 会放宽驱动的安全限制（允许在任意电源，包括 USB-C
> 供电时开启性能档）。如果你需要严格按原装 DC 适配器才放开性能档，请勿使用该
> 参数，或仅保留「去掉 balanced-performance」这一处改动。

## 许可证

- 驱动源码 `bitland-mifs-wmi.c` 基于 Linux 内核 `drivers/platform/x86/bitland-mifs-wmi.c`
  （作者 Mingyou Chen），遵循 **GPL-2.0-or-later**；
- 补丁、脚本同样以 **GPL-2.0-or-later** 发布。

详见 [LICENSE](./LICENSE)。
