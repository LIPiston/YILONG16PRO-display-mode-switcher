# gpu-mode

`gpu-mode` 是面向 MECHREVO YILONG（`YILONG Series-XxHP45xx-B2`，Ryzen 7 H 255 + Radeon 780M + RTX 5060 Laptop）Arch Linux 的显卡模式切换工具。它通过 UEFI NVRAM 修改 `OemMagicVariable` 中的一个字节，在混合、独显直连和纯核显三种模式之间切换。

仓库里的自动化流程不会执行真实 NVRAM 写入、`self-test`、`restore`、`chattr` 或重启；真实写入必须由用户在目标机器上手动执行。

## 功能原理与效果

- 只写入 `OemMagicVariable` 的 `data[0x62]`（文件 offset 102），其余 183 字节保持不变。
- `OemMagicDoor` 仅用于只读校验，本工具绝不写入。
- 切换在重启后生效；除非显式使用 `--reboot`，工具不会自动重启。
- 当前用户报告：目标机已从 mode 0 成功切换到 mode 1（dGPU only）。该结论来自用户手动操作，不是自动化测试证据；详细记录见技术参考。

## 模式

| 值 | 模式 | 内屏走线 |
|---|---|---|
| `0` | MSHYBRID（混合） | iGPU |
| `1` | dGPU only（独显直连） | dGPU |
| `2` | iGPU only（纯核显） | iGPU |

## 安装

```bash
sudo install -m 0755 gpu-mode /usr/local/bin/gpu-mode
gpu-mode status
```

依赖由系统包管理器提供，本仓库不自动安装；完整依赖列表见技术参考。

## 使用

开始前请连接 AC 电源。以下命令**不需要手动加 `sudo`**：普通用户运行合法命令时，脚本会按需通过 `sudo` 重新执行自身；帮助、未知命令和参数错误不会触发提权。

```bash
gpu-mode status              # 只读预检
gpu-mode self-test           # 首次运行一次即可；已成功过可跳过
gpu-mode set 1 --dry-run     # 预览；把 1 换成目标模式 0/1/2
gpu-mode set 1               # 真实写入；完成后手动重启
# 重启后
gpu-mode status
```

- `--dry-run` 只打印 old/new、offset、SHA-256 与 AC 状态；不写 NVRAM、不创建备份、不写日志、不重启。
- 真实写入要求 AC 在线；`--force` 仅 `set` 支持，不会绕过大小、属性、door、挂载、sidecar 或目标值校验。
- 如果变量模式字节异常为本机已核实的 `255` 布局，可先使用 `gpu-mode set 0 --recover-invalid --dry-run` 预览；只有预览通过后，才考虑在 AC 在线且 door=1 时使用 `--recover-invalid` 实际恢复到混合模式。`--recover-invalid` 不允许用 `--force` 绕过 AC 检查。其他异常值仍应停止并使用 Windows OpenRevo 或人工核验的备份。
- 未指定 `--reboot` 时，工具在写入并校验成功后停止，由用户决定何时重启。

## 只读采集显卡状态

`collect-gpu-state.sh` 只读取当前模式、完整 NVRAM 哈希、PCI/DRM、NVIDIA、内屏、背光、电源和本次启动日志；不会写入 NVRAM、执行 `chattr` 或重启。

```bash
./collect-gpu-state.sh hybrid-openrevo
# 或
./collect-gpu-state.sh dgpu-only-openrevo
```

报告默认保存到 `~/gpu-mode-data/`，命令最后会打印生成的完整路径。参数只是报告标签，不会触发显卡切换。AMD 平台报告中的 `MODE=0` 是混合模式，`MODE=1` 是独显直连，`MODE=2` 是纯核显；模式字段在 Linux efivarfs 文件中的位置是 offset `102`（payload `0x62`）。

## 备份与回退

```bash
gpu-mode backups
cd "$(gpu-mode backups)"
gpu-mode restore /var/lib/gpu-mode/backups/OemMagicVariable-0-<timestamp>.bin
```

- 每次真实写入前自动备份到 `/var/lib/gpu-mode/backups/`，每个 `.bin` 附带 `.sha256`。
- **自动轮转：只保留最近 3 组完整备份**。更旧组的 variable/door `.bin` 与 `.sha256` 会被自动删除，**可能永久丢失且不可恢复**；需要长期保存的备份请复制到其他位置。
- `gpu-mode backups` 是只读命令，无需 sudo，stdout 仅输出一行备份目录，可直接 `cd "$(gpu-mode backups)"`。
- `gpu-mode restore <备份.bin>` 会在写入前校验 sidecar（若存在），写回后仍需重启。

## 不可忽略的风险

- **mode 2 的 BIOS 限制**：切到 `2` 后，BIOS Setup 的 Display Mode 可能被隐藏，BIOS 无法把机器从纯核显状态恢复；离开 `2` 需要本工具、Windows OpenRevo 或 live USB。
- 写入过程中若发生信号或断电，模式状态可能未知；重启后先运行 `gpu-mode status`，显示异常时用最近的备份执行 `restore`，不要反复盲目写入。
- 本仓库测试均为隔离 mock；未执行真实 NVRAM 写入、`chattr`、`sudo` 或重启。

## 详细文档

安全模型、完整命令参考、备份/恢复 sidecar、退出码、测试与限制、故障回退、实机验证记录见：

- [docs/technical-reference.md](docs/technical-reference.md)

仓库文件：`gpu-mode`、`README.md`、`tests/run-tests.sh`、`docs/`。
