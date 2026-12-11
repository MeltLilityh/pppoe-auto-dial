# PPPoE 开机自动拨号（PPPoEAutoDial）

> Windows 开机后自动完成 PPPoE 宽带拨号，避免 NCSI 探测失败导致的
> 「需登录的热点」误判与 `msftconnecttest.com` 弹窗。

## 特性

- **开机即拨**：以 `SYSTEM` 身份在系统启动阶段运行，不等用户登录
- **双触发器**：开机 + 登录各触发一次，靠全局互斥锁保证不重复拨号
- **不打扰已有连接**：拨号前先检测，已连接时立即退出（退出码 0）
- **限时重试**：默认 120 秒窗口、5 秒间隔，容忍开机初期网卡未就绪（651/678/734）
- **快速失败**：`691`（认证失败）与 `623`（条目不存在）立即终止，不做无意义重试
- **凭据不落明文**：账号密码用 DPAPI（LocalMachine）加密存储，ACL 仅 `SYSTEM` + `Administrators`
- **语言无关**：用 `Get-NetConnectionProfile` 判断连接状态，不解析本地化的 `rasdial` 文本
- **可选关闭 NCSI**：`-DisableNCSI` 开关可一并禁用 NCSI 主动探测（默认不改动系统设置）

## 系统要求

| 项目 | 要求 |
|---|---|
| 操作系统 | Windows 10 / 11 |
| PowerShell | 5.1 及以上 |
| 网络 | 网线 + PPPoE 宽带拨号 |
| 前置条件 | 系统中**已存在一个宽带拨号条目** |
| 权限 | 安装需管理员；日常运行无需 |

查看已有条目名：`Win+R` 输入 `rasphone` 回车，窗口左侧括号内的名称即为条目名。

## 快速开始

### 1. 下载

从 [Releases](../../releases) 页面下载最新版 `pppoe-auto-dial-vX.Y.zip`，解压到任意目录。

### 2. 自检（可选，只读）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -SelfTest -EntryName "你的条目名"
```

预期输出：`SelfTest: found=True, lines=N, hasMEDIA=True`，退出码 0。

### 3. 安装（需管理员）

右键开始菜单 → **Windows PowerShell（管理员）**，运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -EntryName "你的条目名"
```

按提示输入一次宽带账号与密码（密码不回显）。安装器会：

1. 把条目从当前用户电话簿复制到全局电话簿，使 `SYSTEM` 账户可见；
2. 用 DPAPI 加密保存凭据到 `C:\ProgramData\PPPoEAutoDial\cred.bin`；
3. 复制工作脚本到 `C:\ProgramData\PPPoEAutoDial\`；
4. 注册计划任务 `PPPoEAutoDial`（开机 + 登录触发，失败自动重启 3 次）。

若开机时仍会先弹出 `msftconnecttest` 页面，可加 `-DisableNCSI` 一并关闭 NCSI 主动探测：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -EntryName "你的条目名" -DisableNCSI
```

### 4. 验证

```powershell
Start-ScheduledTask -TaskName 'PPPoEAutoDial'
Get-ScheduledTaskInfo -TaskName 'PPPoEAutoDial'          # LastResult=0 即成功
Get-Content 'C:\ProgramData\PPPoEAutoDial\AutoDial-PPPoE.log' -Tail 10
```

断网回收测试（会短暂断网，建议先确认无重要网络活动）：

```powershell
rasdial "你的条目名" /disconnect
Start-ScheduledTask -TaskName 'PPPoEAutoDial'
Start-Sleep -Seconds 20
Get-ScheduledTaskInfo -TaskName 'PPPoEAutoDial'
```

## 参数说明

### Install-AutoDialTask.ps1

| 参数 | 必填 | 说明 |
|---|---|---|
| `-EntryName` | ✅ | 拨号条目名称，须与 `rasphone` 中显示的一致 |
| `-DisableNCSI` | | 关闭 NCSI 主动探测（默认不改动注册表） |
| `-ReuseCredential` | | 复用已有 `cred.bin`，不再询问密码 |
| `-SelfTest` | | 只读自检，不写文件、不装任务、无需管理员 |
| `-UserPhonebook` | | 源电话簿路径，默认当前用户 `%APPDATA%` 下的 `rasphone.pbk` |
| `-SourceScript` | | 拨号脚本来源，默认同目录 `AutoDial-PPPoE.ps1` |

### AutoDial-PPPoE.ps1（由计划任务调用，通常无需手动运行）

| 参数 | 默认值 | 说明 |
|---|---|---|
| `-EntryName` | （必填） | 拨号条目名称 |
| `-CredentialFile` | 空 | DPAPI 加密的凭据文件，不传则用系统已保存凭据 |
| `-MaxWaitSeconds` | 120 | 最长等待/重试秒数 |
| `-RetryIntervalSeconds` | 5 | 重试间隔秒数 |
| `-LogFile` | 同目录 `AutoDial-PPPoE.log` | 日志路径，超过 256KB 自动轮转为 `.old` |

## 退出码

| 码 | 含义 |
|---|---|
| 0 | 已连接，或拨号成功 |
| 1 | 超过等待窗口仍未连接 |
| 2 | 认证失败（RAS 691，账号/密码/欠费） |
| 3 | 拨号条目不存在（RAS 623） |
| 4 | 参数、环境或凭据错误 |

## 工作原理

1. 任务计划在开机与登录时各启动一次脚本，`Global` 互斥锁确保只有一个实例真正工作；
2. 先调用 `Get-NetConnectionProfile` 判断目标连接是否已就绪，已连接直接退出；
3. 未连接则调用 `rasdial` 拨号，凭据来自 DPAPI 解密后的 `cred.bin`；
4. 拨号失败按错误码分类：`691`/`623` 立即终止，其余在等待窗口内按间隔重试；
5. 全程写入 UTF-8 日志，退出码供自动化校验。

## 常见问题

| 现象 | 原因与处理 |
|---|---|
| 退出码 3（623） | `-EntryName` 与 `rasphone` 显示的名称不一致（空格、全角/半角等字形差异；大小写不影响） |
| 退出码 2（691） | 账号或密码错误、或宽带欠费；重跑安装器重新输入一次 |
| 734 / 651 / 678 | 开机初期网卡未就绪，脚本会自动重试，通常无需干预 |
| 公共 WiFi 不自动弹登录页 | 若使用过 `-DisableNCSI`，NCSI 主动探测被关闭；手动打开浏览器访问任意网页通常仍会跳转登录门户。恢复方法见下 |
| 英文系统下控制台中文乱码 | 仅 stdout 受 OEM 代码页影响，日志文件为标准 UTF-8，不影响功能 |

恢复 NCSI 主动探测：

```powershell
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet' -Name 'EnableActiveProbing' -Value 1 -Type DWord
```

## 安全说明

- 密码以 DPAPI（LocalMachine）密文落盘，本机 `SYSTEM` 与管理员可解密；
- `rasdial` 通过命令行传密码，密码会短暂出现在进程参数中 —— 这是 `rasdial` 的固有限制，彻底避免需改用 RasDial API（P/Invoke），本项目未实现；
- `cred.bin` 的 ACL 已收敛为仅 `SYSTEM` + `Administrators`；
- 请勿把本项目的脚本与真实凭据文件一起分发。

## 卸载

```powershell
Unregister-ScheduledTask -TaskName 'PPPoEAutoDial' -Confirm:$false
```

随后删除 `C:\ProgramData\PPPoEAutoDial` 目录即可。若曾使用 `-DisableNCSI`，按上文命令恢复注册表值。

## 目录结构

```
outputs/
├── AutoDial-PPPoE.ps1          # 拨号工作脚本（由计划任务调用）
├── Install-AutoDialTask.ps1    # 安装器（写全局电话簿、加密凭据、注册任务）
├── README-验证说明.md          # 本文档
├── LICENSE                     # MIT 许可证
└── .gitignore                  # 排除日志与凭据文件
```

## 许可证

本项目基于 [MIT License](LICENSE) 开源。

## 免责声明

本项目按现状提供，仅适用于自有设备的 PPPoE 拨号场景。修改系统注册表与服务配置存在风险，请自行确认后再部署。

---

两个 `.ps1` 文件必须以 **UTF-8 with BOM** 保存，否则 Windows PowerShell 5.1 会读错中文条目名。
