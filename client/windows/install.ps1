<#
.SYNOPSIS
  Install usbip-stream.ps1 for Vibepollo, its watch task, and print the prep commands to add.

.DESCRIPTION
  Run from this repo in an Administrator PowerShell:

    powershell -ExecutionPolicy Bypass -File client\windows\install.ps1
    powershell -ExecutionPolicy Bypass -File client\windows\install.ps1 -Server 192.168.1.117
    powershell -ExecutionPolicy Bypass -File client\windows\install.ps1 -Devices 28de:1304,37d7:6001,2dc8:3106
    powershell -ExecutionPolicy Bypass -File client\windows\install.ps1 -Uninstall

  It copies the script to C:\ProgramData\pi-setup, registers the scheduled
  task "pi-setup usbip watch" (runs at startup as SYSTEM and re-attaches
  dongles that drop during a stream), checks that usbip-win2 is installed and
  that the Pi answers, and prints the "do" and "undo" commands to paste into
  Vibepollo. Nothing is changed in Vibepollo itself.
#>
[CmdletBinding()]
param(
  [string]$Server = 'pilab-living',
  # USB IDs to attach (see usbip-stream.ps1); the default is the script's own.
  [string[]]$Devices,
  [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$dest = Join-Path $env:ProgramData 'pi-setup'
$script = Join-Path $dest 'usbip-stream.ps1'
$usbip = Join-Path $env:ProgramFiles 'USBip\usbip.exe'
$taskName = 'pi-setup usbip watch'

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { throw 'Run this from an Administrator PowerShell.' }

if ($Uninstall) {
  if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
  }
  if (Test-Path $script) { Remove-Item $script -Force }
  Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $dest 'usbip-stream.active')
  Write-Host "Removed $script and the '$taskName' task. Also delete the usbip-stream commands from Vibepollo's Command Preparations."
  exit 0
}

New-Item -ItemType Directory -Force -Path $dest | Out-Null
Copy-Item -Force (Join-Path $PSScriptRoot 'usbip-stream.ps1') $script
Write-Host "Installed $script"

if (Test-Path $usbip) {
  Write-Host "Found usbip-win2 at $usbip"
  Write-Host "Devices $Server exports right now:"
  & $usbip list -r $Server
  if ($LASTEXITCODE -ne 0) { Write-Warning "$Server did not answer. Check the name, or use -Server <IP address>." }
} else {
  Write-Warning "usbip-win2 is not installed ($usbip is missing). Install it from https://github.com/vadimgrn/usbip-win2/releases first."
}

$arg = ''
if ($Server -ne 'pilab-living') { $arg += " -Server $Server" }
if ($Devices) { $arg += " -Devices $($Devices -join ',')" }
$base = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""

# The watch task: at startup, so it also runs when a stream starts after
# Wake-on-LAN with nobody logged in. Restarted if it ever stops.
$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
  -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" watch -AtStartup$arg"
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 `
  -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
  -StartWhenAvailable -MultipleInstances IgnoreNew
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
  Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
}
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal `
  -Settings $settings -Description 'Re-attaches USB/IP dongles from the Pi that drop during a stream (pi-setup)' -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Write-Host "Registered and started the '$taskName' scheduled task"
Write-Host ''
Write-Host 'In Vibepollo: Configuration > General > Command Preparations > Add, then:'
Write-Host "  Do command:    $base attach$arg"
Write-Host "  Undo command:  $base detach$arg"
Write-Host '  Tick "Run as administrator" (elevated), then Save and Apply.'
