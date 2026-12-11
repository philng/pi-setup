<#
.SYNOPSIS
  Attach the controller dongles a Raspberry Pi exports over USB/IP while a game stream runs.

.DESCRIPTION
  Meant for Vibepollo's (or Apollo/Sunshine's) "Command Preparations":

    do:    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\pi-setup\usbip-stream.ps1" attach
    undo:  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\pi-setup\usbip-stream.ps1" detach

  with "Run as administrator" (elevated) ticked, plus a scheduled task that
  runs "watch" at startup (install.ps1 sets all of it up).

  Dongles are picked by USB ID (vendor:product, -Devices), not by the port
  they're plugged into on the Pi, so moving one to another port changes nothing.

  attach  marks the stream as running and attaches every wanted device the Pi
          exports. A device attached somewhere drops off the Pi's export list,
          so "attach the wanted ones that are exportable" is all it takes. If
          the Pi doesn't answer yet (the PC just woke up), it keeps trying for
          -TimeoutSeconds.
  detach  marks the stream as over, stops any pending attach attempts and
          detaches every USB/IP device, handing the dongles back to the Pi.
  watch   runs forever (the scheduled task). While a stream runs it checks the
          Pi every -IntervalSeconds and attaches any wanted device that has
          dropped off: a Pi reboot, a network blip, a dongle replugged into
          another port. Between streams it leaves the dongles alone, so a Linux
          PC can have them. -AtStartup forgets a stream left marked as running
          by a reboot.

  attach and detach always exit 0: a failing "do" command would stop the
  stream from starting, and a stream without the dongles is better than no
  stream. Everything is logged to C:\ProgramData\pi-setup\usbip-stream.log.

.EXAMPLE
  .\usbip-stream.ps1 attach -Server 192.168.1.117
.EXAMPLE
  .\usbip-stream.ps1 attach -Devices 28de:1304,37d7:6001,2dc8:3106
.EXAMPLE
  .\usbip-stream.ps1 attach -Devices all
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory, Position = 0)]
  [ValidateSet('attach', 'detach', 'watch')]
  [string]$Action,

  # The Pi's name or IP address.
  [string]$Server = $(if ($env:USBIP_SERVER) { $env:USBIP_SERVER } else { 'pilab-living' }),

  # USB IDs (vvvv:pppp, as in `usbip list -r`) to attach, or "all" for everything
  # the Pi exports. Default: the Steam Controller Puck and the Flydigi dongle.
  [string[]]$Devices = $(if ($env:USBIP_DEVICES) { $env:USBIP_DEVICES -split ',' } else { @('28de:1304', '37d7:6001') }),

  # How long attach keeps retrying while the Pi or the network isn't up yet.
  [int]$TimeoutSeconds = 20,

  # How often watch checks for dropped dongles during a stream.
  [int]$IntervalSeconds = 5,

  # watch: started by the scheduled task at boot, so no stream can be running yet.
  [switch]$AtStartup,

  # watch: stop after this many checks (0 = never; for tests).
  [int]$Rounds = 0,

  [string]$UsbipExe = $(if ($env:USBIP_EXE) { $env:USBIP_EXE } else { Join-Path $env:ProgramFiles 'USBip\usbip.exe' }),

  [string]$LogFile = $(if ($env:USBIP_STREAM_LOG) { $env:USBIP_STREAM_LOG } else { Join-Path $env:ProgramData 'pi-setup\usbip-stream.log' })
)

$ErrorActionPreference = 'Continue'
# "A stream is running" marker, next to the log.
$StateFile = Join-Path (Split-Path -Parent $LogFile) 'usbip-stream.active'
# powershell.exe -File passes "-Devices a,b" as one string, so split on commas too.
$Devices = @($Devices | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
$AllDevices = $Devices -contains 'all'

function Write-Log([string]$Message) {
  $line = '{0:yyyy-MM-dd HH:mm:ss} {1} {2}' -f (Get-Date), $Action, $Message
  # Straight to the console, so it never mixes into a function's return value.
  [Console]::Out.WriteLine($line)
  try {
    $dir = Split-Path -Parent $LogFile
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    # Keep the log small: start over once it passes 1 MB.
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Remove-Item $LogFile -Force }
    Add-Content -Path $LogFile -Value $line
  } catch { }
}

function Invoke-Usbip([string[]]$Arguments) {
  $out = & $UsbipExe @Arguments 2>&1 | ForEach-Object { "$_" }
  [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Output = @($out) }
}

# Wanted devices from `usbip list -r`, as {BusId, Id}. Lines look like
#   "      1-1.3: Valve Software : unknown product (28de:1304)"
# $null if the Pi doesn't answer.
function Get-Wanted {
  $r = Invoke-Usbip @('list', '-r', $Server)
  if (-not $r.Ok) { return $null }
  , @($r.Output | ForEach-Object {
      if ($_ -match '^\s+(\d+-[\d.]+):\s.*\(([0-9a-fA-F]{4}:[0-9a-fA-F]{4})\)\s*$') {
        $id = $Matches[2].ToLowerInvariant()
        if ($AllDevices -or $Devices -contains $id) { [pscustomobject]@{ BusId = $Matches[1]; Id = $id } }
      }
    })
}

# One pass: attach every wanted device the Pi exports right now.
# Returns $null if the Pi didn't answer, else the number that failed.
function Invoke-AttachPass([hashtable]$Seen) {
  $wanted = Get-Wanted
  if ($null -eq $wanted) { return $null }
  $failed = 0
  foreach ($d in $wanted) {
    if ($Seen.ContainsKey($d.Id)) { continue }  # attached on an earlier try
    $r = Invoke-Usbip @('attach', '-r', $Server, '-b', $d.BusId)
    if ($r.Ok) { $Seen[$d.Id] = $true; Write-Log "attached ${Server}:$($d.BusId) ($($d.Id))" }
    else { $failed++; Write-Log "could not attach ${Server}:$($d.BusId) ($($d.Id)): $($r.Output -join ' ')" }
  }
  $failed
}

function Invoke-Attach {
  New-Item -ItemType File -Force -Path $StateFile | Out-Null
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  $seen = @{}
  while ($true) {
    $failed = Invoke-AttachPass $seen
    if ($null -eq $failed) { Write-Log "$Server is not answering yet" }
    elseif ($failed -eq 0) { break }
    if ((Get-Date) -ge $deadline) {
      Write-Log "gave up after $TimeoutSeconds s; the stream starts without the missing devices"
      break
    }
    Start-Sleep -Seconds 2
  }
  if (-not $AllDevices) {
    $missing = @($Devices | Where-Object { -not $seen.ContainsKey($_) })
    if ($missing) {
      Write-Log "not attached: $($missing -join ', ') ($Server doesn't export it: unplugged, already attached here, or held by another PC)"
    }
  }
}

function Invoke-Detach {
  Remove-Item -Force -ErrorAction SilentlyContinue $StateFile
  # Pending background attach attempts would grab the dongles again.
  $null = Invoke-Usbip @('attach', '--stop-all')
  $r = Invoke-Usbip @('detach', '--all')
  if ($r.Ok) { Write-Log 'detached all USB/IP devices' }
  else { Write-Log "detach failed ($($r.Output -join ' '))" }
}

function Invoke-Watch {
  if ($AtStartup) { Remove-Item -Force -ErrorAction SilentlyContinue $StateFile }
  Write-Log "watching $Server for $(if ($AllDevices) { 'all devices' } else { $Devices -join ', ' }) every $IntervalSeconds s during streams"
  $wasDown = $false
  for ($i = 1; $Rounds -eq 0 -or $i -le $Rounds; $i++) {
    if (Test-Path $StateFile) {
      $failed = Invoke-AttachPass @{}
      # Say so once when the Pi goes away and once when it's back, not every pass.
      if ($null -eq $failed) {
        if (-not $wasDown) { Write-Log "$Server is not answering; will keep trying" }
        $wasDown = $true
      } elseif ($wasDown) {
        Write-Log "$Server is answering again"
        $wasDown = $false
      }
    }
    if ($Rounds -eq 0 -or $i -lt $Rounds) { Start-Sleep -Seconds $IntervalSeconds }
  }
}

if (-not (Test-Path $UsbipExe)) {
  Write-Log "usbip.exe not found at $UsbipExe; install usbip-win2 (see docs/03-client.md)"
  exit 0
}

try {
  switch ($Action) {
    'attach' { Invoke-Attach }
    'detach' { Invoke-Detach }
    'watch' { Invoke-Watch }
  }
} catch {
  Write-Log "error: $_"
}
exit 0
