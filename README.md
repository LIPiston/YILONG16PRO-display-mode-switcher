# gpu-mode

在 MECHREVO YILONG（`YILONG Series-XxHP45xx-B2`，Ryzen 7 H 255 + Radeon 780M + RTX 5060 Laptop）的 Arch Linux 上，通过 UEFI NVRAM 切换显卡模式。

本工具只修改一个变量、一个字节：

- 变量：`/sys/firmware/efi/efivars/OemMagicVariable-9f33f85c-13ca-4fd1-9c4a-96217722c593`
- GUID：`9F33F85C-13CA-4FD1-9C4A-96217722C593`
- 大小：`184 B` = `4 B attributes` + `180 B payload`；属性 `07 00 00 00`
- 模式字段：payload `0x62`，即文件 offset `4 + 0x62 = 102`

| 值 | 模式 | 内屏走线 |
|---|---|---|
| `0` | MSHYBRID（混合） | iGPU |
| `1` | dGPU only（独显直连） | dGPU |
| `2` | iGPU only（纯核显） | iGPU |

> 本仓库只交付代码、测试和文档。**没有**执行真实 NVRAM 写入、`self-test`、`restore`、`chattr` 或重启。真实写操作必须由你在真机上手动运行。

---

## 0. 最短安全流程

先插上 AC 电源。下面的命令**不要手动加 `sudo`**：

```bash
gpu-mode status                 # 1. 只读预检：确认当前 mode 与 door
gpu-mode self-test              # 2. 只需成功一次；已经成功过就直接跳过
gpu-mode set 2 --dry-run        # 3. 把 2 换成你要的 0/1/2；dry-run 不写 NVRAM
gpu-mode set 2                  # 4. 真实写入；完成后由你手动重启
# 重启后
gpu-mode status                 # 5. 确认模式、显示和功耗
```

- **按需提权**：普通用户运行合法命令时，脚本会用 `sudo` 重新执行自己，由 `sudo` 交互询问密码；第一次或凭据过期后输入一次即可，之后在缓存有效期内无需重复。帮助、未知命令和语法错误在提权前处理，不会弹 sudo。
- `N` 必须由你明确写成 `0`、`1` 或 `2`；工具不会替你选模式，也不会默认切到 `2`。
- `--dry-run` 只打印 old/new、offset、SHA-256 和 AC 状态；不 `chattr`、不写 NVRAM、不建备份、不写日志、不重启。
- `self-test` **确实会原样写回**当前 184 B 并校验 SHA-256 不变。它用于首次确认 `chattr -i → 写 → chattr +i` 链路；**已经成功过就不必重复**。
- 不加 `--reboot` 时，写完并校验成功就停止，由你决定何时重启；只有显式 `--reboot` 才会调用 `systemctl reboot`。
- 备份在 `/var/lib/gpu-mode/backups/`。回退：`gpu-mode restore <备份.bin>`，然后重启。`restore` 会在写入前验证同目录的 `<备份.bin>.sha256`（若存在）；若缺失会明确警告“完整性未验证”。
- **AC**：`self-test`/`set`/`restore` 真实写入要求 AC 在线。`--force` **仅 `set` 支持**，可绕过 AC 检查与“当前模式已等于目标”的跳过；`self-test` 和 `restore` 没有 `--force`，必须插上 AC 才能运行。
- **模式 2 的 BIOS 限制**：切到 `2` 后 BIOS Setup 的 Display Mode 可能被隐藏，**BIOS 不能把机器从纯核显救出来**。离开 `2` 要用本工具、Windows OpenRevo 或 live USB。
- **信号**：写入过程中收到可捕获的 `SIGHUP`/`SIGINT`/`SIGQUIT`/`SIGTERM` 时，工具会警告“写入状态未知”（写入可能已经落地），并尽力恢复 immutable，随后分别以 `129`/`130`/`131`/`143` 退出。重启后先跑 `gpu-mode status`，必要时用备份 `restore`；不要假定写入一定没有发生。`SIGKILL`、内核崩溃和断电无法捕获，无法保证清理完成。

---

## 1. 安全边界

- 唯一会写的 efivar 是 `OemMagicVariable`。`set` 只改 `data[0x62]`（文件 offset 102），其余 183 B 必须与备份逐字节一致。
- `OemMagicDoor` **只校验，不写入**：大小必须 `5 B`、`data[0] == 1`；否则退出并提示先用 OpenRevo 切一次或另行批准 door 写入。
- 不碰 `AmdSetupPHX`、`AMD_PBS_SETUP`、`PCIEPowerControl` 或任何其他 efivar。
- 不使用 EC、WMI、ACPI 热切换、`setpci`、`modprobe`/`rmmod`，也不使用 `efivar -w`。
- `--force` **只适用于 `set`**：它只绕过 AC 检查和“当前模式已等于目标”的跳过逻辑，**不会**绕过大小、属性、door、挂载、sidecar 或目标值校验。`self-test`/`restore` 不接受 `--force`，AC 离线时直接拒绝。
- 写入前先备份；没有成功备份，不会 `chattr -i`。
- `restore` 在备份、`chattr -i` 和写入之前验证 `<备份.bin>.sha256`（存在时）。sidecar 内容必须是单个 64 位十六进制 SHA-256；不会把 sidecar 里的文件名当作路径，也不会交给 shell 执行。缺失 sidecar 仍按原规格兼容运行，但会在 stderr 明确警告“完整性未验证”。
- 正常退出和可捕获信号走同一套 EXIT 清理，尝试恢复 `chattr +i`。`SIGKILL`、内核崩溃或断电无法保证恢复。
- 读回不一致时，用备份回滚并退出 `2`。
- **提权环境硬化**：通过 sudo 真正获得 root 后，生产路径会把 `PATH` 固定为系统目录，并清除 `PYTHONPATH`/`PYTHONHOME`/`PYTHONSTARTUP`/`LD_LIBRARY_PATH`；若发现 `BASH_ENV`/`ENV`/`LD_PRELOAD`/`LD_AUDIT` 跨越 sudo，会在写 NVRAM 前拒绝运行。限制：`BASH_ENV`/`ENV` 由 bash 在本脚本执行前读取，脚本内无法撤销已经执行的启动代码；真正的修复是 sudoers 使用 `env_reset` 且不要 `env_keep` 这些变量。测试模式不走这段硬化，以保证 mock 隔离。

---

## 2. 安装与依赖

```bash
sudo install -m 0755 gpu-mode /usr/local/bin/gpu-mode
gpu-mode status
```

依赖（本仓库不自动安装）：

- `bash`、`python3`
- `e2fsprogs`：`chattr`、`lsattr`
- `coreutils`：`stat`、`sha256sum`、`sync`、`cp`、`chmod`、`install`、`date`
- `util-linux`：`flock`、`findmnt`
- `sudo`：普通用户按需提权
- `pciutils`：`lspci`（仅 `status`，可选）
- `nvidia-utils`：`nvidia-smi`（仅 `status`，可选）
- `systemd`：仅在显式 `--reboot` 时使用

测试可选使用 `bwrap`（bubblewrap）把宿主机真实 efivarfs 用 tmpfs 隐藏；没有 `bwrap` 时测试仍运行，但只能依赖脚本内的 testing-mode 路径守卫。

---

## 3. 命令

### 3.1 `status`（只读）

```bash
gpu-mode status
```

打印当前 `data[0x62]` 与模式名、`OemMagicDoor`、文件大小/attributes/SHA-256、NVIDIA PCI 设备、`card*-eDP-*`、背光、根端口状态和 `nvidia-smi` 摘要（不可用时显示 `n/a`）。

### 3.2 `self-test`

```bash
gpu-mode self-test
```

真实写入链路验证：读取当前 184 B，原样写回，再校验 SHA-256 与写前一致。不重启、不改模式，但**会真实写 NVRAM 并创建备份**，要求 AC 在线。成功一次即可，不必每次切换前重复。

### 3.3 `set`

```bash
gpu-mode set 0|1|2 [--dry-run] [--reboot] [--force]
```

- `--dry-run`：只预览，不 `chattr`、不写、不建备份、不写日志、不重启；仍做只读的变量/属性/目标/door 校验。
- `--reboot`：写回并校验成功后执行 `systemctl reboot`。
- `--force`：允许 AC 离线时写入，也允许当前模式等于目标时强制重写；不绕过其他校验。
- 当前模式等于目标且没有 `--force` 时打印 `already in mode X`，退出 `0`。

### 3.4 `restore`

```bash
gpu-mode restore /var/lib/gpu-mode/backups/OemMagicVariable-0-<timestamp>.bin
```

接受一个 184 B 备份，校验大小、attributes、`data[0x62] ∈ {0,1,2}`，然后按同样流程写回并逐字节校验。路径可以包含空格或特殊字符（原样作为单个参数传递）。

- **sidecar 校验**：写入前检查固定路径 `<备份.bin>.sha256`。存在时，内容必须是**单个 64 位十六进制 SHA-256**，并与选定源文件的实际 SHA-256 匹配；格式非法、哈希不匹配、sidecar 是符号链接/非普通文件都会在**备份、`chattr`、写入之前**拒绝。sidecar 里的“文件名”不会被当作额外路径读取，也不会被 shell 执行。
- **缺失 sidecar**：为兼容旧备份仍然允许 restore，但会在 stderr 明确警告“backup integrity is NOT verified”。这不是身份认证：SHA-256 只能检测文件内容是否变化，不能证明备份来源可信；能同时改写 `.bin` 和 `.sha256` 的人仍可绕过它。
- **TOCTOU**：源文件在一次读取中完成校验并复制到备份目录下的私有临时文件，后续写入和读回都使用该固定副本；成功后删除副本，退出清理也会删除。
- `restore` 也会先备份当前状态，便于再次回退。
- `restore` **不支持 `--force`**：必须 AC 在线；请先插上电源。

---

## 4. 备份

- 目录：`/var/lib/gpu-mode/backups/`（Linux 持久系统状态目录；`install -d -m 700`）。
- 每次真实写入前生成：
  - `OemMagicVariable-<current_mode>-<timestamp>.bin`
  - `OemMagicDoor-<timestamp>.bin`
- 每个 `.bin` 旁边生成 `.sha256`，文件权限 `600`；备份完成并读回校验后才继续。
- `restore` 会验证同名 `.sha256`（存在时）；缺失时仍兼容旧备份，但会警告完整性未验证。该哈希不是签名或身份认证。
- 已有备份保持兼容：默认目录不变，旧备份可直接用于 `restore`。
- **备份不会自动清理**。请自行保留最近一次已知可用备份和每次切换前的备份；工具绝不自动删除备份。

---

## 5. 退出码

| 码 | 含义 |
|---|---|
| `0` | 成功 / dry-run 成功 / 已是目标模式 |
| `1` | 用法、参数、大小、属性、door、AC、锁冲突、sudo 拒绝/无终端等失败 |
| `2` | 写入失败、读回不一致、回滚失败，或退出清理无法恢复 immutable |
| `3` | 环境不支持：缺依赖、变量不存在、efivarfs 只读、备份目录/锁文件不可用、sudo 不存在等 |
| `129` | `SIGHUP`，已尝试清理 |
| `130` | `SIGINT`，已尝试清理 |
| `131` | `SIGQUIT`，已尝试清理 |
| `143` | `SIGTERM`，已尝试清理 |
| `137` | 进程被 `SIGKILL` 杀死（无法捕获，清理不保证执行） |

清理失败时的退出码：若原本退出码为 `0`，改为 `2`；若原本已是非零退出码，则保留原码并在 stderr/日志中报告 immutable 恢复失败。

---

## 6. 本地 mock 测试（无真实 sudo / NVRAM）

```bash
bash tests/run-tests.sh
```

在 bwrap 沙箱可用、以普通用户运行的本地测试环境中，最近一次结果：

```text
398 passed, 0 failed, 0 skipped
```

测试特性：

- 只使用临时目录（`mktemp -d`）。
- `GPU_MODE_TESTING=1` 强制要求 `GPU_MODE_EFIVARS_DIR` 和 `GPU_MODE_BACKUP_DIR` 指向临时目录；`EFIVARS_DIR`、`VAR`、`DOOR`、`BACKUP_DIR`、`LOG_FILE`、`LOCK_FILE` 都做规范化路径检查，拒绝真实 efivarfs 和生产状态目录，也拒绝指向它们的符号链接。
- 路径规范化 fail closed：缺少 `readlink` 或路径无法解析时，testing 模式明确拒绝运行。
- 可用时用 `bwrap` 把真实 `/sys/firmware/efi/efivars` 挂成空 tmpfs，并在测试前后断言仍为空。
- 覆盖：三种模式的 `status`；`set` 的 dry-run 与 mock 写入；`self-test`；`restore`（含正确/损坏/缺失 sidecar、恶意 sidecar 文件名注入、sidecar 符号链接、带空格和特殊字符的路径）；备份/权限/SHA；door/AC/挂载/大小/属性错误；写入失败、读回不一致与回滚；信号清理。
- **提权专项**：非 root 通过完全 mock 的 `sudo` 重新执行，校验原始参数（含空格）原样传递；`--help`、未知命令和语法错误不触发提权；root 不重复提权；sudo 缺失/认证拒绝/无 TTY 明确非零退出；`SUDO_UID` 循环守卫；`GPU_MODE_TESTING`、路径覆盖以及 `BASH_ENV`/`ENV`/`PYTHONPATH` 在 sudo 前被移除，testing 模式不会提权。生产 root 侧的 `PATH` 固定与危险环境拒绝逻辑无法在 mock 中获得真实 root，因此只由代码和文档约束，未在 mock 中执行。
- **竞态专项**：在 `chattr -i` 已清除标志但尚未返回时送 `SIGTERM`，验证 EXIT 清理执行 `chattr +i`；在 mock 写已落地但尚未读回时送 `SIGTERM`/`SIGQUIT`，验证警告“写入状态未知”且不错误断言写入未发生。
- **sidecar 失败零副作用**：损坏/恶意/符号链接 sidecar 均断言退出非零、目标变量逐字节未变、没有调用 `chattr`、没有生成备份。
- 测试中的 `chattr`/`lsattr`/`findmnt`/`lspci`/`nvidia-smi`/`systemctl`/`sudo`/`id` 都是 mock；没有任何真实 NVRAM、chattr、sudo 或 reboot 调用。

测试环境变量（仅在 `GPU_MODE_TESTING=1` 时生效，正常使用不要设置）：

- `GPU_MODE_TESTING=1`
- `GPU_MODE_EFIVARS_DIR`
- `GPU_MODE_BACKUP_DIR`
- `GPU_MODE_SYSFS_ROOT`
- `GPU_MODE_LOG`
- `GPU_MODE_LOCK_FILE`

---

## 7. 回退路径

1. **首选**：`gpu-mode restore <备份.bin>`，写回备份的 184 B，然后重启。
2. Windows OpenRevo：同一变量，选混合/独显；纯核显状态下也能用。
3. Arch 黑屏但系统能启动：按现场 SSH 方案处理。
4. 完全进不去：BIOS 启动菜单进 Windows，用 OpenRevo 切回；或 live USB 挂载 efivarfs（rw）写回备份。
5. BIOS 只能从 `0`/`1` 回退；`2` 时 Display Mode 隐藏，BIOS 不能回退。

若信号/断电发生在写入过程中，模式状态可能未知：先重启并运行 `gpu-mode status`；显示异常时用最近一次备份 `restore`，不要反复盲目写入。

---

## 8. 文件

- `gpu-mode`：可执行 Bash + Python3 工具
- `README.md`：本文件
- `tests/run-tests.sh`：纯本地 mock 测试

没有复制或修改 `~/Downloads/collect-gpu-state.sh`，没有创建额外的外部脚本或仓库元数据。
