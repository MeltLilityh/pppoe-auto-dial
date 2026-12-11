# Windows PPPoE 开机自动拨号（PPPoEAutoDial）

## 用途
开机后以 SYSTEM 身份尽早完成 PPPoE 拨号，避免 Windows NCSI 在裸以太网上
探测失败、误判为"需登录的热点"而自动弹出 msftconnecttest.com 页面。

## 适用环境
- Windows 10/11，Windows PowerShell 5.1
- 网线 + PPPoE 宽带拨号
- **已存在一个宽带拨号条目**：按 Win+R 输入 `rasphone` 回车，记下方括号里的条目名

## 文件
- `AutoDial-PPPoE.ps1` —— 工作脚本，由计划任务调用
- `Install-AutoDialTask.ps1` —— 安装器（需管理员，交互式输入一次宽带账号/密码）

两个脚本必须以 UTF-8 with BOM 保存，否则 PowerShell 5.1 会读错中文条目名。

## 安装
管理员 PowerShell 中运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -EntryName "你的条目名"
```

如开机时仍会先弹出 msftconnecttest 页面，可加 `-DisableNCSI` 开关一并关闭 NCSI 主动探测（见下方"常见问题"）。默认不改动该注册表值。

安装器会：
1. 把条目从当前用户电话簿复制到全局电话簿（使 SYSTEM 可见）；
2. 交互式询问宽带账号/密码，用 DPAPI(LocalMachine) 加密保存为 `cred.bin`，
   ACL 仅 SYSTEM + Administrators，不存明文；
3. 复制工作脚本到 `C:\ProgramData\PPPoEAutoDial\`；
4. 注册计划任务：开机 + 登录触发，SYSTEM 最高权限，失败自动重启 3 次。

安装器支持 `-SelfTest`（只读，不需管理员）自检条目提取是否正常：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -SelfTest -EntryName "你的条目名"
```

## 验证
```powershell
Start-ScheduledTask -TaskName 'PPPoEAutoDial'
Get-ScheduledTaskInfo -TaskName 'PPPoEAutoDial'   # LastResult=0 即成功
Get-Content 'C:\ProgramData\PPPoEAutoDial\AutoDial-PPPoE.log' -Tail 10
```

## 退出码
0=已连接/成功；1=超时；2=认证失败(691)；3=条目不存在(623)；4=参数/环境/凭据错误。

## 工作原理
- Global 互斥锁防止开机/登录双触发重复拨号；
- 先检测已连接再拨号，绝不对活动连接重复 rasdial；
- 限时重试（默认 120 秒，间隔 5 秒），容忍开机初期网卡未就绪；
- 691/623 立即终止；DPAPI 凭据解密后显式传给 rasdial。

## 常见问题
- **623**：`-EntryName` 与 rasphone 里显示的条目名不一致（空格、全角/半角等字形差异）。PowerShell 的 `-eq` 不区分大小写，大小写不同不会导致 623。
- **691**：账号或密码错误；重跑安装器重新输入一次。
- **734**：开机初期网卡未就绪，脚本会自动重试。
- **公共 WiFi 无法自动弹登录页**：若安装时使用了 `-DisableNCSI` 开关，NCSI 主动探测会被关闭（避免弹窗）；默认安装不会改动该设置。
  恢复方法：管理员 PowerShell 执行
  `Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet' -Name 'EnableActiveProbing' -Value 1 -Type DWord`

## 安全说明
- 密码只以 DPAPI(LocalMachine) 密文落盘，本机管理员/SYSTEM 可解密；
- `rasdial` 命令行传密码会短暂出现在进程参数中，这是 rasdial 的固有限制；
  彻底避免需改用 RasDial API（P/Invoke），本脚本未实现。
- 请勿把本仓库中的脚本与真实凭据文件一起分发。

## 卸载
```powershell
Unregister-ScheduledTask -TaskName 'PPPoEAutoDial' -Confirm:$false
```
再删除 `C:\ProgramData\PPPoEAutoDial` 目录即可。
