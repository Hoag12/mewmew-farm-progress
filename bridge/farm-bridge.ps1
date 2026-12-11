param(
  [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
  [switch]$Once
)

# MewMew Farm Bridge
# Tails the Minecraft log and POSTs read-only progress to the dashboard.
# It never writes to the game folder and never sends input to the game.

$ErrorActionPreference = 'Stop'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

$mutex = New-Object System.Threading.Mutex($false, 'Local\MewMewFarmBridge')
if (-not $mutex.WaitOne(0)) {
  Write-Host 'MewMew farm bridge is already running.'
  exit 0
}

$StateDir = Join-Path $env:LOCALAPPDATA 'MewMewFarm'
$BridgeLogFile = Join-Path $StateDir 'bridge.log'
$StatePath = Join-Path $StateDir 'state.json'

function Write-BridgeLog {
  param([string]$Message)
  try {
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $BridgeLogFile -Value $line -Encoding UTF8
    $info = Get-Item $BridgeLogFile -ErrorAction SilentlyContinue
    if ($info -and $info.Length -gt 1MB) {
      Move-Item -Force -Path $BridgeLogFile -Destination ($BridgeLogFile + '.1')
    }
  } catch { }
}

function Get-EpochMs {
  return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
}

function New-State {
  [pscustomobject]@{
    logPath     = ''
    offset      = [long]0
    partial     = ''
    placed      = [long]0
    misses      = [long]0
    rejects     = [long]0
    layer       = [int]0
    layersTotal = [int]0
    remaining   = $null
    hardCells   = $null
    status      = 'waiting'
    gameRunning = $false
    lastEvent   = 'Waiting for the game log'
    eventAt     = $null
    startedAt   = $null
  }
}

function Save-State {
  param($State)
  try {
    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $tmp = $StatePath + '.tmp'
    $State | ConvertTo-Json -Depth 4 | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Force -Path $tmp -Destination $StatePath
  } catch {
    Write-BridgeLog "state save failed: $($_.Exception.Message)"
  }
}

function Load-State {
  if (-not (Test-Path $StatePath)) { return (New-State) }
  try {
    $loaded = Get-Content -Path $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $state = New-State
    foreach ($property in $state.PSObject.Properties.Name) {
      if ($null -ne $loaded.$property) {
        $state.$property = $loaded.$property
      }
    }
    return $state
  } catch {
    Write-BridgeLog "state load failed, starting fresh: $($_.Exception.Message)"
    return (New-State)
  }
}

# Regexes use \u escapes so this script stays ASCII and survives any code page.
# Log lines from System.out use unaccented Vietnamese; chat lines use UTF-8.
# All patterns are case-insensitive because the mod capitalises sentence starts.
$reLayer     = 'Layer (\d+)/(\d+)'
$reAutoOn    = 'Auto Build on'
$reAutoOff   = 'Auto Build off'
$rePlace     = '(?i)\[MewMew Build\] ACT \u00b7 [\u0111\u0110]\u1eb7t ([A-Za-z0-9_:]+) \((-?\d+),(-?\d+),(-?\d+)\)'
$reLock      = '(?i)\[MewMew Build\] ACT \u00b7 Kho\u00e1'
$reBreak     = '(?i)\[MewMew Build\] ACT \u00b7 Ph\u00e1'
$reCover     = '(?i)\[MewMew Build\] cover: (\d+) viec khong lam duoc'
$reRemaining = '(?i)\[MewMew Build\] cham: SELECT .* \u00b7 (\d+) viec'
$reReject    = '(?i)Server huy|server khong tra loi'
$reWalk      = '(?i)\[MewMew Build\] WALK \u00b7 \u0111ang \u0111i \u00b7 [\u0111\u0110]\u1eb7t ([A-Za-z0-9_:]+)'
$reHome      = 'Saved home 1 at Layer (\d+)/(\d+)'
$reHard      = 'layer (\d+) still has (\d+) hard cells'

function Get-LineTime {
  param([string]$Line)
  # Log lines start with "[HH:MM:SS]"; use it so scanned history keeps its age.
  if ($Line -match '^\[(\d{2}):(\d{2}):(\d{2})\]') {
    $now = Get-Date
    $time = $now.Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2]).AddSeconds([int]$Matches[3])
    if ($time -gt $now.AddMinutes(2)) { $time = $time.AddDays(-1) }
    return [long]([DateTimeOffset]::new($time).ToUnixTimeMilliseconds())
  }
  return [long](Get-EpochMs)
}

function Process-Line {
  param($State, [string]$Line, [datetime]$Now)

  $lineTs = Get-LineTime -Line $Line

  if ($Line -match $reAutoOn) {
    $State.status = 'building'
    if ($null -eq $State.startedAt) { $State.startedAt = $lineTs }
  }
  if ($Line -match $reAutoOff) {
    $State.status = 'idle'
    $State.lastEvent = 'Auto Build stopped'
    $State.eventAt = $lineTs
  }
  if ($Line -match $reLayer) {
    $State.layer = [int]$Matches[1]
    $State.layersTotal = [int]$Matches[2]
  } elseif ($Line -match $reHome) {
    $State.layer = [int]$Matches[1]
    $State.layersTotal = [int]$Matches[2]
  }
  if ($Line -match $reHard) {
    $State.layer = [int]$Matches[1]
    $State.hardCells = [long]$Matches[2]
  }

  if ($Line -match $rePlace) {
    $State.placed = [long]$State.placed + 1
    $State.status = 'building'
    $State.lastEvent = "Placing $($Matches[1])"
    $State.eventAt = $lineTs
    $State.hardCells = $null
  } elseif ($Line -match $reWalk) {
    $State.status = 'building'
    $State.lastEvent = "Walking to place $($Matches[1])"
    $State.eventAt = $lineTs
  } elseif ($Line -match $reLock) {
    $State.status = 'building'
    $State.lastEvent = 'Locking crafter'
    $State.eventAt = $lineTs
  } elseif ($Line -match $reBreak) {
    $State.status = 'building'
    $State.lastEvent = 'Breaking a block'
    $State.eventAt = $lineTs
  }

  if ($Line -match $reCover) {
    $State.misses = [long]$State.misses + [long]$Matches[1]
  }
  if ($Line -match $reRemaining) {
    $State.remaining = [long]$Matches[1]
  }
  if ($Line -match $reReject) {
    $State.rejects = [long]$State.rejects + 1
  }
}

function Read-NewLines {
  param($State, [string]$Path)

  if ([string]::IsNullOrWhiteSpace($Path)) { return @() }
  if (-not (Test-Path $Path)) { return @() }

  $stream = $null
  try {
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $length = $stream.Length
    if ($length -lt $State.offset) {
      $State.offset = [long]0
      $State.partial = ''
    }
    if ($length -eq $State.offset) { return @() }

    $stream.Position = [long]$State.offset
    $count = [int]($length - $State.offset)
    $buffer = New-Object byte[] $count
    $read = $stream.Read($buffer, 0, $count)
    $State.offset = [long]$State.offset + $read

    $text = [string]$State.partial + [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
    $lines = $text -split "`n"
    if ($lines.Count -le 1) {
      $State.partial = $text
      return @()
    }
    $State.partial = [string]$lines[$lines.Count - 1]
    return $lines[0..($lines.Count - 2)]
  } catch {
    return @()
  } finally {
    if ($stream) { $stream.Dispose() }
  }
}

function Initialize-FromTail {
  param($State, [string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return }
  if (-not (Test-Path $Path)) { return }
  try {
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $length = $stream.Length
    $start = [long][Math]::Max(0, $length - 512KB)
    $stream.Position = $start
    $count = [int]($length - $start)
    if ($count -le 0) { return }
    $buffer = New-Object byte[] $count
    $read = $stream.Read($buffer, 0, $count)
    $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
    $lines = $text -split "`n"
    # Drop the first partial line when the window did not start at byte 0.
    $first = if ($start -gt 0) { 1 } else { 0 }
    for ($i = $first; $i -lt $lines.Count; $i++) {
      Process-Line -State $State -Line ([string]$lines[$i]).TrimEnd("`r") -Now (Get-Date)
    }
    $State.offset = [long]$length
    $State.partial = ''
  } catch { }
  finally {
    if ($stream) { $stream.Dispose() }
  }
}

function Test-GameRunning {
  try {
    $proc = Get-Process -Name javaw -ErrorAction SilentlyContinue |
      Where-Object { $_.MainWindowTitle -like '*Minecraft*' } |
      Select-Object -First 1
    return [bool]$proc
  } catch {
    return $false
  }
}

function Get-PayloadJson {
  param($State)
  $payload = [ordered]@{
    status      = [string]$State.status
    gameRunning = [bool]$State.gameRunning
    layer       = [int]$State.layer
    layersTotal = [int]$State.layersTotal
    placed      = [long]$State.placed
    misses      = [long]$State.misses
    rejects     = [long]$State.rejects
    remaining   = $State.remaining
    hardCells   = $State.hardCells
    lastEvent   = [string]$State.lastEvent
    eventAt     = $State.eventAt
    startedAt   = $State.startedAt
  }
  return ($payload | ConvertTo-Json -Compress)
}

function Send-Progress {
  param($Config, [string]$Json)
  $uri = ([string]$Config.url).TrimEnd('/') + '/api/progress'
  $headers = @{
    Authorization = 'Bearer ' + [string]$Config.token
    'User-Agent'  = 'MewMewFarmBridge/1.0'
  }
  Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $Json -TimeoutSec 30 | Out-Null
}

function Get-LogActivity {
  # Newest "[MewMew Build]" / "[MewMew Printer]" line in the tail of a log.
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
  if (-not (Test-Path $Path)) { return $null }
  $stream = $null
  try {
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $length = $stream.Length
    $start = [long][Math]::Max(0, $length - 256KB)
    $stream.Position = $start
    $count = [int]($length - $start)
    if ($count -le 0) { return $null }
    $buffer = New-Object byte[] $count
    $read = $stream.Read($buffer, 0, $count)
    $text = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
    $lines = $text -split "`n"
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
      $line = ([string]$lines[$i]).TrimStart()
      if ($line -match '\[MewMew (Build|Printer)\]') {
        return [pscustomobject]@{ Path = $Path; At = (Get-LineTime -Line $line) }
      }
    }
  } catch {
  } finally {
    if ($stream) { $stream.Dispose() }
  }
  return $null
}

function Find-BestLog {
  # The cluster whose log shows the most recent build/printer activity.
  $root = Join-Path $env:APPDATA 'Polyfrost\OneClient\clusters'
  $now = Get-EpochMs
  $best = $null
  foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue) {
    $candidate = Join-Path $dir.FullName 'logs\latest.log'
    $activity = Get-LogActivity -Path $candidate
    if (-not $activity) { continue }
    if ($now - $activity.At -gt 12 * 60 * 60 * 1000) { continue }
    if (-not $best -or $activity.At -gt $best.At) {
      $best = [pscustomobject]@{ Path = $activity.Path; At = $activity.At }
    }
  }
  return $best
}

function Resolve-StartupLog {
  param($Config)
  $raw = [string]$Config.log
  if ($raw -and $raw -ne 'auto') { return $raw }
  $best = Find-BestLog
  if ($best) { return $best.Path }
  return ''
}

# ---------------------------------------------------------------- main

if (-not (Test-Path $ConfigPath)) {
  Write-BridgeLog "config not found: $ConfigPath"
  exit 2
}

try {
  $config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
  Write-BridgeLog "config is not valid JSON: $($_.Exception.Message)"
  exit 2
}

$urlIsLocal = [string]$config.url -match '^http://(localhost|127\.0\.0\.1)(:\d+)?/?$'
if (-not $config.url -or (([string]$config.url -notmatch '^https://') -and -not $urlIsLocal)) {
  Write-BridgeLog 'config.url must be an https:// URL (http is allowed only for localhost testing)'
  exit 2
}
if (-not $config.token -or ([string]$config.token).Length -lt 16) {
  Write-BridgeLog 'config.token is missing or too short'
  exit 2
}

$logPath = Resolve-StartupLog -Config $config
$pollSeconds = if ($config.pollSeconds) { [int]$config.pollSeconds } else { 5 }
if ($pollSeconds -lt 2) { $pollSeconds = 2 }

$state = Load-State
$fresh = -not (Test-Path $StatePath)
if ($fresh -or ([string]$state.logPath -ne [string]$logPath)) {
  $state.offset = [long]0
  $state.partial = ''
  $state.logPath = [string]$logPath
  Initialize-FromTail -State $state -Path $logPath
}

$lastSent = [datetime]::MinValue
$lastJson = ''
$lastSavedJson = ''
$lastErrorLog = [datetime]::MinValue
$nextProbe = [datetime]::MinValue

Write-BridgeLog "bridge started; log=$logPath; url=$($config.url)"

while ($true) {
  $now = Get-Date

  if ([string]$config.log -eq 'auto' -and $now -ge $nextProbe) {
    $nextProbe = $now.AddSeconds(60)
    $best = Find-BestLog
    if ($best -and $best.Path -ne $logPath) {
      $current = Get-LogActivity -Path $logPath
      $currentAt = if ($current) { [long]$current.At } else { [long]0 }
      if ($best.At -gt $currentAt + 30000) {
        $logPath = $best.Path
        $state.offset = [long]0
        $state.partial = ''
        $state.logPath = $logPath
        Initialize-FromTail -State $state -Path $logPath
        Write-BridgeLog "switched log to $logPath (newer build activity)"
      }
    }
  }

  $lines = Read-NewLines -State $state -Path $logPath
  if ($lines.Count -gt 0) {
    foreach ($line in $lines) {
      Process-Line -State $state -Line ([string]$line).TrimEnd("`r") -Now $now
    }
  }

  $state.gameRunning = Test-GameRunning
  $nowMs = Get-EpochMs
  if (-not $state.gameRunning) {
    $state.status = 'offline'
  } elseif ($state.status -eq 'offline') {
    $state.status = 'idle'
    $state.lastEvent = 'Game is back, waiting for build activity'
    $state.eventAt = $nowMs
  } elseif ($state.status -eq 'building' -and ($null -eq $state.eventAt -or ($nowMs - [long]$state.eventAt) -gt 180000)) {
    $state.status = 'idle'
    $state.lastEvent = 'No build activity for 3 minutes'
    $state.eventAt = $nowMs
  }

  $stateJson = $state | ConvertTo-Json -Compress -Depth 4
  if ($stateJson -ne $lastSavedJson) {
    Save-State -State $state
    $lastSavedJson = $stateJson
  }

  $payloadJson = Get-PayloadJson -State $state
  $shouldSend = ($payloadJson -ne $lastJson) -or ((($now - $lastSent).TotalSeconds -ge 45))
  if ($shouldSend) {
    try {
      Send-Progress -Config $config -Json $payloadJson
      $lastJson = $payloadJson
      $lastSent = $now
    } catch {
      if ((($now - $lastErrorLog).TotalSeconds -ge 60)) {
        Write-BridgeLog "post failed: $($_.Exception.Message)"
        $lastErrorLog = $now
      }
    }
  }

  if ($Once) { break }
  Start-Sleep -Seconds $pollSeconds
}
