# Parsec Display Watcher

[English](README.md) | **简体中文**

**Windows 下免费的 Parsec 隐私模式（Privacy Mode）替代方案**——远程连接 Parsec 时自动切换到临时软件虚拟屏使实体显示器黑屏防窥，断开后自动恢复原有显示器布局，并**支持特有的一键可选断开自动锁屏（`-LockOnDisconnect`）**。

使用 Parsec 远程控制电脑时，被控端实体屏幕默认会实时同步显示你的操作。Parsec 官方将防偷窥的 **Privacy Mode（隐私模式）** 放在了付费订阅中。本项目提供了一个原生、轻量的免费替代方案：当首个客户端连入时，自动创建 Parsec 虚拟屏并将 Windows 设为“仅在虚拟屏输出”，让所有实体显示器立即失去信号黑屏；最后一个客户端断开后，自动恢复连接前的单屏或多屏布局、销毁虚拟屏，并在开启 `-LockOnDisconnect` 时立即锁定系统，避免远程结束后电脑无人值守却处于已解锁状态。

## 核心特性与流程

- **免费防窥黑屏（Privacy Mode 替代）**：连入后自动关闭实体显示器信号输出，无需 Parsec 付费订阅或 HDMI 诱骗器；在线期间若实体屏被重新启用，会自动重应用“仅虚拟屏”且不覆盖原快照。
- **断开自动锁屏（`-LockOnDisconnect`）**：支持在安装时开启断开自动锁屏，在最后一个客户端断开或 Parsec 主机重启时**先锁屏、再恢复**显示器（即使恢复失败也不会跳过锁屏），避免实体屏短暂暴露未锁屏桌面。
- **零配置多屏恢复**：基于 Windows 原生 DisplayConfig 接口自动记录和还原单屏、双屏及多屏布局，无需手动填写显示器型号或编号。

### 工作流程

1. **连入时**：自动保存当前 Windows 显示拓扑，创建临时 Parsec 虚拟屏（`PSCCDD0`），并将输出切换为“仅虚拟屏”，使实体屏幕熄屏防窥；首次切屏遇临时失败时会自动进行有限退避重试，并在客户端全部断开后立即停止重试。
2. **远程中**：后台自动保活虚拟屏，并持续检查活动显示输出；若实体屏被意外唤醒或重新启用，会自动切回“仅虚拟屏”并保留原快照。若监听进程中途重启，会先从主机日志恢复在线客户端状态，避免盲目点亮实体屏；若离线重启则自动恢复待处理的快照。
3. **断开后**：若启用了 `-LockOnDisconnect`，会先调用并等待系统进入锁屏状态，再恢复显示器（由于锁屏界面下 Windows 会阻止修改显示拓扑，程序会立即卸载虚拟屏使实体屏显示锁屏画面，待系统解锁后再自动补全精确的多屏布局恢复）；未启用锁屏时则直接恢复原布局并移除虚拟屏。

## 环境

- Windows 10 21H2 或更新版本，以及可正常接受远程连接的 Windows 版 Parsec 主机。
- 已安装由 Parsec 提供的 **Parsec Virtual Display Driver**。可从 Parsec 的 **Settings → Host** 获取。[驱动安装说明](https://support.parsec.app/hc/en-us/articles/32381178803604-VDD-Overview-Prerequisites-and-Installation)
- Windows 自带的 PowerShell 5.1 或 PowerShell 7.2+，以及 Windows 自带的任务计划程序和 Windows Script Host。

项目使用现有驱动和 Windows 显示接口，无需 HDMI 诱骗器、MultiMonitorTool、额外的 Windows 服务或 Parsec 付费订阅。请让本项目单独管理 Parsec 虚拟屏。如果另一个工具已经创建了 Parsec 虚拟屏，本项目会保留当前布局并记录冲突。

## 安装和使用

通过 Git 获取项目，把它放在准备长期保留的本地目录（如果通过 GitHub 的 **Download ZIP** 下载，解压后请先在项目目录执行 `Unblock-File *.ps1`）。启动 Parsec 主机，在同一 Windows 用户的桌面会话中打开 **PowerShell**（系统自带的 Windows PowerShell 5.1 或 PowerShell 7 均可），进入项目目录。

> **Windows PowerShell 5.1 提示**：全新 Windows 系统中内置的 PowerShell 5.1 默认执行策略为 `Restricted`；若运行脚本提示被禁止，先执行一次 `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` 即可。

```powershell
.\Watch-ParsecDisplay.ps1 -Check
.\Manage-ParsecDisplay.ps1
```

检查会报告主机日志路径、当前活动输出数量和驱动是否可访问。安装会注册并立即启动 **Parsec Display Watcher**。以后登录 Windows 时任务会无窗口运行。如果同名任务属于另一份副本，安装程序会保留旧任务；迁移时请先在旧副本或任务计划程序中处理旧任务。

默认从 `%APPDATA%\Parsec\log.txt` 和 `%ProgramData%\Parsec\log.txt` 选择最近修改的主机日志。如果两份日志同时存在，以 Parsec 的 **Help → Log File Host** 显示的路径为准，并在安装时指定它。[Parsec Windows 日志位置](https://support.parsec.app/hc/en-us/articles/32381199341716-Parsec-App-for-Windows)

```powershell
.\Manage-ParsecDisplay.ps1 -LogPath 'C:\Path\To\Parsec\log.txt'
.\Manage-ParsecDisplay.ps1 -LockOnDisconnect
.\Manage-ParsecDisplay.ps1 -Action Status
```

如果希望在最后一个 Parsec 客户端断开或主机重启时自动锁定 Windows（先锁屏再恢复实体显示器），可在安装时加上 `-LockOnDisconnect`。后续如需切换该选项，请先卸载再重新安装。

安装后，从另一台设备连接并断开一次，确认远程端有画面、实体屏熄灭并恢复。监听进程启动时会结合当前运行中的 Parsec 主机状态与日志恢复在线连接（避免重启监听时盲目点亮实体屏），并在离线状态下自动恢复遗留快照。切屏发生在 Parsec 完成连接之后，实体屏可能在切换前短暂显示原桌面。实体屏停止接收 Windows 的画面信号后，何时进入待机取决于显示器自身。

## 验证、恢复和卸载

在本机操作，且自动任务已停止、没有远程客户端连接时，可以测试一次切屏。实体屏会短暂熄灭，测试结束后会自动恢复。

```powershell
.\Watch-ParsecDisplay.ps1 -TestSwitch
```

状态日志和临时屏幕快照存放在 `%LOCALAPPDATA%\ParsecDisplayWatcher`，在项目目录之外。程序恢复时会尝试重用记录的显示布局，如果显示器在远程期间拔出、换接口或驱动重启，原布局可能无法完整恢复。任务停止后，可用下列命令重试仍待恢复的快照。

```powershell
.\Watch-ParsecDisplay.ps1 -Restore
```

卸载会停止并注销由本副本安装的计划任务，并尝试恢复尚未恢复的布局。Parsec、显示驱动及本地状态日志由 Windows 用户继续管理。

```powershell
.\Manage-ParsecDisplay.ps1 -Action Uninstall
```

## 项目文件

| 文件 | 用途 |
| --- | --- |
| `Watch-ParsecDisplay.ps1` | 监听 Parsec 主机日志、管理客户端数、编排切屏和恢复。 |
| `DisplayTopology.cs` | 通过 Windows DisplayConfig 保存、切换和恢复显示布局，按设备路径验证活动输出。 |
| `ParsecVirtualDisplay.cs` | 使用现有 Parsec 驱动创建、保活和释放虚拟屏。 |
| `Start-ParsecDisplay.js` | 以隐藏窗口方式启动后台进程。 |
| `Manage-ParsecDisplay.ps1` | 检查前置条件，安装、查看和卸载当前用户的任务。 |

虚拟显示协议参考 [nomi-san/parsec-vdd](https://github.com/nomi-san/parsec-vdd/blob/main/core/parsec-vdd.h)。本项目为独立实现，Parsec 主机和显示驱动由 Parsec 提供。
