param(
  [switch]$Remove,
  [switch]$Start
)

$taskName = 'MewMew Farm Bridge'
$script = Join-Path $PSScriptRoot 'farm-bridge.ps1'
$config = Join-Path $PSScriptRoot 'config.json'

if ($Remove) {
  try {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
    Write-Host "Removed scheduled task '$taskName'."
  } catch {
    Write-Host "No scheduled task named '$taskName' to remove."
  }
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

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -RunLevel Limited -Force | Out-Null
Write-Host "Installed scheduled task '$taskName' (runs hidden at sign-in)."

if ($Start) {
  Start-ScheduledTask -TaskName $taskName
  Write-Host "Bridge started."
}
