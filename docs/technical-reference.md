# gpu-mode 技术参考

本文档承载使用入口之外的完整技术细节：安全模型、完整命令参考、备份/恢复 sidecar、退出码、测试覆盖、故障回退与实机验证记录。快速上手见 [README.md](../README.md)。

## 1. 项目简介与适用范围

本工具唯一写入的 UEFI 变量如下；`set` 通过修改该变量的单个模式字段完成切换：

- 变量：`/sys/firmware/efi/efivars/OemMagicVariable-9f33f85c-13ca-4fd1-9c4a-96217722c593`
- GUID：`9F33F85C-13CA-4FD1-9C4A-96217722C593`
- 大小：`184 B` = `4 B attributes` + `180 B payload`
- 属性：`07 00 00 00`
- 模式字段：payload `0x62`，即文件 offset `4 + 0x62 = 102`

`OemMagicDoor` 仅用于只读校验，本工具不会写入该变量。详细安全边界见第 6 节。

适用范围仅限具备上述变量布局的目标机型与固件。其他机型、其他固件版本或变量结构不同的设备不应直接套用本工具。

仓库内的自动化流程不会执行真实 NVRAM 写入、`self-test`、`restore`、`chattr` 或重启；真实写操作必须由用户在目标机器上手动执行。当前实机验证状态见第 11 节。

## 2. 工作原理与模式表

`set` 只修改 `OemMagicVariable` 的 `data[0x62]`（文件 offset 102），其余 183 B 必须与备份逐字节一致。

| 值 | 模式 | 内屏走线 |
|---|---|---|
| `0` | MSHYBRID（混合） | iGPU |
| `1` | dGPU only（独显直连） | dGPU |
| `2` | iGPU only（纯核显） | iGPU |

## 3. 安装与依赖

```bash
sudo install -m 0755 gpu-mode /usr/local/bin/gpu-mode
gpu-mode status
```

依赖由系统包管理器提供，本仓库不自动安装：

- `bash`、`python3`
- `e2fsprogs`：`chattr`、`lsattr`
- `coreutils`：`stat`、`sha256sum`、`sync`、`cp`、`chmod`、`install`、`date`
- `util-linux`：`flock`、`findmnt`
- `sudo`：普通用户按需提权
- `pciutils`：`lspci`（仅 `status` 使用，可选）
- `nvidia-utils`：`nvidia-smi`（仅 `status` 使用，可选）
- `systemd`：仅在显式使用 `--reboot` 时调用

测试可选使用 `bwrap`（bubblewrap）将宿主机真实 efivarfs 以 tmpfs 隐藏；未安装 `bwrap` 时测试仍可运行，但只能依赖脚本内的 testing-mode 路径守卫。

## 4. 快速使用

开始前请先连接 AC 电源。以下命令无需手动添加 `sudo`：

```bash
gpu-mode status              # 1. 只读预检：确认当前模式与 door 状态
gpu-mode self-test           # 2. 只需成功一次；已成功过可跳过
gpu-mode set 1 --dry-run     # 3. 示例：将 1 替换为目标模式 0/1/2；dry-run 不写 NVRAM
gpu-mode set 1               # 4. 真实写入；完成后由用户手动重启
# 重启后
gpu-mode status              # 5. 确认模式、显示与功耗状态
```

- **按需提权**：普通用户运行合法命令时，脚本会通过 `sudo` 重新执行自身，由 `sudo` 交互询问密码；首次运行或凭据过期后输入一次即可，凭据缓存有效期内无需重复。帮助、未知命令和语法错误在提权前处理，不会触发 sudo。
- 模式值必须由用户明确指定为 `0`、`1` 或 `2`；工具不会代为选择，也不会默认切换到 `2`。
- `--dry-run` 只打印 old/new、offset、SHA-256 与 AC 状态；不执行 `chattr`、不写 NVRAM、不创建备份、不写日志、不重启。
- `self-test` 会将当前 184 B 原样写回，并校验 SHA-256 与写入前一致。它用于首次确认 `chattr -i → 写 → chattr +i` 链路；已经成功执行过则无需重复。
- 未指定 `--reboot` 时，工具在写入并校验成功后停止，由用户决定何时重启；只有显式指定 `--reboot` 才会调用 `systemctl reboot`。
- 备份位于 `/var/lib/gpu-mode/backups/`。使用 `gpu-mode backups` 查看该目录（只读、无需 sudo、不创建目录或锁），可直接 `cd "$(gpu-mode backups)"`。回退使用 `gpu-mode restore <备份.bin>`，随后重启。`restore` 会在写入前验证同目录的 `<备份.bin>.sha256`（若存在）；sidecar 缺失时会明确警告“完整性未验证”。
- 备份会自动轮转：每次新备份创建并校验成功后，只保留最近 **3 组**完整备份；更旧组的 variable/door `.bin` 与 `.sha256` 会被自动删除，**不可恢复**。需要长期保存的备份请复制到其他位置。
- `self-test`、`set`、`restore` 的真实写入均要求 AC 在线。`--force` 仅 `set` 支持，可绕过 AC 检查及“当前模式已等于目标”的跳过逻辑；`self-test` 与 `restore` 不接受 `--force`，AC 离线时直接拒绝运行。
- 模式 `2` 的 BIOS 限制与信号处理行为见第 6 节。

## 5. 命令参考

### 5.1 `status`（只读）

```bash
gpu-mode status
```

打印当前 `data[0x62]` 与模式名、`OemMagicDoor`、文件大小/attributes/SHA-256、NVIDIA PCI 设备、`card*-eDP-*`、背光、根端口状态及 `nvidia-smi` 摘要；不可用时显示 `n/a`。

### 5.2 `self-test`

```bash
gpu-mode self-test
```

真实写入链路验证：读取当前 184 B，原样写回，再校验 SHA-256 与写入前一致。不重启、不改变模式，但会真实写入 NVRAM 并创建备份，且要求 AC 在线。成功一次即可，无需在每次切换前重复。

### 5.3 `set`

```bash
gpu-mode set 0|1|2 [--dry-run] [--reboot] [--force]
```

- `--dry-run`：仅预览，不执行 `chattr`、不写入、不创建备份、不写日志、不重启；仍执行只读的变量、属性、目标值与 door 校验。
- `--reboot`：写回并校验成功后执行 `systemctl reboot`。
- `--force`：允许在 AC 离线时写入，也允许在当前模式已等于目标时强制重写；不绕过其他校验。
- 当前模式等于目标且未指定 `--force` 时，打印 `already in mode X` 并以 `0` 退出。

### 5.4 `restore`

```bash
gpu-mode restore /var/lib/gpu-mode/backups/OemMagicVariable-0-<timestamp>.bin
```

接受一个 184 B 备份，校验大小、attributes 与 `data[0x62] ∈ {0,1,2}`，然后按相同流程写回并逐字节校验。路径可以包含空格或特殊字符，并会作为单个参数原样传递。

`restore` 的 sidecar 校验、TOCTOU 处理、缺失 sidecar 行为及 `--force` 限制见第 7 节。

### 5.5 `backups`（只读，无需 sudo）

```bash
gpu-mode backups
cd "$(gpu-mode backups)"
```

stdout 只输出一行可直接用于 `cd` 的绝对路径（默认 `/var/lib/gpu-mode/backups/`）。该命令不读取 efivar、不创建目录、不获取锁、不写日志、不提权；参数多余时以 `1` 退出。testing/mock 模式下输出所配置的备份目录，同样只读且不创建任何路径。

## 6. 安全模型

- 唯一会写入的 efivar 是 `OemMagicVariable`。`set` 只修改 `data[0x62]`（文件 offset 102），其余 183 B 必须与备份逐字节一致。
- `OemMagicDoor` **只校验，不写入**：大小必须为 `5 B`，且 `data[0] == 1`；否则工具退出，并提示先使用 OpenRevo 切换一次或另行批准 door 写入。
- 不修改 `AmdSetupPHX`、`AMD_PBS_SETUP`、`PCIEPowerControl` 或任何其他 efivar。
- 不使用 EC、WMI、ACPI 热切换、`setpci`、`modprobe`/`rmmod`，也不使用 `efivar -w`。
- `--force` **仅适用于 `set`**：它只绕过 AC 检查和“当前模式已等于目标”的跳过逻辑，**不会**绕过大小、属性、door、挂载、sidecar 或目标值校验。`self-test` 与 `restore` 不接受 `--force`，AC 离线时直接拒绝。
- 写入前必须先成功创建备份；没有成功备份时不会执行 `chattr -i`。
- 正常退出和可捕获信号共用同一套 EXIT 清理逻辑，尝试恢复 `chattr +i`。`SIGKILL`、内核崩溃或断电无法保证清理完成。
- 读回不一致时，使用备份回滚并以 `2` 退出。
- **模式 `2` 的 BIOS 限制**：切换到 `2` 后，BIOS Setup 的 Display Mode 可能被隐藏，BIOS 无法将机器从纯核显状态恢复。离开 `2` 需要使用本工具、Windows OpenRevo 或 live USB。
- **信号处理**：写入过程中收到可捕获的 `SIGHUP`/`SIGINT`/`SIGQUIT`/`SIGTERM` 时，工具会警告“写入状态未知”（写入可能已经落地），并尽力恢复 immutable 属性，随后分别以 `129`/`130`/`131`/`143` 退出。重启后应先运行 `gpu-mode status`，必要时使用备份 `restore`；不要假定写入一定没有发生。`SIGKILL`、内核崩溃和断电无法捕获，无法保证清理完成。
- **提权环境硬化**：通过 sudo 获得 root 后，生产路径会将 `PATH` 固定为系统目录，并清除 `PYTHONPATH`/`PYTHONHOME`/`PYTHONSTARTUP`/`LD_LIBRARY_PATH`；若发现 `BASH_ENV`/`ENV`/`LD_PRELOAD`/`LD_AUDIT` 跨越 sudo，会在写入 NVRAM 前拒绝运行。限制：`BASH_ENV`/`ENV` 由 bash 在本脚本执行前读取，脚本内无法撤销已经执行的启动代码；真正的修复方式是 sudoers 使用 `env_reset` 且不要 `env_keep` 这些变量。测试模式不走这段硬化，以保证 mock 隔离。

## 7. 备份与恢复

### 7.1 备份策略

- 目录：`/var/lib/gpu-mode/backups/`（Linux 持久系统状态目录；通过 `install -d -m 700` 创建）。
- 每次真实写入前生成：
  - `OemMagicVariable-<current_mode>-<timestamp>.bin`
  - `OemMagicDoor-<timestamp>.bin`
- 每个 `.bin` 旁边生成 `.sha256`；备份文件与 sidecar 权限均为 `600`；备份完成并读回校验后才继续。
- 已有备份保持兼容：默认目录不变，旧备份可直接用于 `restore`。
- **自动轮转（会永久删除旧备份）**：每次 `backup_current` 成功创建并校验完一组新备份后，按共同 timestamp 只保留最近 **3 组完整备份**（`BACKUP_RETENTION=3`）。更旧完整组的 variable `.bin`、door `.bin` 及其 `.sha256` 共 4 个文件会被自动删除，且**不可恢复**。如需长期保存，请在删除前复制到其他位置。
- **保守删除边界**：仅删除由本工具命名、属于同一 timestamp 且四件套齐全的完整备份组。不完整组（缺 `.bin`/`.sha256`、重复、符号链接等）、pinned `.restore-source.*`、未知文件、锁/日志及其他用户文件一律不删除；不完整组会给出 warning 并原样保留，且不占用 3 组保留名额。
- **restore 期间保护源**：执行 `restore` 时，用户指定的源文件及其所属备份组在整个命令期间受到保护，轮转不会删除正在使用的源或 sidecar。删除失败只记为 warning，不影响已成功的写入，但也不会声称清理完成。

### 7.2 `restore` 校验与恢复

- **sidecar 校验**：写入前检查固定路径 `<备份.bin>.sha256`。存在时，内容必须是**单个 64 位十六进制 SHA-256**，并与选定源文件的实际 SHA-256 匹配；格式非法、哈希不匹配、sidecar 为符号链接或非普通文件时，都会在**备份、`chattr`、写入之前**拒绝。sidecar 中的“文件名”不会被当作额外路径读取，也不会交给 shell 执行。
- **缺失 sidecar**：为兼容旧备份，仍允许 `restore`，但会在 stderr 明确警告 `backup integrity is NOT verified`。该哈希不是身份认证：SHA-256 只能检测文件内容是否变化，不能证明备份来源可信；能同时改写 `.bin` 与 `.sha256` 的人仍可绕过校验。
- **TOCTOU**：源文件在一次读取中完成校验并复制到备份目录下的私有临时文件，后续写入和读回均使用该固定副本；成功后删除副本，退出清理也会删除。
- `restore` 也会先备份当前状态，便于再次回退。
- `restore` **不支持 `--force`**：必须 AC 在线；请先连接电源。

## 8. 退出码

| 码 | 含义 |
|---|---|
| `0` | 成功 / dry-run 成功 / 已是目标模式 |
| `1` | 用法、参数、大小、属性、door、AC、sidecar、锁冲突、sudo 拒绝或无终端等失败 |
| `2` | 写入失败、读回不一致、回滚失败，或退出清理无法恢复 immutable |
| `3` | 环境不支持：缺少依赖、变量不存在、efivarfs 只读、备份目录/锁文件不可用、sudo 不存在等 |
| `129` | `SIGHUP`，已尝试清理 |
| `130` | `SIGINT`，已尝试清理 |
| `131` | `SIGQUIT`，已尝试清理 |
| `143` | `SIGTERM`，已尝试清理 |
| `137` | 进程被 `SIGKILL` 杀死（无法捕获，清理不保证执行） |

清理失败时的退出码：若原本退出码为 `0`，改为 `2`；若原本已是非零退出码，则保留原码，并在 stderr/日志中报告 immutable 恢复失败。

## 9. 故障与回退

1. **首选**：执行 `gpu-mode restore <备份.bin>`，写回备份的 184 B，然后重启。
2. Windows OpenRevo：操作同一变量，选择混合或独显模式；纯核显状态下也可使用。
3. Arch 黑屏但系统仍可启动：按现场 SSH 方案处理。
4. 完全无法进入系统：从 BIOS 启动菜单进入 Windows，使用 OpenRevo 切回；或通过 live USB 挂载 efivarfs（rw）写回备份。
5. BIOS 仅能从 `0`/`1` 回退；处于 `2` 时 Display Mode 被隐藏，BIOS 无法完成回退。

若信号或断电发生在写入过程中，模式状态可能未知：应先重启并运行 `gpu-mode status`；显示异常时使用最近一次备份执行 `restore`，不要反复盲目写入。

## 10. 测试与限制

```bash
bash tests/run-tests.sh
```

在 `bwrap` 沙箱可用且以普通用户运行的本地测试环境中，最近一次结果为：

```text
444 passed, 0 failed, 0 skipped
```

测试特性：

- 仅使用临时目录（`mktemp -d`）。
- `GPU_MODE_TESTING=1` 强制要求 `GPU_MODE_EFIVARS_DIR` 与 `GPU_MODE_BACKUP_DIR` 指向临时目录；`EFIVARS_DIR`、`VAR`、`DOOR`、`BACKUP_DIR`、`LOG_FILE`、`LOCK_FILE` 均执行规范化路径检查，拒绝真实 efivarfs 和生产状态目录，也拒绝指向它们的符号链接。
- 路径规范化 fail closed：缺少 `readlink` 或路径无法解析时，testing 模式明确拒绝运行。
- 可用时使用 `bwrap` 将真实 `/sys/firmware/efi/efivars` 挂载为空 tmpfs，并在测试前后断言其仍为空。
- 覆盖范围：三种模式的 `status`；`set` 的 dry-run 与 mock 写入；`self-test`；`restore`（含正确、损坏、缺失 sidecar，恶意 sidecar 文件名注入，sidecar 符号链接，以及带空格和特殊字符的路径）；备份/权限/SHA；door/AC/挂载/大小/属性错误；写入失败、读回不一致与回滚；信号清理。
- **备份轮转专项**：预置 4 组以上完整备份后执行一次写入，断言只保留最近 3 组（4 个文件/组的删除）；未知文件、非工具命名文件、`OemMagicVariable-9-*` 与 pinned `.restore-source.*` 不被删除；不完整组保留并给出 warning，且不占用保留名额；`restore` 的源文件及其 variable/door/sidecar 组在整个恢复期间不被删除。
- **`backups` 命令专项**：testing/mock 与普通用户（mock sudo）下均 `exit 0`、无需提权、stdout 仅一行绝对路径；不创建目录/锁/日志；参数多余时 `exit 1` 且不触发 sudo。
- **提权专项**：非 root 通过完全 mock 的 `sudo` 重新执行，校验原始参数（含空格）原样传递；`--help`、未知命令和语法错误不触发提权；root 不重复提权；sudo 缺失、认证拒绝或无 TTY 时明确非零退出；验证 `SUDO_UID` 循环守卫；`GPU_MODE_TESTING`、路径覆盖以及 `BASH_ENV`/`ENV`/`PYTHONPATH` 在 sudo 前被移除；testing 模式不会提权。生产 root 侧的 `PATH` 固定与危险环境拒绝逻辑无法在 mock 中获得真实 root，因此仅由代码与文档约束，未在 mock 中执行。
- **竞态专项**：在 `chattr -i` 已清除标志但尚未返回时发送 `SIGTERM`，验证 EXIT 清理执行 `chattr +i`；在 mock 写已落地但尚未读回时发送 `SIGTERM`/`SIGQUIT`，验证警告“写入状态未知”且不会错误断言写入未发生。
- **sidecar 失败零副作用**：损坏、恶意或符号链接 sidecar 均断言退出非零、目标变量逐字节未变、未调用 `chattr`、未生成备份。
- 测试中的 `chattr`/`lsattr`/`findmnt`/`lspci`/`nvidia-smi`/`systemctl`/`sudo`/`id` 均为 mock；不会发生真实 NVRAM、`chattr`、`sudo` 或 reboot 调用。

测试环境变量仅在 `GPU_MODE_TESTING=1` 时生效，正常使用不要设置：

- `GPU_MODE_TESTING=1`
- `GPU_MODE_EFIVARS_DIR`
- `GPU_MODE_BACKUP_DIR`
- `GPU_MODE_SYSFS_ROOT`
- `GPU_MODE_LOG`
- `GPU_MODE_LOCK_FILE`

**限制**：上述测试均为本地隔离测试，未在真实硬件上执行 NVRAM 写入、`chattr`、`sudo` 或重启；真实硬件尚未由自动化流程验证。

## 11. 实机验证记录

### 11.1 目标机器用户实测（用户报告）

在目标机器（MECHREVO YILONG，`YILONG Series-XxHP45xx-B2`）上获得的 `status`/`self-test` 输出记录显示：

- 当前模式为 `mode 0`；
- `door=1`；
- 变量大小为 `184 B`，attributes 为 `07 00 00 00`；
- `self-test` 前后 SHA-256 不变。

此后，用户报告已成功切换到 `mode 1`（dGPU only，独显直连）。

以上内容属于用户在真实硬件上的手动操作与报告，不是仓库自动化测试证据；本记录仅复述结论，不代表完整日志。该记录不覆盖 `mode 2`、`restore`、信号处理、异常回退或其他机型。

### 11.2 自动化测试边界

本地隔离测试结果为 `444 passed, 0 failed, 0 skipped`（见第 10 节），但测试未执行真实 NVRAM 写入、`chattr`、`sudo` 或重启。因此，真实硬件尚未由自动化流程验证；现有实机结论仅来自上述用户报告。

## 12. 仓库文件

- `gpu-mode`：可执行 Bash + Python3 工具
- `README.md`：安装与最短使用入口
- `docs/technical-reference.md`：本技术参考
- `tests/run-tests.sh`：纯本地 mock 测试

本仓库未复制或修改 `~/Downloads/collect-gpu-state.sh`，也未创建额外的外部脚本或仓库元数据。
