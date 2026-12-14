#Requires -Version 5.1
param(
    [switch]$Apply,
    [switch]$EventTriggered,
    [switch]$Scan,
    [switch]$Status,
    [switch]$InstallTask,
    [switch]$UninstallTask
)

$ErrorActionPreference = 'Stop'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigPath = Join-Path $ScriptDir 'config.json'
$LogPath = Join-Path $ScriptDir 'guard.log'
$TaskName = 'GpuAcDcGuard_System'
$DefaultMinCoreMHz = 405

function Write-Log {
    param([string]$Message)
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -Path $LogPath -Value "[$ts] $Message" -Encoding UTF8 -ErrorAction SilentlyContinue
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Resolve-NvidiaSmi {
    $cmd = Get-Command 'nvidia-smi.exe' -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and $cmd.Source) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'),
        (Join-Path $env:ProgramFiles 'NVIDIA Corporation\NVSMI\nvidia-smi.exe')
    )
    foreach ($p in $candidates) {
        if (Test-Path $p) { return $p }
    }
    throw "未找到 nvidia-smi.exe，请确认本机装有 NVIDIA 独立显卡且已正常安装驱动。"
}

$NvidiaSmiExe = Resolve-NvidiaSmi

function Get-PowerMode {
    try {
        $bat = Get-CimInstance -Namespace 'root\WMI' -ClassName 'BatteryStatus' -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $bat) {
            if ($bat.PowerOnline) { return 'AC' } else { return 'DC' }
        }
    } catch {}
    try {
        $b2 = Get-CimInstance -ClassName 'Win32_Battery' -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $b2) {
            if ($b2.BatteryStatus -in 2, 6, 7, 8, 9) { return 'AC' } else { return 'DC' }
        }
    } catch {}
    return 'AC'
}

function Get-DefaultConfig {
    return [ordered]@{
        enabled = $true
        ac = [ordered]@{
            core_min_mhz = 405
            core_max_mhz = 0
            mem_min_mhz  = 0
            mem_max_mhz  = 0
        }
        dc = [ordered]@{
            core_min_mhz = 405
            core_max_mhz = 997
            mem_min_mhz  = 0
            mem_max_mhz  = 0
        }
    }
}

function Load-Config {
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content -Path $ConfigPath -Raw -Encoding UTF8
            $obj = $raw | ConvertFrom-Json
            return [ordered]@{
                enabled = [bool]$obj.enabled
                ac = [ordered]@{
                    core_min_mhz = [int]$obj.ac.core_min_mhz
                    core_max_mhz = [int]$obj.ac.core_max_mhz
                    mem_min_mhz  = [int]$obj.ac.mem_min_mhz
                    mem_max_mhz  = [int]$obj.ac.mem_max_mhz
                }
                dc = [ordered]@{
                    core_min_mhz = [int]$obj.dc.core_min_mhz
                    core_max_mhz = [int]$obj.dc.core_max_mhz
                    mem_min_mhz  = [int]$obj.dc.mem_min_mhz
                    mem_max_mhz  = [int]$obj.dc.mem_max_mhz
                }
            }
        } catch {
            Write-Warning "配置文件解析失败，已使用默认配置: $_"
        }
    }
    return Get-DefaultConfig
}

function Save-Config {
    param($Config)
    $json = $Config | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($ConfigPath, $json, [System.Text.UTF8Encoding]::new($false))
}

function Get-GpuSnapshot {
    $line = & $NvidiaSmiExe --query-gpu=name,vbios_version,pstate,clocks.gr,clocks.mem,power.draw,enforced.power.limit,temperature.gpu --format=csv,noheader 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "nvidia-smi 执行失败: $line"
    }
    $parts = ($line | Select-Object -First 1) -split ',\s*'
    return [pscustomobject]@{
        Name       = $parts[0]
        VBIOS      = $parts[1]
        PState     = $parts[2]
        CoreMHz    = $parts[3]
        MemMHz     = $parts[4]
        PowerW     = $parts[5]
        LimitW     = $parts[6]
        TempC      = $parts[7]
    }
}

function Get-SupportedClockTable {
    $lines = & $NvidiaSmiExe --query-supported-clocks=mem,gr --format=csv,noheader 2>&1
    if ($LASTEXITCODE -ne 0) {
        return @()
    }
    $pairs = @(foreach ($l in $lines) {
        if ($l -match '(\d+)\s*MHz,\s*(\d+)\s*MHz') {
            [pscustomobject]@{ Mem = [int]$Matches[1]; Gr = [int]$Matches[2] }
        }
    })
    if ($pairs.Count -eq 0) {
        return @()
    }
    $tiers = @($pairs | Group-Object Mem | Sort-Object { [int]$_.Name } | ForEach-Object {
        $grs = @($_.Group.Gr | Sort-Object -Unique)
        $steps = @()
        for ($i = 1; $i -lt $grs.Count; $i++) { $steps += ($grs[$i] - $grs[$i - 1]) }
        $stepStr = (($steps | Select-Object -Unique) -join '/')
        [pscustomobject]@{
            VRAM_MHz   = [int]$_.Name
            CoreMin    = $grs[0]
            CoreMax    = $grs[-1]
            StepMHz    = if ($stepStr) { "$stepStr MHz" } else { "-" }
            CoreCount  = $grs.Count
            AllCores   = $grs
        }
    })
    return $tiers
}

function Resolve-NearestClock {
    param([int]$Target, [int[]]$Allowed)
    if ($Target -le 0 -or -not $Allowed -or $Allowed.Count -eq 0) { return $Target }
    $best = $Allowed[0]
    $bestDiff = [math]::Abs($Target - $best)
    foreach ($v in $Allowed) {
        $d = [math]::Abs($Target - $v)
        if ($d -lt $bestDiff) {
            $best = $v
            $bestDiff = $d
        }
    }
    return $best
}

function Show-SupportedClocks {
    $gpu = Get-GpuSnapshot
    $tiers = @(Get-SupportedClockTable)
    Write-Host ""
    Write-Host "=== 显卡信息 ===" -ForegroundColor Cyan
    Write-Host ("型号: {0} | VBIOS: {1} | 当前: {2} 核心 {3} / 显存 {4} / {5} (墙 {6}) / {7}C" -f $gpu.Name, $gpu.VBIOS, $gpu.PState, $gpu.CoreMHz, $gpu.MemMHz, $gpu.PowerW, $gpu.LimitW, $gpu.TempC)
    Write-Host ""
    Write-Host "=== 可调节显存档位 & 核心频率档位 ===" -ForegroundColor Cyan
    if ($tiers.Count -eq 0) {
        Write-Host "当前驱动未公开离散频率表 (返回 N/A)，可直接输入目标频率（如 800~1000），驱动会自动对齐到内部合法档位。" -ForegroundColor Yellow
        Write-Host ""
        return
    }
    $tiers | Select-Object @{n='显存档位(MHz)';e={$_.VRAM_MHz}},
                           @{n='核心最低(MHz)';e={$_.CoreMin}},
                           @{n='核心最高(MHz)';e={$_.CoreMax}},
                           @{n='核心档位数';e={$_.CoreCount}},
                           @{n='步进';e={$_.StepMHz}} | Format-Table -AutoSize

    $allCores = ($tiers | Sort-Object CoreCount -Descending | Select-Object -First 1).AllCores
    $samples = @(405, 600, 700, 750, 850, 950, 1000, 1117, 1200, 1500, 1800, 2100) | ForEach-Object { Resolve-NearestClock -Target $_ -Allowed $allCores } | Select-Object -Unique
    Write-Host ("常用核心上限参考档位(MHz): " + ($samples -join ', ')) -ForegroundColor Yellow
    Write-Host ("可选显存档位(MHz): " + (($tiers.VRAM_MHz) -join ', ') + "  (建议日常填 0 不锁显存，防止带宽腰斩)") -ForegroundColor Yellow
    Write-Host ""
}

function Apply-GpuPolicy {
    param($Config, [string]$ForcedMode = '', [switch]$ForceReset)

    if ($ForceReset) {
        $r1 = & $NvidiaSmiExe -rgc 2>&1
        $r2 = & $NvidiaSmiExe -rmc 2>&1
        Write-Log "FORCE_RESET: rgc=[$r1] rmc=[$r2]"
        return "已恢复显卡核心与显存为默认满血状态"
    }

    if (-not $Config.enabled) {
        Write-Log "SKIP: config.enabled=false"
        return "当前策略未启用，跳过应用"
    }

    $mode = if ($ForcedMode) { $ForcedMode } else { Get-PowerMode }
    $prof = if ($mode -eq 'AC') { $Config.ac } else { $Config.dc }
    $tiers = @(Get-SupportedClockTable)
    $allCores = if ($tiers.Count -gt 0) { ($tiers | Sort-Object CoreCount -Descending | Select-Object -First 1).AllCores } else { @() }
    $allMems = if ($tiers.Count -gt 0) { [int[]]$tiers.VRAM_MHz } else { @() }
    $fallbackMinCore = if ($allCores.Count -gt 0) { $allCores[0] } else { $DefaultMinCoreMHz }

    $msgs = @()
    if ([int]$prof.core_max_mhz -gt 0) {
        $rawMin = if ([int]$prof.core_min_mhz -gt 0) { [int]$prof.core_min_mhz } else { $fallbackMinCore }
        $cMin = Resolve-NearestClock -Target $rawMin -Allowed $allCores
        $cMax = Resolve-NearestClock -Target ([int]$prof.core_max_mhz) -Allowed $allCores
        if ($cMin -gt $cMax) { $cMin = [math]::Min($fallbackMinCore, $cMax) }
        $out = & $NvidiaSmiExe -lgc "$cMin,$cMax" 2>&1
        if ($LASTEXITCODE -ne 0) {
            if ("$out" -match 'not supported') {
                throw "锁定核心频率失败（该显卡不支持 -lgc，需 GTX 16 / RTX 20 系及更新架构）: $out"
            }
            throw "锁定核心频率失败: $out"
        }
        $msgs += "核心锁定 ${cMin}-${cMax} MHz"
    } else {
        $out = & $NvidiaSmiExe -rgc 2>&1
        $msgs += "核心默认(不锁)"
    }

    if ([int]$prof.mem_max_mhz -gt 0) {
        $fallbackMinMem = if ($allMems.Count -gt 0) { $allMems[0] } else { 405 }
        $mMin = if ([int]$prof.mem_min_mhz -gt 0) { Resolve-NearestClock -Target ([int]$prof.mem_min_mhz) -Allowed $allMems } else { $fallbackMinMem }
        $mMax = Resolve-NearestClock -Target ([int]$prof.mem_max_mhz) -Allowed $allMems
        if ($mMin -gt $mMax) { $mMin = [math]::Min($fallbackMinMem, $mMax) }
        $out = & $NvidiaSmiExe -lmc "$mMin,$mMax" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "锁定显存频率失败: $out" }
        $msgs += "显存锁定 ${mMin}-${mMax} MHz"
    } else {
        $out = & $NvidiaSmiExe -rmc 2>&1
        $msgs += "显存默认(不锁)"
    }

    $summary = "[$mode] 已应用: " + ($msgs -join ' | ')
    Write-Log $summary
    return $summary
}

function Get-StartupTaskState {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $t) { return '未安装' }
    return "已安装 ($($t.State), SYSTEM 系统级启动 + 拔插电源/睡眠唤醒秒切)"
}

function Install-SystemStartupTask {
    if (-not (Test-IsAdmin)) { throw "需要管理员权限才能注册系统级开机自启任务。" }

    $psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $argsXml = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Apply -EventTriggered"
    $argsEsc = [System.Security.SecurityElement]::Escape($argsXml)

    $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>GPU AC/DC Emergency Guard - Runs as SYSTEM at Boot, AC/DC switch (Event 105), S3/S4 Resume (Event 1), and Modern Standby S0 Resume (Event 507)</Description>
  </RegistrationInfo>
  <Triggers>
    <BootTrigger>
      <Enabled>true</Enabled>
    </BootTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=105]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=507]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <Priority>4</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$psExe</Command>
      <Arguments>$argsEsc</Arguments>
    </Exec>
  </Actions>
</Task>
"@

    $tmpXml = Join-Path $env:TEMP 'GpuAcDcGuard_System.xml'
    [System.IO.File]::WriteAllText($tmpXml, $xml, [System.Text.Encoding]::Unicode)
    try {
        $null = schtasks.exe /Create /TN $TaskName /XML $tmpXml /F 2>&1
        if ($LASTEXITCODE -ne 0) { throw "schtasks 注册失败 (ExitCode=$LASTEXITCODE)" }
    } finally {
        Remove-Item $tmpXml -Force -ErrorAction SilentlyContinue
    }
    Write-Log "INSTALLED system startup task: $TaskName"
}

function Uninstall-SystemStartupTask {
    if (-not (Test-IsAdmin)) { throw "需要管理员权限才能卸载系统级任务。" }
    $null = schtasks.exe /Delete /TN $TaskName /F 2>&1
    Write-Log "UNINSTALLED system startup task: $TaskName"
}

function Format-ProfileLine {
    param([string]$Label, $Prof)
    $c = if ([int]$Prof.core_max_mhz -gt 0) { "锁 $($Prof.core_min_mhz)-$($Prof.core_max_mhz) MHz" } else { "默认满血(不锁)" }
    $m = if ([int]$Prof.mem_max_mhz -gt 0) { "锁 $($Prof.mem_min_mhz)-$($Prof.mem_max_mhz) MHz" } else { "默认(不锁)" }
    return "$Label : 核心 [$c] | 显存 [$m]"
}

function Edit-ProfileInteractive {
    param([string]$Label, $Prof, $Tiers)
    $tierList = @($Tiers)
    $allCores = if ($tierList.Count -gt 0) { ($tierList | Sort-Object CoreCount -Descending | Select-Object -First 1).AllCores } else { @() }
    $allMems = if ($tierList.Count -gt 0) { [int[]]$tierList.VRAM_MHz } else { @() }
    $minCore = if ($allCores.Count -gt 0) { $allCores[0] } else { $DefaultMinCoreMHz }
    $minMem = if ($allMems.Count -gt 0) { $allMems[0] } else { 405 }

    Write-Host ""
    Write-Host "--- 编辑 $Label 配置 (直接回车保留当前值，填 0 表示恢复默认不锁) ---" -ForegroundColor Cyan
    if ($allCores.Count -gt 0) {
        Write-Host ("合法核心范围: {0}~{1} MHz | 合法显存档位: {2} MHz" -f $allCores[0], $allCores[-1], ($allMems -join '/')) -ForegroundColor DarkGray
    } else {
        Write-Host "当前驱动未返回离散频率表 (N/A)，直接输入目标频率即可（建议离电核心 800~1000 MHz，显存填 0）。" -ForegroundColor DarkGray
    }

    $inCoreMax = Read-Host "核心最高频率 MHz [当前: $($Prof.core_max_mhz)]"
    if ($inCoreMax -ne '') {
        $val = [int]$inCoreMax
        if ($val -gt 0) {
            $snapped = Resolve-NearestClock -Target $val -Allowed $allCores
            if ($snapped -ne $val) { Write-Host "  -> 已自动对齐到最近合法档位: $snapped MHz" -ForegroundColor Yellow }
            $Prof.core_max_mhz = $snapped
            $Prof.core_min_mhz = $minCore
        } else {
            $Prof.core_max_mhz = 0
            $Prof.core_min_mhz = $minCore
        }
    }

    $inMemMax = Read-Host "显存最高档位 MHz (强烈推荐填 0 不锁) [当前: $($Prof.mem_max_mhz)]"
    if ($inMemMax -ne '') {
        $val = [int]$inMemMax
        if ($val -gt 0) {
            $snapped = Resolve-NearestClock -Target $val -Allowed $allMems
            if ($snapped -ne $val) { Write-Host "  -> 已自动对齐到最近合法显存档位: $snapped MHz" -ForegroundColor Yellow }
            $Prof.mem_max_mhz = $snapped
            $Prof.mem_min_mhz = $minMem
        } else {
            $Prof.mem_max_mhz = 0
            $Prof.mem_min_mhz = 0
        }
    }
    return $Prof
}

# === Non-interactive CLI modes ===
if ($Scan) {
    Show-SupportedClocks
    exit 0
}
if ($Status) {
    $cfg = Load-Config
    $gpu = Get-GpuSnapshot
    $pm = Get-PowerMode
    Write-Host ("电源状态: {0} | 策略启用: {1} | 开机自启: {2}" -f $pm, $cfg.enabled, (Get-StartupTaskState))
    Write-Host ("显卡实时: {0} | {1} | 核心 {2} | 显存 {3} | {4} / 墙 {5} | {6}C" -f $gpu.Name, $gpu.PState, $gpu.CoreMHz, $gpu.MemMHz, $gpu.PowerW, $gpu.LimitW, $gpu.TempC)
    Write-Host (Format-ProfileLine 'AC(插电)' $cfg.ac)
    Write-Host (Format-ProfileLine 'DC(电池)' $cfg.dc)
    exit 0
}
if ($InstallTask) {
    Install-SystemStartupTask
    Write-Host "已安装系统级开机自启任务 ($TaskName)" -ForegroundColor Green
    exit 0
}
if ($UninstallTask) {
    Uninstall-SystemStartupTask
    Write-Host "已移除系统级开机自启任务 ($TaskName)" -ForegroundColor Yellow
    exit 0
}
if ($Apply) {
    try {
        if ($EventTriggered) {
            Start-Sleep -Milliseconds 400
        }
        $cfg = Load-Config
        $mode1 = Get-PowerMode
        $res = Apply-GpuPolicy -Config $cfg -ForcedMode $mode1
        if ($EventTriggered) {
            $mode2 = Get-PowerMode
            if ($mode2 -ne $mode1) {
                $res = Apply-GpuPolicy -Config $cfg -ForcedMode $mode2
            }
        }
        Write-Host $res
        exit 0
    } catch {
        Write-Log "ERROR: $_"
        Write-Error $_
        exit 1
    }
}

# === Interactive Menu ===
if (-not (Test-IsAdmin)) {
    Write-Host "正在请求管理员权限..." -ForegroundColor Yellow
    Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" `
        -Verb RunAs
    exit 0
}

try {
    $cfg = Load-Config
    $tiers = @(Get-SupportedClockTable)
} catch {
    Write-Host ("初始化失败: " + $_) -ForegroundColor Red
    Read-Host "按回车键退出"
    exit 1
}

while ($true) {
    $pm = Get-PowerMode
    try {
        $gpu = Get-GpuSnapshot
    } catch {
        Write-Host ("读取显卡状态失败（请检查独显是否已在设备管理器中启用）: " + $_) -ForegroundColor Red
        Read-Host "按回车键退出"
        exit 1
    }
    $taskState = Get-StartupTaskState
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host " 显卡 AC/DC 应急调频工具  (NVIDIA NVML / SYSTEM 级触发)" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host (" 显卡实时 : {0} | {1} | 核心 {2} | 显存 {3} | {4} (墙 {5}) | {6}C" -f $gpu.Name, $gpu.PState, $gpu.CoreMHz, $gpu.MemMHz, $gpu.PowerW, $gpu.LimitW, $gpu.TempC)
    Write-Host (" 当前电源 : {0}   | 策略总开关: {1}" -f $(if($pm -eq 'AC'){'AC (插电)'}else{'DC (纯电池)'}), $(if($cfg.enabled){'已启用'}else{'未启用'})) -ForegroundColor Yellow
    Write-Host (" 开机自启 : {0}" -f $taskState)
    Write-Host (" " + (Format-ProfileLine 'AC(插电)' $cfg.ac))
    Write-Host (" " + (Format-ProfileLine 'DC(电池)' $cfg.dc))
    Write-Host "------------------------------------------------------------"
    Write-Host " [1] 扫描并列出全部显存/核心可调节档位"
    Write-Host " [2] 修改 AC (插电) 配置"
    Write-Host " [3] 修改 DC (电池) 配置"
    Write-Host " [4] 保存并启用 (立即按当前 AC/DC 状态生效)"
    Write-Host " [5] 开启 / 关闭【系统级开机自启 + 插拔电源自动秒切】"
    Write-Host " [6] 一键恢复显卡默认满血并停用策略"
    Write-Host " [0] 退出"
    Write-Host "------------------------------------------------------------"

    $choice = Read-Host "请选择操作"
    try {
        switch ($choice) {
            '1' {
                Show-SupportedClocks
            }
            '2' {
                $cfg.ac = Edit-ProfileInteractive -Label 'AC(插电)' -Prof $cfg.ac -Tiers $tiers
                Save-Config $cfg
                Write-Host "AC 配置已保存（选 [4] 保存并启用后生效）" -ForegroundColor Green
            }
            '3' {
                $cfg.dc = Edit-ProfileInteractive -Label 'DC(电池)' -Prof $cfg.dc -Tiers $tiers
                Save-Config $cfg
                Write-Host "DC 配置已保存（选 [4] 保存并启用后生效）" -ForegroundColor Green
            }
            '4' {
                $cfg.enabled = $true
                Save-Config $cfg
                $msg = Apply-GpuPolicy -Config $cfg
                Write-Host $msg -ForegroundColor Green
            }
            '5' {
                $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                if ($null -eq $existing) {
                    Install-SystemStartupTask
                    Write-Host "已开启：SYSTEM 最高优先级开机启动 + 拔插电源(Event 105) + 传统/S0现代待机唤醒自动秒切！" -ForegroundColor Green
                } else {
                    Uninstall-SystemStartupTask
                    Write-Host "已关闭系统级开机自启任务。" -ForegroundColor Yellow
                }
            }
            '6' {
                $cfg.enabled = $false
                Save-Config $cfg
                $msg = Apply-GpuPolicy -Config $cfg -ForceReset
                Write-Host $msg -ForegroundColor Yellow
            }
            '0' {
                break
            }
            default {
                Write-Host "无效选项，请重新输入。" -ForegroundColor Red
            }
        }
        if ($choice -eq '0') { break }
    } catch {
        Write-Host ("操作失败: " + $_) -ForegroundColor Red
    }
}
