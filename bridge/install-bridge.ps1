param(
  [switch]$Remove,
  [switch]$Start
)

$taskName = 'MewMew Farm Bridge'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$runName = 'MewMewFarmBridge'
$script = Join-Path $PSScriptRoot 'farm-bridge.ps1'
$config = Join-Path $PSScriptRoot 'config.json'
$vbs = Join-Path $PSScriptRoot 'start-bridge.vbs'

function Remove-Autostart {
  try {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
    Write-Host "Removed scheduled task '$taskName'."
  } catch { }
  try {
    if (Get-ItemProperty -Path $runKey -Name $runName -ErrorAction SilentlyContinue) {
      Remove-ItemProperty -Path $runKey -Name $runName -ErrorAction Stop
      Write-Host "Removed startup entry '$runName'."
    }
  } catch { }
}

if ($Remove) {
  Remove-Autostart
  exit 0
}

if (-not (Test-Path $script)) {
  Write-Host "Missing $script"
  exit 1
}
if (-not (Test-Path $config)) {
  Write-Host "Missing $config - copy config.example.json and fill in the URL, token and log path."
  exit 1
}
if (-not (Test-Path $vbs)) {
  Write-Host "Missing $vbs"
  exit 1
}

# Preferred: a hidden scheduled task (auto-restarts, survives sign-out).
$installed = $false
try {
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $script)
  $trigger = New-ScheduledTaskTrigger -AtLogOn
  $settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit (New-TimeSpan -Days 0)
  Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -RunLevel Limited -Force -ErrorAction Stop | Out-Null
  Write-Host "Installed scheduled task '$taskName' (runs hidden at sign-in)."
  $installed = $true
} catch {
  Write-Host "Scheduled task not available ($($_.Exception.Message)); using the HKCU startup entry instead."
}

# Fallback: HKCU Run entry -> hidden VBS -> restart loop (works without admin).
if (-not $installed) {
  $command = 'wscript.exe "{0}"' -f $vbs
  New-ItemProperty -Path $runKey -Name $runName -Value $command -PropertyType String -Force | Out-Null
  Write-Host "Installed startup entry '$runName' -> $vbs"
}

if ($Start) {
  if ($installed) {
    try { Start-ScheduledTask -TaskName $taskName -ErrorAction Stop; Write-Host 'Bridge started.' } catch { Write-Host "Could not start the task: $($_.Exception.Message)" }
  }
  # Always make sure one bridge is running right now.
  Start-Process -FilePath 'wscript.exe' -ArgumentList ('"{0}"' -f $vbs) -WindowStyle Hidden
  Write-Host 'Bridge launcher started.'
}
