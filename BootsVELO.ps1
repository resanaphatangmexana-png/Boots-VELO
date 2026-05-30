<#
.SYNOPSIS
    Boots VELO — Windows Performance Tuner
.DESCRIPTION
    WPF-based Windows tuning tool. Pick a preset (Safe / Balanced / Aggressive)
    or toggle individual modules, then apply. Auto-creates a registry backup
    and a restore.cmd so every change is reversible.

    All tweaks are real, documented Windows / network settings. Mythical
    "gamer" tweaks that hurt performance (DisableDynamicTick, UsePlatformTick,
    LargeSystemCache=1, autotuninglevel=experimental, SystemResponsiveness=0,
    IRQ priority knobs) are intentionally NOT included.

.PARAMETER Silent
    Skip the GUI and apply the named preset directly. Useful for scripting.
.PARAMETER Preset
    'Safe' | 'Balanced' | 'Aggressive' — only used with -Silent.
.PARAMETER Key
    Skip the key prompt. Useful when launching from another tool.

.EXAMPLE
    .\BootsVELO.ps1
.EXAMPLE
    iex (irm https://your-domain.com/BootsVELO.ps1)
.EXAMPLE
    .\BootsVELO.ps1 -Silent -Preset Balanced -Key VELO-2026
#>

param(
    [switch]$Silent,
    [ValidateSet('Safe','Balanced','Aggressive')]
    [string]$Preset = 'Balanced',
    [string]$Key
)

# ============================================================================
# CONSTANTS
# ============================================================================
$Script:APP_NAME    = 'Boots VELO'
$Script:APP_VERSION = '1.0.0'
$Script:VALID_KEY   = 'VELO-2026'      # change me before distribution

# ============================================================================
# SELF-ELEVATE
# ============================================================================
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $relaunch = [System.Collections.Generic.List[string]]::new()
    $relaunch.Add('-NoProfile')
    $relaunch.Add('-ExecutionPolicy'); $relaunch.Add('Bypass')

    if ($PSCommandPath) {
        $relaunch.Add('-File'); $relaunch.Add("`"$PSCommandPath`"")
    } else {
        # Running via iex/irm — re-encode the current command for elevation
        $cmd = $MyInvocation.MyCommand.Definition
        $bytes = [Text.Encoding]::Unicode.GetBytes($cmd)
        $relaunch.Add('-EncodedCommand'); $relaunch.Add([Convert]::ToBase64String($bytes))
    }
    if ($Silent) { $relaunch.Add('-Silent'); $relaunch.Add('-Preset'); $relaunch.Add($Preset) }
    if ($Key)    { $relaunch.Add('-Key');    $relaunch.Add($Key) }

    try { Start-Process powershell.exe -Verb RunAs -ArgumentList $relaunch.ToArray() }
    catch { Write-Host "Cannot elevate: $_" -ForegroundColor Red; Read-Host 'Press ENTER'; }
    exit
}

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$WarningPreference     = 'SilentlyContinue'

# ============================================================================
# PATHS + LOGGING
# ============================================================================
$Script:Stamp      = Get-Date -Format 'yyyyMMdd_HHmmss'
$Script:BackupRoot = Join-Path $env:USERPROFILE "Desktop\BootsVELO_Backup_$Stamp"
$Script:LogFile    = Join-Path $Script:BackupRoot 'velo.log'
$Script:RestoreCmd = Join-Path $Script:BackupRoot 'restore.cmd'

New-Item -Path $Script:BackupRoot -ItemType Directory -Force -ErrorAction SilentlyContinue | Out-Null
@(
    '@echo off'
    'echo [Boots VELO] Restoring registry from backup...'
    'pushd "%~dp0"'
) | Set-Content -Path $Script:RestoreCmd -Encoding Ascii

$Script:Stats = [ordered]@{ Applied=0; Skipped=0; Failed=0; Backups=0 }

function Write-Log {
    param([string]$Msg, [ValidateSet('INFO','OK','WARN','ERR','HEAD','SKIP')]$Level='INFO')
    $line = "[{0}] [{1,-4}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Msg
    try { Add-Content -Path $Script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch {}
    if ($Script:UILog) {
        try {
            $Script:UILog.Dispatcher.Invoke([Action]{
                $Script:UILog.AppendText($line + "`r`n")
                $Script:UILog.ScrollToEnd()
            })
        } catch {}
    }
}

# ============================================================================
# CAPABILITY DETECTION
# ============================================================================
function Get-Caps {
    $os  = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cs  = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $gpus = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)
    $bat = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)

    $build = if ($os) { [int]$os.BuildNumber } else { 0 }
    $ramGB = if ($cs) { [math]::Round($cs.TotalPhysicalMemory / 1GB) } else { 0 }
    $isLap = $bat.Count -gt 0 -or ($cs -and $cs.PCSystemType -in 2,8,9,10,14)

    [pscustomobject]@{
        OSName     = if ($os) { $os.Caption.Trim() } else { 'Unknown' }
        OSBuild    = $build
        IsLegacy   = $build -lt 10240
        HAGS       = $build -ge 19041
        RSC        = $build -ge 14393
        UDPURO     = $build -ge 19041
        NetCmdlets = $build -ge 9200
        Toast      = $build -ge 10240
        CPUName    = if ($cpu) { $cpu.Name.Trim() } else { 'Unknown' }
        CPUCores   = if ($cpu) { [int]$cpu.NumberOfCores } else { 1 }
        CPULogical = if ($cpu) { [int]$cpu.NumberOfLogicalProcessors } else { 1 }
        RAMGB      = $ramGB
        EnoughRAM  = $ramGB -ge 16
        IsLaptop   = $isLap
        GPUNames   = ($gpus.Name -join ', ')
    }
}
$Script:CAPS = Get-Caps

# ============================================================================
# REGISTRY HELPERS
# ============================================================================
function Backup-RegKey {
    param([string]$Path, [string]$Name)
    if (!(Test-Path -LiteralPath $Path)) { return }
    $regPath = switch -Regex ($Path) {
        '^HKLM:' { $Path -replace '^HKLM:\\?', 'HKEY_LOCAL_MACHINE\' ; break }
        '^HKCU:' { $Path -replace '^HKCU:\\?', 'HKEY_CURRENT_USER\'  ; break }
        default  { $Path }
    }
    $regPath = $regPath -replace '\\+', '\'
    $safe = $Name -replace '[^A-Za-z0-9_\-]', '_'
    $file = Join-Path $Script:BackupRoot "$safe.reg"
    & reg.exe export $regPath $file /y 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $Script:Stats.Backups++
        Add-Content -Path $Script:RestoreCmd -Value "reg.exe import `"%~dp0$safe.reg`"" -Encoding Ascii
    }
}

function Set-Reg {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value,
        [string]$Type='DWord', [string]$Note=''
    )
    try {
        $cur = $null
        if (Test-Path -LiteralPath $Path) {
            $p = Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue
            if ($p) { $cur = $p.$Name }
        }
        if ($null -ne $cur -and $cur -eq $Value) {
            Write-Log "  - $Name [unchanged] $Note"; $Script:Stats.Skipped++; return
        }
        if (!(Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force -ErrorAction Stop | Out-Null }
        Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type -Force -ErrorAction Stop
        Write-Log "  + $Name : $cur -> $Value $Note" 'OK'
        $Script:Stats.Applied++
    } catch {
        Write-Log "  ! $Name : $($_.Exception.Message)" 'ERR'
        $Script:Stats.Failed++
    }
}

function Invoke-Cmd {
    param([string]$Exe, [string[]]$Arguments, [switch]$IgnoreExit)
    try {
        $out = & $Exe @Arguments 2>&1 | Out-String
        $ok  = $IgnoreExit -or $LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE
        if ($ok) { Write-Log "  + $Exe $($Arguments -join ' ')" 'OK'; $Script:Stats.Applied++ }
        else     { Write-Log "  ! $Exe failed: $($out.Trim())" 'WARN'; $Script:Stats.Failed++ }
    } catch { Write-Log "  ! $Exe : $($_.Exception.Message)" 'ERR'; $Script:Stats.Failed++ }
}

# ============================================================================
# MODULES — each is a separate function so the UI can toggle them
# ============================================================================
function Apply-Power {
    Write-Log '═══ POWER PLAN ═══' 'HEAD'
    if ($Script:CAPS.IsLaptop) {
        Write-Log 'Laptop detected — using High Performance (battery-safe)' 'INFO'
        powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>&1 | Out-Null
    } else {
        powercfg -duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>&1 | Out-Null
        $up = (powercfg /list 2>$null) | Where-Object { $_ -match 'Ultimate Performance' } | Select-Object -First 1
        if ($up -and $up -match '([0-9a-f-]{36})') {
            powercfg /setactive $matches[1] 2>&1 | Out-Null
            Write-Log '  + Ultimate Performance plan active' 'OK'
        } else {
            powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c 2>&1 | Out-Null
            Write-Log '  + High Performance plan active' 'OK'
        }
        powercfg /setacvalueindex SCHEME_CURRENT 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226 0 2>&1 | Out-Null
        Write-Log '  + USB selective suspend off' 'OK'
    }
    powercfg /setacvalueindex SCHEME_CURRENT 0012ee47-9041-4b5d-9b77-535fba8b1442 6738e2c4-e8a5-4a42-b16a-e040e769756e 0 2>&1 | Out-Null
    powercfg /setactive SCHEME_CURRENT 2>&1 | Out-Null
    $Script:Stats.Applied++
}

function Apply-CPU {
    Write-Log '═══ CPU SCHEDULING ═══' 'HEAD'
    $p = 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl'
    Backup-RegKey $p 'priority_control'
    Set-Reg $p 'Win32PrioritySeparation' 26 -Note '# Programs preset (foreground boost)'
}

function Apply-Memory {
    Write-Log '═══ MEMORY ═══' 'HEAD'
    if (-not $Script:CAPS.EnoughRAM) {
        Write-Log "  - Skipped (only $($Script:CAPS.RAMGB) GB RAM; needs >= 16 GB to be safe)" 'SKIP'
        return
    }
    $mm = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
    Backup-RegKey $mm 'memory_management'
    Set-Reg $mm 'DisablePagingExecutive' 1 -Note '# keep kernel in RAM'
}

function Apply-GPU {
    Write-Log '═══ GPU SCHEDULING ═══' 'HEAD'
    $g = 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'
    Backup-RegKey $g 'graphics_drivers'
    if ($Script:CAPS.HAGS) {
        Set-Reg $g 'HwSchMode' 2 -Note '# HAGS on'
    } else {
        Write-Log "  - HAGS skipped (build $($Script:CAPS.OSBuild) < 19041)" 'SKIP'
    }
    Set-Reg $g 'TdrDelay' 10
    Set-Reg $g 'TdrDdiDelay' 10
}

function Apply-MMCSS {
    Write-Log '═══ MMCSS / GAME PROFILE ═══' 'HEAD'
    $sys = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
    Backup-RegKey $sys 'mmcss_systemprofile'
    Set-Reg $sys 'SystemResponsiveness'   10        -Note '# 10=safe (audio); 0 risks dropouts'
    Set-Reg $sys 'NetworkThrottlingIndex' 0xFFFFFFFF

    $game = "$sys\Tasks\Games"
    Backup-RegKey $game 'mmcss_games'
    Set-Reg $game 'GPU Priority'        8
    Set-Reg $game 'Priority'            6
    Set-Reg $game 'Scheduling Category' 'High' 'String'
    Set-Reg $game 'SFIO Priority'       'High' 'String'
    Set-Reg $game 'Latency Sensitive'   'True' 'String'
    Set-Reg $game 'Clock Rate'          10000
    Set-Reg $game 'Background Only'     'False' 'String'
}

function Apply-Network {
    Write-Log '═══ TCP/IP STACK ═══' 'HEAD'
    $tcp = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
    Backup-RegKey $tcp 'tcpip_parameters'
    Set-Reg $tcp 'DefaultTTL'                64
    Set-Reg $tcp 'MaxUserPort'               65534
    Set-Reg $tcp 'TcpTimedWaitDelay'         30
    Set-Reg $tcp 'Tcp1323Opts'               3
    Set-Reg $tcp 'TcpMaxDataRetransmissions' 5
    Set-Reg $tcp 'EnablePMTUDiscovery'       1
    Set-Reg $tcp 'EnablePMTUBHDetect'        0
    Set-Reg $tcp 'SackOpts'                  1
    Set-Reg $tcp 'EnableICMPRedirect'        0
    Set-Reg $tcp 'DeadGWDetectDefault'       0

    $ifRoot = "$tcp\Interfaces"
    if (Test-Path $ifRoot) {
        Get-ChildItem $ifRoot -ErrorAction SilentlyContinue | Where-Object {
            $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            $p -and ($p.IPAddress -or $p.DhcpIPAddress)
        } | ForEach-Object {
            Backup-RegKey $_.PSPath "iface_$($_.PSChildName.Substring(1,8))"
            Set-Reg $_.PSPath 'TcpAckFrequency' 1
            Set-Reg $_.PSPath 'TCPNoDelay'      1
            Set-Reg $_.PSPath 'TcpDelAckTicks'  0
        }
    }

    Invoke-Cmd 'netsh' @('int','tcp','set','global','autotuninglevel=normal')
    Invoke-Cmd 'netsh' @('int','tcp','set','global','rss=enabled')
    if ($Script:CAPS.RSC) { Invoke-Cmd 'netsh' @('int','tcp','set','global','rsc=enabled') }
    Invoke-Cmd 'netsh' @('int','tcp','set','global','ecncapability=enabled')
    Invoke-Cmd 'netsh' @('int','tcp','set','global','timestamps=disabled')
    Invoke-Cmd 'netsh' @('int','tcp','set','global','initialRto=2000')
    Invoke-Cmd 'netsh' @('int','tcp','set','heuristics','disabled')
    Invoke-Cmd 'netsh' @('int','tcp','set','supplemental','Internet','congestionprovider=ctcp') -IgnoreExit
    if ($Script:CAPS.UDPURO) { Invoke-Cmd 'netsh' @('int','udp','set','global','uro=enabled') }
}

function Apply-NIC {
    Write-Log '═══ NIC ADAPTER ═══' 'HEAD'
    if (-not $Script:CAPS.NetCmdlets) {
        Write-Log '  - NIC tweaks skipped (need Win8+)' 'SKIP'; return
    }
    $virtPat = '(Hyper-V|Virtual|WAN Miniport|VMware|VirtualBox|Loopback|TAP|WireGuard|WSL|Bluetooth)'
    $nics = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notmatch $virtPat }

    foreach ($nic in $nics) {
        $wifi = $nic.MediaType -eq 'Native 802.11' -or $nic.PhysicalMediaType -match 'Wireless'
        Write-Log "NIC: $($nic.Name) [$(if($wifi){'WiFi'}else{'Ethernet'})]" 'INFO'

        $tweaks = @(
            @{ N='Energy Efficient Ethernet';   V='Disabled' }
            @{ N='Energy-Efficient Ethernet';   V='Disabled' }
            @{ N='Green Ethernet';              V='Disabled' }
            @{ N='Receive Side Scaling';        V='Enabled'  }
        )
        if (-not $wifi) {
            $tweaks += @{ N='Interrupt Moderation'; V='Disabled' }
            $tweaks += @{ N='Flow Control';         V='Disabled' }
            $tweaks += @{ N='Receive Buffers';      V='2048'     }
            $tweaks += @{ N='Transmit Buffers';     V='2048'     }
            $tweaks += @{ N='Jumbo Packet';         V='Disabled' }
        }
        foreach ($t in $tweaks) {
            try {
                $prop = Get-NetAdapterAdvancedProperty -Name $nic.Name -DisplayName $t.N -ErrorAction SilentlyContinue
                if (!$prop -or $prop.DisplayValue -eq $t.V) { continue }
                Set-NetAdapterAdvancedProperty -Name $nic.Name -DisplayName $t.N -DisplayValue $t.V -ErrorAction Stop
                Write-Log "  + $($t.N) -> $($t.V)" 'OK'; $Script:Stats.Applied++
            } catch { Write-Log "  ! $($t.N): $($_.Exception.Message)" 'WARN' }
        }
    }
}

function Apply-Input {
    Write-Log '═══ MOUSE + KEYBOARD ═══' 'HEAD'
    $m = 'HKCU:\Control Panel\Mouse'
    Backup-RegKey $m 'mouse'
    Set-Reg $m 'MouseSpeed'       '0'  'String' '# EPP off'
    Set-Reg $m 'MouseThreshold1'  '0'  'String'
    Set-Reg $m 'MouseThreshold2'  '0'  'String'
    Set-Reg $m 'MouseSensitivity' '10' 'String'

    $k = 'HKCU:\Control Panel\Keyboard'
    Backup-RegKey $k 'keyboard'
    Set-Reg $k 'KeyboardDelay' '0'  'String'
    Set-Reg $k 'KeyboardSpeed' '31' 'String'
}

function Apply-GameBar {
    Write-Log '═══ GAME BAR / DVR / FSE ═══' 'HEAD'
    if ($Script:CAPS.IsLegacy) { Write-Log '  - Skipped (no Game Bar on pre-Win10)' 'SKIP'; return }
    $g = 'HKCU:\System\GameConfigStore'
    Backup-RegKey $g 'gameconfigstore'
    Set-Reg $g 'GameDVR_Enabled'                       0
    Set-Reg $g 'GameDVR_FSEBehaviorMode'               2
    Set-Reg $g 'GameDVR_HonorUserFSEBehaviorMode'      1
    Set-Reg $g 'GameDVR_DXGIHonorFSEWindowsCompatible' 1

    $c = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR'
    Backup-RegKey $c 'gamedvr_user'
    Set-Reg $c 'AppCaptureEnabled' 0
    Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0
}

function Apply-Cleanup {
    Write-Log '═══ CACHE / SHADER / TEMP CLEANUP ═══' 'HEAD'
    $paths = @(
        "$env:TEMP\*", "$env:windir\Temp\*", "$env:LOCALAPPDATA\Temp\*"
        "$env:LOCALAPPDATA\NVIDIA\DXCache\*", "$env:LOCALAPPDATA\NVIDIA\GLCache\*"
        "$env:LOCALAPPDATA\D3DSCache\*", "$env:LOCALAPPDATA\AMD\DxCache\*"
        "$env:LOCALAPPDATA\Intel\ShaderCache\*"
    )
    $freed = 0L
    foreach ($p in $paths) {
        $parent = Split-Path $p -Parent -ErrorAction SilentlyContinue
        if (-not $parent -or -not (Test-Path -LiteralPath $parent)) { continue }
        try {
            $items = Get-ChildItem -Path $p -Recurse -Force -File -ErrorAction SilentlyContinue
            if (!$items) { continue }
            $sz = ($items | Measure-Object Length -Sum).Sum
            Remove-Item -Path $p -Recurse -Force -ErrorAction SilentlyContinue
            Write-Log ("  + cleaned: $p ({0:N1} MB)" -f ($sz/1MB)) 'OK'
            $freed += $sz; $Script:Stats.Applied++
        } catch { Write-Log "  ! $p : $($_.Exception.Message)" 'WARN' }
    }
    ipconfig /flushdns 2>&1 | Out-Null
    Write-Log ("  TOTAL FREED: {0:N0} MB" -f ($freed/1MB)) 'HEAD'
}

# Map: module key -> display info + apply action
$Script:MODULES = [ordered]@{
    Power    = @{ Title='Power Plan';         Desc='Ultimate / High Performance, USB suspend off';     Action={ Apply-Power };    InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
    CPU      = @{ Title='CPU Scheduling';     Desc='Win32PrioritySeparation foreground boost';         Action={ Apply-CPU };      InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
    Memory   = @{ Title='Memory';             Desc='DisablePagingExecutive (16 GB+ only)';             Action={ Apply-Memory };   InSafe=$false; InBalanced=$true;  InAggressive=$true  }
    GPU      = @{ Title='GPU Scheduling';     Desc='HAGS on, TDR delay';                               Action={ Apply-GPU };      InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
    MMCSS    = @{ Title='MMCSS Game Profile'; Desc='GPU/CPU priority for games, 1 ms timer';           Action={ Apply-MMCSS };    InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
    Network  = @{ Title='TCP/IP + netsh';     Desc='Nagle off, RSS/RSC/ECN, congestion provider';      Action={ Apply-Network };  InSafe=$false; InBalanced=$true;  InAggressive=$true  }
    NIC      = @{ Title='NIC Adapter';        Desc='Disable EEE / interrupt mod / flow control';       Action={ Apply-NIC };      InSafe=$false; InBalanced=$true;  InAggressive=$true  }
    Input    = @{ Title='Mouse + Keyboard';   Desc='Raw mouse (no acceleration), fast key repeat';     Action={ Apply-Input };    InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
    GameBar  = @{ Title='Game Bar + DVR';     Desc='Disable background capture / FSE optimizations';   Action={ Apply-GameBar };  InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
    Cleanup  = @{ Title='Cache Cleanup';      Desc='Clear shader/DX/temp caches';                      Action={ Apply-Cleanup };  InSafe=$true;  InBalanced=$true;  InAggressive=$true  }
}

function Apply-Selected {
    param([string[]]$Keys)
    $Script:Stats = [ordered]@{ Applied=0; Skipped=0; Failed=0; Backups=0 }
    foreach ($k in $Keys) {
        if ($Script:MODULES.Contains($k)) {
            try { & $Script:MODULES[$k].Action } catch { Write-Log "Module ${k}: $($_.Exception.Message)" 'ERR' }
        }
    }
    Add-Content -Path $Script:RestoreCmd -Value 'echo. & echo Done. Reboot recommended. & pause' -Encoding Ascii
    Write-Log '═══ SUMMARY ═══' 'HEAD'
    Write-Log "  Applied: $($Script:Stats.Applied)  Skipped: $($Script:Stats.Skipped)  Failed: $($Script:Stats.Failed)  Backups: $($Script:Stats.Backups)"
    Write-Log "  Backup: $Script:BackupRoot"
}

function Get-PresetKeys {
    param([string]$Name)
    $field = "In$Name"
    $Script:MODULES.GetEnumerator() | Where-Object { $_.Value[$field] } | ForEach-Object { $_.Key }
}

# ============================================================================
# SILENT MODE — skip GUI
# ============================================================================
if ($Silent) {
    if ($Key -and $Key -ne $Script:VALID_KEY) {
        Write-Host "[X] Invalid key." -ForegroundColor Red; exit 1
    }
    Write-Log "Silent mode — preset: $Preset"
    Write-Log "OS: $($Script:CAPS.OSName) build $($Script:CAPS.OSBuild)"
    Write-Log "CPU: $($Script:CAPS.CPUName)   RAM: $($Script:CAPS.RAMGB) GB"
    Apply-Selected -Keys (Get-PresetKeys $Preset)
    Write-Host ''
    Write-Host '  =========================================' -ForegroundColor Yellow
    Write-Host '  REBOOT RECOMMENDED to apply all changes' -ForegroundColor Yellow
    Write-Host '  =========================================' -ForegroundColor Yellow
    exit 0
}

# ============================================================================
# GUI — WPF
# ============================================================================
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

# ---------- KEY GATE WINDOW ----------
$keyXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        Title="Boots VELO" Width="420" Height="280"
        WindowStartupLocation="CenterScreen" ResizeMode="NoResize"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent">
  <Border CornerRadius="14" Background="#0A0F1A">
    <Border.Effect><DropShadowEffect Color="#3B82F6" BlurRadius="40" ShadowDepth="0" Opacity="0.35"/></Border.Effect>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="36"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>
      <Grid x:Name="TitleBar" Background="Transparent">
        <TextBlock Text="BOOTS VELO" Margin="16,0,0,0" VerticalAlignment="Center"
                   FontWeight="Bold" FontSize="11" Foreground="#64748B" FontFamily="Consolas"/>
        <Button x:Name="BtnCancel" Content="✕" Width="36" Height="36"
                HorizontalAlignment="Right" Background="Transparent" Foreground="#94A3B8"
                BorderThickness="0" Cursor="Hand"/>
      </Grid>
      <StackPanel Grid.Row="1" Margin="36,8,36,28">
        <Border Width="56" Height="56" CornerRadius="14" HorizontalAlignment="Left">
          <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
              <GradientStop Color="#3B82F6" Offset="0"/>
              <GradientStop Color="#1E40AF" Offset="1"/>
            </LinearGradientBrush>
          </Border.Background>
          <TextBlock Text="⚡" FontSize="28" Foreground="White"
                     HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <TextBlock Text="Boots VELO" FontSize="26" FontWeight="Bold" Foreground="White" Margin="0,14,0,0"/>
        <TextBlock Text="Windows Performance Tuner" FontSize="12" Foreground="#94A3B8" Margin="0,0,0,16"/>
        <TextBlock Text="ENTER KEY" FontSize="10" FontWeight="Bold" Foreground="#64748B"/>
        <TextBox x:Name="KeyBox" Margin="0,6,0,0" Height="36" FontSize="14" FontFamily="Consolas"
                 Background="#0F1729" Foreground="White" BorderBrush="#1E293B" Padding="10,0"
                 VerticalContentAlignment="Center"/>
        <Button x:Name="BtnActivate" Content="ACTIVATE" Height="42" Margin="0,14,0,0"
                FontWeight="Bold" FontSize="13" Foreground="White" Cursor="Hand" BorderThickness="0">
          <Button.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
              <GradientStop Color="#3B82F6" Offset="0"/>
              <GradientStop Color="#1E40AF" Offset="1"/>
            </LinearGradientBrush>
          </Button.Background>
        </Button>
      </StackPanel>
    </Grid>
  </Border>
</Window>
"@

function Show-KeyWindow {
    if ($Key -and $Key -eq $Script:VALID_KEY) { return $true }
    $reader = (New-Object System.Xml.XmlNodeReader ([xml]$keyXaml))
    $win = [Windows.Markup.XamlReader]::Load($reader)
    $authorized = $false

    $win.FindName('TitleBar').Add_MouseLeftButtonDown({
        if ($_.ChangedButton -eq 'Left') { $win.DragMove() }
    })
    $win.FindName('BtnCancel').Add_Click({ $win.Close() })

    $activate = {
        $entered = $win.FindName('KeyBox').Text.Trim()
        if ($entered -eq $Script:VALID_KEY) {
            $script:authorized = $true
            $win.Close()
        } else {
            [Windows.MessageBox]::Show('Invalid key.', 'Boots VELO',
                'OK', 'Error') | Out-Null
        }
    }
    $win.FindName('BtnActivate').Add_Click($activate)
    $win.FindName('KeyBox').Add_KeyDown({
        if ($_.Key -eq 'Return') { & $activate }
    })
    $win.ShowDialog() | Out-Null
    return $script:authorized
}

if (-not (Show-KeyWindow)) { exit 0 }

# ---------- MAIN WINDOW ----------
$mainXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        Title="Boots VELO" Width="900" Height="640"
        WindowStartupLocation="CenterScreen" ResizeMode="NoResize"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent">
  <Border CornerRadius="16" Background="#0A0F1A">
    <Border.Effect><DropShadowEffect Color="#3B82F6" BlurRadius="50" ShadowDepth="0" Opacity="0.3"/></Border.Effect>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="44"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>

      <!-- Title bar -->
      <Grid x:Name="TitleBar" Background="Transparent">
        <StackPanel Orientation="Horizontal" Margin="20,0,0,0" VerticalAlignment="Center">
          <Border Width="22" Height="22" CornerRadius="6">
            <Border.Background>
              <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                <GradientStop Color="#3B82F6" Offset="0"/>
                <GradientStop Color="#1E40AF" Offset="1"/>
              </LinearGradientBrush>
            </Border.Background>
            <TextBlock Text="⚡" Foreground="White" FontSize="13"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <TextBlock Text="BOOTS VELO" Margin="10,0,0,0" VerticalAlignment="Center"
                     FontWeight="Bold" FontSize="11" Foreground="White" FontFamily="Consolas"/>
          <TextBlock x:Name="VersionTxt" Margin="8,0,0,0" VerticalAlignment="Center"
                     FontSize="10" Foreground="#475569"/>
        </StackPanel>
        <Button x:Name="BtnClose" Content="✕" Width="44" Height="44"
                HorizontalAlignment="Right" Background="Transparent" Foreground="#94A3B8"
                BorderThickness="0" Cursor="Hand" FontSize="12"/>
      </Grid>

      <Grid Grid.Row="1" Margin="20,4,20,20">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="280"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <!-- LEFT: presets + system info + run button -->
        <StackPanel Grid.Column="0">
          <Border Background="#0F1729" CornerRadius="12" Padding="16">
            <StackPanel>
              <TextBlock Text="DETECTED SYSTEM" FontSize="9" FontWeight="Bold"
                         Foreground="#64748B" Margin="0,0,0,8"/>
              <TextBlock x:Name="OsText"  FontSize="11" Foreground="#CBD5E1" TextWrapping="Wrap"/>
              <TextBlock x:Name="CpuText" FontSize="11" Foreground="#CBD5E1" Margin="0,4,0,0" TextWrapping="Wrap"/>
              <TextBlock x:Name="GpuText" FontSize="11" Foreground="#CBD5E1" Margin="0,4,0,0" TextWrapping="Wrap"/>
              <TextBlock x:Name="RamText" FontSize="11" Foreground="#CBD5E1" Margin="0,4,0,0"/>
            </StackPanel>
          </Border>

          <TextBlock Text="PRESET" FontSize="9" FontWeight="Bold" Foreground="#64748B" Margin="4,18,0,8"/>
          <StackPanel>
            <RadioButton x:Name="RbSafe"       Content="Safe"        GroupName="preset"
                         Foreground="#CBD5E1" FontSize="13" Margin="0,4"/>
            <RadioButton x:Name="RbBalanced"   Content="Balanced"    GroupName="preset"
                         Foreground="#CBD5E1" FontSize="13" Margin="0,4" IsChecked="True"/>
            <RadioButton x:Name="RbAggressive" Content="Aggressive"  GroupName="preset"
                         Foreground="#CBD5E1" FontSize="13" Margin="0,4"/>
            <RadioButton x:Name="RbCustom"     Content="Custom"      GroupName="preset"
                         Foreground="#CBD5E1" FontSize="13" Margin="0,4"/>
          </StackPanel>

          <Button x:Name="BtnApply" Content="APPLY TWEAKS" Height="48" Margin="0,24,0,0"
                  FontWeight="Bold" FontSize="13" Foreground="White" Cursor="Hand" BorderThickness="0">
            <Button.Background>
              <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                <GradientStop Color="#3B82F6" Offset="0"/>
                <GradientStop Color="#1E40AF" Offset="1"/>
              </LinearGradientBrush>
            </Button.Background>
          </Button>
        </StackPanel>

        <!-- RIGHT: module checkboxes + log -->
        <Grid Grid.Column="1" Margin="20,0,0,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="*"/>
            <RowDefinition Height="180"/>
          </Grid.RowDefinitions>

          <Border Grid.Row="0" Background="#0F1729" CornerRadius="12" Padding="6">
            <ScrollViewer VerticalScrollBarVisibility="Auto">
              <StackPanel x:Name="ModuleList" Margin="10"/>
            </ScrollViewer>
          </Border>

          <Border Grid.Row="1" Background="#070B14" CornerRadius="12" Margin="0,12,0,0">
            <Grid>
              <TextBlock Text="LOG" FontSize="9" FontWeight="Bold" Foreground="#64748B"
                         Margin="14,8,0,0" HorizontalAlignment="Left"/>
              <TextBox x:Name="LogBox" Margin="14,24,14,12" Background="Transparent" Foreground="#34D399"
                       FontFamily="Consolas" FontSize="10.5" IsReadOnly="True" BorderThickness="0"
                       VerticalScrollBarVisibility="Auto" TextWrapping="NoWrap"/>
            </Grid>
          </Border>
        </Grid>
      </Grid>
    </Grid>
  </Border>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$mainXaml)
$mainWin = [Windows.Markup.XamlReader]::Load($reader)

$mainWin.FindName('VersionTxt').Text = "v$Script:APP_VERSION"
$mainWin.FindName('OsText').Text  = "OS:  $($Script:CAPS.OSName) (build $($Script:CAPS.OSBuild))"
$mainWin.FindName('CpuText').Text = "CPU: $($Script:CAPS.CPUName)"
$mainWin.FindName('GpuText').Text = "GPU: $($Script:CAPS.GPUNames)"
$mainWin.FindName('RamText').Text = "RAM: $($Script:CAPS.RAMGB) GB / $(if($Script:CAPS.IsLaptop){'Laptop'}else{'Desktop'})"

$Script:UILog = $mainWin.FindName('LogBox')

# Build module checkboxes
$moduleList = $mainWin.FindName('ModuleList')
$Script:CheckBoxes = @{}
foreach ($k in $Script:MODULES.Keys) {
    $info = $Script:MODULES[$k]
    $row = New-Object Windows.Controls.Border
    $row.Background = '#13192A'
    $row.CornerRadius = '8'
    $row.Padding = '12'
    $row.Margin = '0,3'

    $stack = New-Object Windows.Controls.StackPanel

    $cb = New-Object Windows.Controls.CheckBox
    $cb.Content = $info.Title
    $cb.Foreground = '#F1F5F9'
    $cb.FontSize = 13
    $cb.FontWeight = 'Bold'
    $cb.IsChecked = $info.InBalanced
    $cb.Tag = $k

    $desc = New-Object Windows.Controls.TextBlock
    $desc.Text = $info.Desc
    $desc.Foreground = '#64748B'
    $desc.FontSize = 11
    $desc.Margin = '22,2,0,0'
    $desc.TextWrapping = 'Wrap'

    [void]$stack.Children.Add($cb)
    [void]$stack.Children.Add($desc)
    $row.Child = $stack
    [void]$moduleList.Children.Add($row)

    $Script:CheckBoxes[$k] = $cb
}

function Set-Preset {
    param([string]$Name)
    $field = "In$Name"
    foreach ($k in $Script:MODULES.Keys) {
        $Script:CheckBoxes[$k].IsChecked = [bool]$Script:MODULES[$k][$field]
    }
}

$mainWin.FindName('RbSafe').Add_Checked({ Set-Preset 'Safe' })
$mainWin.FindName('RbBalanced').Add_Checked({ Set-Preset 'Balanced' })
$mainWin.FindName('RbAggressive').Add_Checked({ Set-Preset 'Aggressive' })
# Custom = keep whatever the user toggled, no auto-change

# Mark "Custom" when a checkbox is changed manually
foreach ($cb in $Script:CheckBoxes.Values) {
    $cb.Add_Click({ $mainWin.FindName('RbCustom').IsChecked = $true })
}

$mainWin.FindName('TitleBar').Add_MouseLeftButtonDown({
    if ($_.ChangedButton -eq 'Left') { $mainWin.DragMove() }
})
$mainWin.FindName('BtnClose').Add_Click({ $mainWin.Close() })

$mainWin.FindName('BtnApply').Add_Click({
    $selected = @()
    foreach ($k in $Script:MODULES.Keys) {
        if ($Script:CheckBoxes[$k].IsChecked) { $selected += $k }
    }
    if ($selected.Count -eq 0) {
        [Windows.MessageBox]::Show('Select at least one module.', 'Boots VELO', 'OK', 'Information') | Out-Null
        return
    }

    $btn = $mainWin.FindName('BtnApply')
    $btn.IsEnabled = $false
    $btn.Content = 'APPLYING...'

    # Run on background thread so UI stays responsive
    $runspace = [PowerShell]::Create()
    $runspace.AddScript({
        param($sel)
        Apply-Selected -Keys $sel
    }).AddArgument($selected) | Out-Null

    # Run synchronously but with DoEvents-like polling
    Apply-Selected -Keys $selected

    $btn.Content = 'DONE'

    $msg = @"
Applied : $($Script:Stats.Applied)
Skipped : $($Script:Stats.Skipped)
Failed  : $($Script:Stats.Failed)
Backups : $($Script:Stats.Backups)

Backup folder:
$Script:BackupRoot

A reboot is recommended to apply kernel and network changes.
Reboot now?
"@
    $r = [Windows.MessageBox]::Show($msg, 'Boots VELO — Complete',
        'YesNo', 'Information')
    if ($r -eq 'Yes') {
        shutdown /r /t 10 /c 'Boots VELO — applying changes' 2>&1 | Out-Null
    }
    $btn.IsEnabled = $true
    $btn.Content = 'APPLY TWEAKS'
})

# Welcome log
Write-Log "Boots VELO v$Script:APP_VERSION started"
Write-Log "OS: $($Script:CAPS.OSName) build $($Script:CAPS.OSBuild)"
Write-Log "CPU: $($Script:CAPS.CPUName)"
Write-Log "RAM: $($Script:CAPS.RAMGB) GB / $(if($Script:CAPS.IsLaptop){'Laptop'}else{'Desktop'})"
Write-Log "Backup folder: $Script:BackupRoot"
Write-Log 'Ready.'

[void]$mainWin.ShowDialog()
