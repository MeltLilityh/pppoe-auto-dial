#Requires -Version 5.1
<#
.SYNOPSIS
    安装“开机自动宽带拨号”计划任务（修复 SYSTEM 条目可见性 + 电话簿编码 + 参数路径）。

.DESCRIPTION
    以管理员运行（-SelfTest 除外）。步骤：
      1. 从当前用户电话簿提取 [条目] 段，写入/合并到全局电话簿
         C:\ProgramData\Microsoft\Network\Connections\Pbk\rasphone.pbk，使 SYSTEM 可见。
      2. 一次性询问宽带账号/密码，DPAPI(LocalMachine) 加密存为
         C:\ProgramData\PPPoEAutoDial\cred.bin（先建空文件设 ACL 再写入）。
      3. 复制 AutoDial-PPPoE.ps1 到 C:\ProgramData\PPPoEAutoDial\。
      4. 注册计划任务 PPPoEAutoDial：SYSTEM + 最高权限，AtStartup + AtLogOn，
         失败重启 3 次，IgnoreNew，电池可运行。
      5. （可选）-DisableNCSI：关闭 NCSI 主动探测，避免公共网络探测弹窗。
    电话簿编码：本机实测 UTF-8（无 BOM）。显式 UTF-8 读取、UTF-8 无 BOM 写入
    （不用 Set-Content -Encoding UTF8，PS5.1 会带 BOM）。不依赖 -Encoding Default。
    注意：$PSScriptRoot 在 param 默认值中可能为空，故路径默认值在脚本体内解析。

.PARAMETER EntryName
    拨号连接名称（必填）。运行 rasphone 查看已有条目名后填入，例如 "宽带连接"。
.PARAMETER UserPhonebook
    源用户电话簿路径，默认当前用户 %APPDATA% 下的 rasphone.pbk。
.PARAMETER SourceScript
    拨号脚本来源，默认同目录 AutoDial-PPPoE.ps1（在脚本体内解析）。
.PARAMETER ReuseCredential
    若已存在 cred.bin 则复用，不再询问密码。
.PARAMETER SelfTest
    只读自检：用交付代码的读取/提取逻辑解析用户电话簿并报告，不写文件、不装任务、无需管理员。
.PARAMETER DisableNCSI
    可选开关。写入 HKLM\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet
    的 EnableActiveProbing=0，关闭 Windows 的 msftconnecttest.com 主动探测（防止弹窗）。
    默认不改动该注册表值；若当前已是 0 则跳过。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -EntryName "宽带连接"

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -SelfTest -EntryName "宽带连接"

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-AutoDialTask.ps1 -EntryName "宽带连接" -DisableNCSI

.NOTES
    卸载：Unregister-ScheduledTask -TaskName 'PPPoEAutoDial' -Confirm:$false
    脚本自身需 UTF-8 with BOM；电话簿内容按 UTF-8 无 BOM 处理。
#>
[CmdletBinding()]
param(
    [string]$EntryName = '',
    [string]$UserPhonebook = (Join-Path $env:APPDATA 'Microsoft\Network\Connections\Pbk\rasphone.pbk'),
    [string]$SourceScript = '',
    [switch]$ReuseCredential,
    [switch]$SelfTest,
    [switch]$DisableNCSI
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $UserPhonebook)) { throw "找不到用户电话簿：$UserPhonebook" }

if (-not $EntryName) {
    $names = (Get-Content -LiteralPath $UserPhonebook -Encoding UTF8 |
              Where-Object { $_ -match '^\[' } |
              ForEach-Object { $_.Trim('[', ']') }) -join ', '
    throw "请通过 -EntryName 指定拨号条目名称。当前电话簿中的条目：$names"
}

# ---------- 1. 提取条目段（显式 UTF-8 读取） ----------
$lines = Get-Content -LiteralPath $UserPhonebook -Encoding UTF8
$block = New-Object System.Collections.Generic.List[string]
$in = $false; $found = $false
foreach ($l in $lines) {
    if ($l -match '^\[') {
        if ($in) { break }
        if ($l.Trim() -eq "[$EntryName]") { $in = $true; $found = $true }
    }
    if ($in) { $block.Add($l) }
}

# ---------- 只读自检分支 ----------
if ($SelfTest) {
    $hasMedia = (($block -join '|') -match 'MEDIA=rastapi')
    Write-Host ('SelfTest: found={0}, lines={1}, hasMEDIA={2}' -f $found, $block.Count, $hasMedia)
    if ($found) { exit 0 } else { exit 3 }
}

# ---------- 真实安装：管理员校验 + 路径解析 ----------
$wp = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $wp.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw '请以管理员身份运行安装器。' }
if (-not $SourceScript) { $SourceScript = Join-Path $PSScriptRoot 'AutoDial-PPPoE.ps1' }
if (-not (Test-Path -LiteralPath $SourceScript)) { throw "找不到拨号脚本：$SourceScript" }
if (-not $found) { throw "用户电话簿中没有条目 [$EntryName]" }
Add-Type -AssemblyName System.Security

# ---------- 2. 写入/合并全局电话簿（UTF-8 无 BOM） ----------
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$auDir = Join-Path $env:ProgramData 'Microsoft\Network\Connections\Pbk'
New-Item -ItemType Directory -Path $auDir -Force | Out-Null
$auPbk = Join-Path $auDir 'rasphone.pbk'
$blockText = ($block -join "`r`n")
if (Test-Path -LiteralPath $auPbk) {
    $au = Get-Content -LiteralPath $auPbk -Encoding UTF8
    $has = $false
    foreach ($l in $au) { if ($l.Trim() -eq "[$EntryName]") { $has = $true; break } }
    if (-not $has) { [IO.File]::AppendAllText($auPbk, "`r`n" + $blockText + "`r`n", $utf8NoBom) }
} else {
    [IO.File]::WriteAllText($auPbk, $blockText + "`r`n", $utf8NoBom)
}
Write-Host "已确保全局电话簿包含 [$EntryName]：$auPbk"

# ---------- 3. 凭据（DPAPI 机器级加密；先设 ACL 再写入） ----------
$installDir = Join-Path $env:ProgramData 'PPPoEAutoDial'
New-Item -ItemType Directory -Path $installDir -Force | Out-Null
$credPath = Join-Path $installDir 'cred.bin'
if ($ReuseCredential -and (Test-Path -LiteralPath $credPath)) {
    Write-Host '复用已有凭据文件。'
} else {
    $rasUser = Read-Host '请输入宽带账号'
    $rasPassSecure = Read-Host '请输入宽带密码' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($rasPassSecure)
    $plainPass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    $payload = [Text.Encoding]::UTF8.GetBytes($rasUser + "`n" + $plainPass)
    $plainPass = $null
    $blob = [Security.Cryptography.ProtectedData]::Protect($payload, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    New-Item -ItemType File -Path $credPath -Force | Out-Null
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($id, 'FullControl', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $credPath -AclObject $acl
    [IO.File]::WriteAllBytes($credPath, $blob)
    Write-Host "凭据已加密保存（仅 SYSTEM/管理员可读）：$credPath"
}

# ---------- 4. 复制脚本 ----------
$destScript = Join-Path $installDir 'AutoDial-PPPoE.ps1'
Copy-Item -LiteralPath $SourceScript -Destination $destScript -Force

# ---------- 5. 注册计划任务 ----------
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -EntryName "{1}" -CredentialFile "{2}"' -f $destScript, $EntryName, $credPath)
$triggers = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn))
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
Register-ScheduledTask -TaskName 'PPPoEAutoDial' -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null


# ---------- 6. 可选：关闭 NCSI 主动探测 ----------
if ($DisableNCSI) {
    $ncsiKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet'
    $cur = (Get-ItemProperty -Path $ncsiKey -Name 'EnableActiveProbing' -ErrorAction SilentlyContinue).EnableActiveProbing
    if ($cur -eq 0) {
        Write-Host 'NCSI 主动探测已是关闭状态，跳过。'
    } else {
        Set-ItemProperty -Path $ncsiKey -Name 'EnableActiveProbing' -Value 0 -Type DWord
        Write-Host '已关闭 NCSI 主动探测（EnableActiveProbing=0）。'
    }
}
Write-Host "已安装计划任务 PPPoEAutoDial（开机 + 登录时以 SYSTEM 运行）。"
Write-Host '立即验证：Start-ScheduledTask -TaskName "PPPoEAutoDial"'
Write-Host '卸载：Unregister-ScheduledTask -TaskName "PPPoEAutoDial" -Confirm:$false'