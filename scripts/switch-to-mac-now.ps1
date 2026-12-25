param(
    [ValidateNotNullOrEmpty()]
    [ValidateRange(1, 6)]
    [int[]]$HidppDevices = @(3, 5),
    [ValidateRange(1, 3)]
    [int]$TargetChannel = 2,
    [ValidateRange(1, 3)]
    [int]$MouseTargetChannel,
    [switch]$SamsungG80SD,
    [switch]$LgDisplay,
    [switch]$IdleDP,
    [string]$SamsungTargetInput = 'HDMI2',
    [string]$SamsungHost = '',
    [string]$SamsungConfigPath = (Join-Path $env:LOCALAPPDATA 'WinMacSwitcher\samsung-tizen.json'),
    [int]$SamsungTimeoutMs = 6000,
    [string]$HidppPath = '',
    [int]$HidppTimeoutMs = 1500,
    [int]$DelayAfterEachDeviceMs = 250,
    [string]$SwitchCommand = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\writeValueToDisplay.exe'),
    [string[]]$SwitchArguments = @('0', '0xD1', '0xF4', '0x50'),
    [string]$LogPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'logs\switch-to-mac-now.log'),
    [switch]$DisplayFirst,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $logDir = Split-Path -Parent $LogPath
    if ($logDir -and -not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    Write-Host $line
}

function Initialize-Hidpp {
    $probePath = Join-Path $PSScriptRoot 'logi-hidpp-probe.ps1'
    if (-not (Test-Path -LiteralPath $probePath)) {
        throw "找不到 HID++ 探测脚本: $probePath"
    }

    . $probePath -Library

    if (-not $HidppPath) {
        $candidate = [LogiHidppProbe]::Enumerate() |
            Where-Object {
                $_.VendorID -eq 0x046D -and
                $_.ProductID -eq 0xC548 -and
                $_.UsagePage -eq 0xFF00 -and
                $_.OutputReportByteLength -ge 20
            } |
            Select-Object -First 1

        if (-not $candidate) {
            throw '没有找到 Logitech C548 的 HID++ 长报告接口。'
        }

        $script:HidppPath = $candidate.Path
    }

    Write-Log "HID++ 路径: $HidppPath"
}

function Invoke-SamsungNetworkSwitch {
    $tizenScript = Join-Path $PSScriptRoot 'samsung-tizen-remote.ps1'
    if (-not (Test-Path -LiteralPath $tizenScript)) {
        Write-Log '未找到 samsung-tizen-remote.ps1，回退为等待 Mac HDMI-CEC 切源。若未切换，请用遥控器选择 HDMI 2。' '警告'
        return $true
    }

    . $tizenScript -Library
    $cfg = [SamsungTizenRemote]::LoadConfig($SamsungConfigPath)
    if ($SamsungHost) { $cfg.host = $SamsungHost }
    $desiredInput = if ($SamsungTargetInput) { $SamsungTargetInput } elseif ($cfg.targetInput) { $cfg.targetInput } else { 'HDMI2' }

    if ($DryRun) {
        try {
            $sources = [SamsungTizenRemote]::GetExtSources($cfg, $SamsungConfigPath, $SamsungTimeoutMs)
            $active = ($sources | Where-Object { $_.CurrentSource } | Select-Object -First 1)
            $activeText = if ($active) { $active.Port } else { '未知/主页' }
            Write-Log "演练模式: 三星 Tizen 网络连接正常 (host=$($cfg.host):$($cfg.port), 当前信号源=$activeText, 计划切向=$desiredInput)" '动作'
            return $true
        }
        catch {
            Write-Log "演练模式: 三星 Tizen 网络状态查询失败: $($_.Exception.Message)" '警告'
            return $false
        }
    }

    Write-Log "正在通过三星 Tizen 局域网接口将显示器切到 $desiredInput ..." '动作'
    $swResult = [SamsungTizenRemote]::SwitchToInput($cfg, $SamsungConfigPath, $desiredInput, $SamsungTimeoutMs)
    if ($swResult.Success) {
        Write-Log "[$($swResult.Method)] $($swResult.Message)" '动作'
        return $true
    }

    Write-Log "三星 Tizen 网络切源失败: $($swResult.Message)" '错误'
    return $false
}

function Invoke-DisplaySwitch {
    if ($SamsungG80SD) {
        $netOk = Invoke-SamsungNetworkSwitch
        if (-not $IdleDP) { return $netOk }
        if ($DryRun) {
            Write-Log '演练模式下不会让 Windows 显示输出待机。'
            return $netOk
        }
        # SC_MONITORPOWER affects every active output. Require one G80SD
        # on external DisplayPort, and two positively disconnected slots.
        $monitors = @(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorID -Filter 'Active=True')
        $links = @(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorConnectionParams -Filter 'Active=True')
        if ($monitors.Count -ne 1 -or $links.Count -ne 1 -or
            $monitors[0].InstanceName -ne $links[0].InstanceName -or
            $links[0].VideoOutputTechnology -ne 10 -or
            [Text.Encoding]::ASCII.GetString([byte[]]$monitors[0].UserFriendlyName) -notmatch 'G80SD') {
            Write-Log '未确认只有一台通过 DP 连接的 G80SD，保留当前显示输出。' '警告'
            return $true
        }
        Start-Sleep -Milliseconds 900
        foreach ($device in $HidppDevices) {
            $state = [LogiHidppProbe]::Ping($HidppPath, $device, 600)
            if ($state -notlike 'offline-or-unreachable error=0x0[478]') {
                Write-Log "未确认 slot $device 离线 ($state)，保留当前显示输出。" '警告'
                return $true
            }
        }
        Add-Type -Namespace DeskSwitcher -Name Display -MemberDefinition @'
        [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError=true)]
        public static extern System.IntPtr SendMessageTimeout(System.IntPtr hWnd, uint msg,
            System.IntPtr wParam, System.IntPtr lParam, uint flags, uint timeout, out System.UIntPtr result);
'@
        $reply = [UIntPtr]::Zero
        $sent = [DeskSwitcher.Display]::SendMessageTimeout([IntPtr]0xffff, 0x112,
            [IntPtr]0xf170, [IntPtr]2, 2, 1000, [ref]$reply)
        Write-Log "已请求 Windows 显示输出待机。下次键鼠回连后移动鼠标可唤醒 DP。请求结果 $sent"
        return ($netOk -and ($sent -ne [IntPtr]::Zero))
    }
    if (-not (Test-Path -LiteralPath $SwitchCommand)) {
        Write-Log "找不到显示器切换程序: $SwitchCommand" '错误'
        return $false
    }

    if ($DryRun) {
        Write-Log "演练模式: 将会运行 `"$SwitchCommand`" $($SwitchArguments -join ' ')" '动作'
        return $true
    }

    Write-Log "正在切换显示器: `"$SwitchCommand`" $($SwitchArguments -join ' ')" '动作'
    try {
        Push-Location (Split-Path -Parent $SwitchCommand)
        try {
            & $SwitchCommand @SwitchArguments
            $exitCode = $LASTEXITCODE
        }
        finally {
            Pop-Location
        }

        Write-Log "显示器切换程序退出码: $exitCode" '动作'
        return ($exitCode -eq 0)
    }
    catch {
        Write-Log "显示器切换失败: $($_.Exception.Message)" '错误'
        return $false
    }
}

function Invoke-LogiSwitch {
    $switchedCount = 0
    $failedDevices = @()
    foreach ($device in $HidppDevices) {
        $channel = if ($device -eq 5 -and $MouseTargetChannel) { $MouseTargetChannel } else { $TargetChannel }
        $targetHostIndex = $channel - 1
        Write-Log "slot $device 目标信道 $channel (HID++ host index $targetHostIndex)"
        if ($DryRun) {
            $info = [LogiHidppProbe]::HostsInfo($HidppPath, $device, $HidppTimeoutMs)
            Write-Log "演练模式: slot $device $info" '动作'
            $switchedCount++
        }
        else {
            $result = [LogiHidppProbe]::ChangeHost($HidppPath, $device, $targetHostIndex, $HidppTimeoutMs)
            if ($result -notlike '已发送 CHANGE_HOST*' -and $result -notlike 'sent CHANGE_HOST*') {
                Start-Sleep -Milliseconds 200
                $result = [LogiHidppProbe]::ChangeHost($HidppPath, $device, $targetHostIndex, $HidppTimeoutMs)
            }
            Write-Log "slot $device $result" '动作'
            if ($result -like '已发送 CHANGE_HOST*' -or $result -like 'sent CHANGE_HOST*') {
                $switchedCount++
            }
            else {
                $failedDevices += $device
            }
        }

        if ($DelayAfterEachDeviceMs -gt 0) {
            Start-Sleep -Milliseconds $DelayAfterEachDeviceMs
        }
    }

    if ($failedDevices.Count -gt 0 -and $switchedCount -gt 0) {
        Write-Log "slot $($failedDevices -join ',') 当前休眠或已离线，已有 $switchedCount 台设备成功切往 Mac，继续切换显示器。" '警告'
    }

    return ($switchedCount -gt 0)
}

if ($SamsungG80SD -and $LgDisplay) {
    throw '不能同时指定 -SamsungG80SD 和 -LgDisplay。'
}

$autoDetectedMonitor = ''
if (-not $SamsungG80SD -and -not $LgDisplay -and
    -not $PSBoundParameters.ContainsKey('SwitchCommand') -and
    -not $PSBoundParameters.ContainsKey('SwitchArguments')) {
    try {
        $activeMonitors = @(Get-CimInstance -Namespace root/wmi -ClassName WmiMonitorID -Filter 'Active=True' -ErrorAction Stop)
        $monitorNames = @(
            foreach ($m in $activeMonitors) {
                if ($m.UserFriendlyName) {
                    ([Text.Encoding]::ASCII.GetString([byte[]]$m.UserFriendlyName)).Trim([char]0)
                }
            }
        ) | Where-Object { $_ }
        if ($monitorNames) {
            $autoDetectedMonitor = $monitorNames -join ', '
            if ($monitorNames -match 'G80SD') {
                $SamsungG80SD = $true
            }
        }
    }
    catch {
        $autoDetectedMonitor = "WMI 查询失败: $($_.Exception.Message)"
    }
}

if ($IdleDP -and (-not $SamsungG80SD -or $DisplayFirst -or ($HidppDevices -join ',') -ne '3,5')) {
    throw 'DP 待机只适用于三星 G80SD 双设备切换，且必须先切键鼠。'
}
if ($SamsungG80SD -and -not $MouseTargetChannel -and -not $PSBoundParameters.ContainsKey('TargetChannel')) {
    $MouseTargetChannel = 3
}
Write-Log "手动切换开始"
if ($autoDetectedMonitor) {
    Write-Log "显示器识别: $autoDetectedMonitor (三星G80SD模式=$SamsungG80SD)"
}
$mouseLog = if ($MouseTargetChannel) { $MouseTargetChannel } else { $TargetChannel }
Write-Log "目标信道=$TargetChannel (鼠标=$mouseLog); HID++ slots=$($HidppDevices -join ','); HID++超时=${HidppTimeoutMs}ms; 三星G80SD=$SamsungG80SD; DP待机=$IdleDP; 先切显示器=$DisplayFirst; 演练模式=$DryRun"
if (-not $SamsungG80SD) {
    Write-Log "显示器命令: `"$SwitchCommand`" $($SwitchArguments -join ' ')"
}

Initialize-Hidpp

if ($DisplayFirst) {
    $displayOk = Invoke-DisplaySwitch
    $logiOk = Invoke-LogiSwitch
}
else {
    $logiOk = Invoke-LogiSwitch
    $displayOk = $logiOk -and (Invoke-DisplaySwitch)
}

if ($logiOk -and $displayOk) {
    Write-Log "手动切换完成" '动作'
    exit 0
}

Write-Log "手动切换完成，但有错误: Logitech成功=$logiOk 显示器成功=$displayOk" '错误'
exit 1
