#Requires -Version 5.1
<#
.SYNOPSIS
    PPPoE 宽带开机自动拨号脚本（供任务计划程序以 SYSTEM 调用）。

.DESCRIPTION
    用途：开机后尽快完成宽带拨号，抢在 Windows NCSI 联网探测之前，
    避免系统误判为“需登录的热点”而自动弹出 msftconnecttest.com 页面。

    关键前提（修复 SYSTEM 找不到条目的致命问题）：
      拨号条目与保存的密码按用户隔离。SYSTEM 读全局电话簿
      (C:\ProgramData\Microsoft\Network\Connections\Pbk\rasphone.pbk)，
      看不到个人电话簿里的条目。因此安装器会：
        a) 把条目复制进全局电话簿；
        b) 用 DPAPI（LocalMachine 作用域）加密账号密码存为 cred.bin，
           仅 SYSTEM/Administrators 可读，供本脚本解密后显式传给 rasdial。

    其它设计要点：
      1. 单实例互斥（Global，失败回退 Local；捕获 AbandonedMutexException）。
      2. 先检测是否已连接：已连接直接退出，绝不对活动连接重复 rasdial。
      3. 限时重试：开机初期网卡未就绪（651/678 等）自动重试。
      4. 语言无关的连接判断（Get-NetConnectionProfile），兜底用 rasdial 列表按整行精确匹配。
      5. 691/623 立即终止；带日志与明确退出码。

    退出码：0=已连接/成功；1=超时；2=认证失败(691)；3=条目不存在(623)；4=参数/环境/凭据错误。

.PARAMETER EntryName
    拨号连接名称（必填）。须与 rasphone 中已有的条目名一致，例如 -EntryName "宽带连接"。

.PARAMETER CredentialFile
    可选。DPAPI(LocalMachine) 加密的凭据文件，明文内容为 "账号\n密码"。
    不传则尝试用系统已保存凭据（仅在以条目所属用户身份运行时有效）。

.PARAMETER MaxWaitSeconds
    最长等待/重试秒数，默认 120。

.PARAMETER RetryIntervalSeconds
    重试间隔秒数，默认 5。

.PARAMETER LogFile
    日志路径，默认脚本同目录 AutoDial-PPPoE.log（约 256KB 轮转为 .old）。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\AutoDial-PPPoE.ps1 -EntryName "宽带连接"
    # 已连接时应退出码 0，日志“已连接，无需拨号”。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\AutoDial-PPPoE.ps1 -EntryName '不存在的条目' -MaxWaitSeconds 5
    # 应退出码 3（623），不会真的拨号。

.NOTES
    必须以 UTF-8 with BOM 保存。rasdial 命令行传密码会短暂出现在进程参数中，
    这是 rasdial 的固有限制；凭据文件本身已用 DPAPI 加密并限制 ACL。
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$EntryName = '',
    [string]$CredentialFile = '',
    [ValidateRange(0, 3600)]
    [int]$MaxWaitSeconds = 120,
    [ValidateRange(1, 300)]
    [int]$RetryIntervalSeconds = 5,
    [string]$LogFile = ''
)

$ErrorActionPreference = 'Continue'

if (-not $LogFile) { $LogFile = Join-Path $PSScriptRoot 'AutoDial-PPPoE.log' }

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding((Get-Culture).TextInfo.OEMCodePage)
} catch { }

function Write-Log {
    param([string]$Level, [string]$Message)
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt 256KB)) {
            Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.old') -Force
        }
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    } catch { }
    Write-Output $line
}

if (-not $EntryName) {
    Write-Log 'ERROR' '请通过 -EntryName 指定拨号条目名称，例如 -EntryName "宽带连接"。'
    exit 4
}

function Read-DpapiCredential {
    param([string]$Path)
    Add-Type -AssemblyName System.Security
    $blob = [IO.File]::ReadAllBytes($Path)
    $plain = [Security.Cryptography.ProtectedData]::Unprotect($blob, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    $text = [Text.Encoding]::UTF8.GetString($plain)
    $parts = $text -split "`n", 2
    if ($parts.Count -lt 2 -or $parts[0] -eq '') { throw '凭据内容格式错误（应为 账号\n密码）' }
    return @{ User = $parts[0]; Pass = $parts[1] }
}

function Test-EntryConnected {
    param([string]$Name)
    $connProfile = Get-NetConnectionProfile -InterfaceAlias $Name -ErrorAction SilentlyContinue
    if ($connProfile) { return $true }
    $listing = (& rasdial.exe 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in ($listing -split "`r?`n")) {
            if ($line.Trim() -eq $Name) { return $true }
        }
    }
    return $false
}

function Invoke-RasDial {
    param([string[]]$RasArgs)
    $output = (& rasdial.exe @RasArgs 2>&1 | Out-String)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $output.Trim() }
}

# ---------- 单实例互斥（Global 优先，回退 Local；处理被遗弃的互斥） ----------
$mutex = $null
try {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\AutoDialPPPoE_SingleInstance')
} catch {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\AutoDialPPPoE_SingleInstance')
}
$hasLock = $false
try {
    try { $hasLock = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) {
        Write-Log 'INFO' '已有实例在运行，本次直接退出。'
        exit 0
    }

    # ---------- 读取凭据 ----------
    $user = $null
    $pass = $null
    if ($CredentialFile) {
        if (-not (Test-Path -LiteralPath $CredentialFile)) {
            Write-Log 'ERROR' "凭据文件不存在：$CredentialFile"
            exit 4
        }
        try {
            $cred = Read-DpapiCredential -Path $CredentialFile
            $user = $cred.User
            $pass = $cred.Pass
        } catch {
            Write-Log 'ERROR' "凭据解密失败（需以本机 SYSTEM/管理员身份运行）：$_"
            exit 4
        }
    }

    # ---------- 主循环 ----------
    $deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
    while ($true) {
        if (Test-EntryConnected -Name $EntryName) {
            Write-Log 'INFO' "『$EntryName』已连接，无需拨号。"
            exit 0
        }
        if ((Get-Date) -ge $deadline) {
            Write-Log 'ERROR' "等待 $MaxWaitSeconds 秒后仍未连接，放弃（检查网线、光猫、账号或全局电话簿条目）。"
            exit 1
        }

        Write-Log 'INFO' "开始拨号『$EntryName』..."
        if ($user) {
            $result = Invoke-RasDial -RasArgs @($EntryName, $user, $pass)
        } else {
            $result = Invoke-RasDial -RasArgs @($EntryName)
        }

        if ($result.Code -eq 0) {
            Start-Sleep -Seconds 2
            if (Test-EntryConnected -Name $EntryName) {
                Write-Log 'INFO' '拨号成功，网络已就绪。'
                exit 0
            }
            Write-Log 'WARN' 'rasdial 返回 0 但尚未检测到连接，继续重试。'
        }
        elseif ($result.Code -eq 691) {
            Write-Log 'ERROR' '认证失败（691）：账号/密码错误或宽带欠费，停止重试。'
            exit 2
        }
        elseif ($result.Code -eq 623) {
            Write-Log 'ERROR' "找不到拨号条目（623）：『$EntryName』不在当前账户可见的电话簿中。SYSTEM 运行请确认安装器已把条目写入全局电话簿。"
            exit 3
        }
        else {
            Write-Log 'WARN' ('拨号失败，错误码 {0}（开机初期网卡未就绪属正常，稍后重试）。rasdial 输出：{1}' -f $result.Code, $result.Output)
        }

        Start-Sleep -Seconds $RetryIntervalSeconds
    }
}
finally {
    if ($hasLock) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}