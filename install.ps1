[CmdletBinding()]
param(
  [string]$Version = $env:DUCKTERM_VERSION,
  [ValidateSet('', 'tiny', 'full')][string]$Flavor = $env:DUCKTERM_FLAVOR,
  [string]$AppDirectory = $(if ($env:DUCKTERM_APP_DIR) { $env:DUCKTERM_APP_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs\DuckTerm Web' }),
  [string]$Tarball = $env:DUCKTERM_TARBALL,
  [string]$Sha256 = $env:DUCKTERM_SHA256,
  [int]$Port = $(if ($env:DUCKTERM_PORT) { [int]$env:DUCKTERM_PORT } else { 0 }),
  [switch]$Expose,
  [switch]$NoService
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repository = 'ducksee/duckterm-web-releases'
$taskName = 'DuckTerm Web'

$trimSeparators = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
$AppDirectory = [IO.Path]::GetFullPath($AppDirectory).TrimEnd($trimSeparators)
$appRoot = [IO.Path]::GetPathRoot($AppDirectory).TrimEnd($trimSeparators)
$userRoot = [IO.Path]::GetFullPath($HOME).TrimEnd($trimSeparators)
if (-not $AppDirectory -or $AppDirectory -eq $appRoot -or $AppDirectory -eq $userRoot) {
  throw "Refusing unsafe AppDirectory: $AppDirectory"
}
if (Test-Path -LiteralPath (Join-Path $AppDirectory '.git')) {
  throw "Refusing to overwrite git repository at AppDirectory: $AppDirectory"
}

function Write-Step([string]$Message) { Write-Host "[duckterm] $Message" }

function Resolve-Architecture {
  $native = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
  switch ($native.ToUpperInvariant()) {
    'AMD64' { 'x64' }
    'ARM64' { 'arm64' }
    default { throw "Unsupported Windows architecture: $native" }
  }
}

function Test-Node([string]$Path) {
  if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
  try {
    $parts = (& $Path -p 'process.versions.node' 2>$null).Trim().Split('.')
    return ([int]$parts[0] -gt 22) -or ([int]$parts[0] -eq 22 -and [int]$parts[1] -ge 5)
  } catch { return $false }
}

function Resolve-SystemNode {
  $command = Get-Command node.exe -ErrorAction SilentlyContinue
  if ($null -ne $command -and (Test-Node $command.Source)) { return $command.Source }
  $candidate = Join-Path $env:ProgramFiles 'nodejs\node.exe'
  if (Test-Node $candidate) { return $candidate }
  return $null
}

function Get-JsonProp {
  param($Obj, [string]$Name)
  if ($null -eq $Obj) { return $null }
  $prop = $Obj.PSObject.Properties[$Name]
  if ($null -eq $prop) { return $null }
  return $prop.Value
}

function Test-ProcessAppOwned {
  param($Proc, [string]$TaskExecute = '')
  if ($null -eq $Proc) { return $false }
  $launcherEntry = Join-Path $AppDirectory 'duckterm.mjs'
  $bridgeEntry = Join-Path $AppDirectory 'dev-bridge.mjs'
  $appPrefix = $AppDirectory.TrimEnd('\') + '\'
  $exe = [string]$Proc.ExecutablePath
  $cmd = [string]$Proc.CommandLine
  $isTaskExe = $TaskExecute -and $exe -and $exe.Equals($TaskExecute, [StringComparison]::OrdinalIgnoreCase)
  $isAppBundledExe = $exe -and $exe.StartsWith($appPrefix, [StringComparison]::OrdinalIgnoreCase)
  $matchesScript = $cmd -and (
    $cmd.IndexOf($launcherEntry, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
    $cmd.IndexOf($bridgeEntry, [StringComparison]::OrdinalIgnoreCase) -ge 0
  )
  return ($isAppBundledExe -or (($isTaskExe -or ($exe -match '(?i)\\node\.exe$')) -and $matchesScript))
}

function Get-AppOwnedNodeProcesses {
  param([string]$TaskExecute = '')
  foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
    if (Test-ProcessAppOwned -Proc $p -TaskExecute $TaskExecute) {
      [PSCustomObject]@{
        ProcessId = [int]$p.ProcessId
        CreationDate = $p.CreationDate
      }
    }
  }
}

function Stop-WebTaskAndWait {
  $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  $execute = if ($null -ne $task) { (($task.Actions | Select-Object -First 1).Execute).Trim('"') } else { '' }
  $tracked = @{}
  foreach ($proc in @(Get-AppOwnedNodeProcesses -TaskExecute $execute)) {
    $tracked[[int]$proc.ProcessId] = $proc.CreationDate
  }
  if ($null -ne $task) {
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  }
  $softDeadline = [DateTime]::UtcNow.AddSeconds(10)
  $hardDeadline = [DateTime]::UtcNow.AddSeconds(15)
  $forceSent = $false
  while ($true) {
    $liveNow = @{}
    foreach ($proc in @(Get-AppOwnedNodeProcesses -TaskExecute $execute)) {
      $liveNow[[int]$proc.ProcessId] = $proc.CreationDate
      if (-not $tracked.ContainsKey([int]$proc.ProcessId)) {
        $tracked[[int]$proc.ProcessId] = $proc.CreationDate
      }
    }
    $remaining = @()
    foreach ($entry in $liveNow.GetEnumerator()) {
      $remaining += [PSCustomObject]@{ ProcessId = [int]$entry.Key; CreationDate = $entry.Value }
    }
    if ($remaining.Count -eq 0) { return }
    if (-not $forceSent -and [DateTime]::UtcNow -ge $softDeadline) {
      foreach ($target in $remaining) {
        # Re-verify PID identity + CreationDate + app ownership immediately before force-kill
        # so PID reuse can never signal an unrelated process.
        $fresh = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $target.ProcessId) -ErrorAction SilentlyContinue
        if ($null -ne $fresh -and $fresh.CreationDate -eq $target.CreationDate -and (Test-ProcessAppOwned -Proc $fresh -TaskExecute $execute)) {
          Stop-Process -Id $target.ProcessId -Force -ErrorAction SilentlyContinue
        }
      }
      $forceSent = $true
    }
    if ([DateTime]::UtcNow -ge $hardDeadline) {
      $pidsText = (@($remaining | ForEach-Object { $_.ProcessId }) -join ', ')
      throw "Timed out waiting for DuckTerm Web worker/bridge processes to stop (PIDs: $pidsText)."
    }
    Start-Sleep -Milliseconds 100
  }
}

function Get-ProbeBaseUrl {
  param([string]$BindHost, [int]$BindPort)
  $h = if ($BindHost) { $BindHost.Trim() } else { '127.0.0.1' }
  if ($h -eq '127.0.0.1') { return "http://127.0.0.1:$BindPort" }
  if ($h -eq 'localhost') { return "http://localhost:$BindPort" }
  if ($h -in @('::1', '[::1]')) { return "http://[::1]:$BindPort" }
  if ($h -eq '0.0.0.0') { return "https://127.0.0.1:$BindPort" }
  if ($h -in @('::', '[::]')) { return "https://localhost:$BindPort" }
  if ($h.StartsWith('[') -and $h.EndsWith(']')) { return "https://${h}:$BindPort" }
  if ($h.Contains(':')) { return "https://[${h}]:$BindPort" }
  return "https://${h}:$BindPort"
}

function Test-RuntimePayload {
  param(
    [string]$RequestPath,
    [string]$Body,
    [string]$ExpectedVersion,
    [string]$ExpectedBridgeBuild = '',
    [long]$MinStartedAtMs = 0
  )
  if (-not $Body) { return $false }
  if ($RequestPath -eq '/api/runtime-version') {
    try {
      $rt = $Body | ConvertFrom-Json
      $rtVersion = [string](Get-JsonProp $rt 'version')
      $rtDistReady = Get-JsonProp $rt 'dist_ready'
      $rtRestartRequired = Get-JsonProp $rt 'restart_required'
      $rtBridgeBuild = [string](Get-JsonProp $rt 'bridge_build')
      $rtStartedAt = Get-JsonProp $rt 'bridge_started_at'
      if ($rtVersion -ne $ExpectedVersion -or $rtDistReady -ne $true -or $rtRestartRequired -eq $true) {
        return $false
      }
      if ($ExpectedBridgeBuild -and $rtBridgeBuild -ne $ExpectedBridgeBuild) {
        return $false
      }
      if ($MinStartedAtMs -gt 0 -and ($null -eq $rtStartedAt -or ([long]$rtStartedAt) -lt $MinStartedAtMs)) {
        return $false
      }
      return $true
    } catch {
      return $false
    }
  }
  return ($Body -match '<title>[^<]*DuckTerm|__DUCKTERM_BRIDGE_PORT__|terminal-mount|duckterm-mark')
}

function Test-ExpectedRuntime {
  param(
    [string]$BaseUrl,
    [string]$ExpectedVersion,
    [string]$ExpectedBridgeBuild = '',
    [long]$MinStartedAtMs = 0
  )
  try {
    $rtRaw = (& curl.exe -q --noproxy '*' -kfsS --max-time 2 "$BaseUrl/api/runtime-version" 2>$null | Out-String)
    if ($LASTEXITCODE -ne 0 -or -not $rtRaw) { return $false }
    if (-not (Test-RuntimePayload -RequestPath '/api/runtime-version' -Body $rtRaw -ExpectedVersion $ExpectedVersion -ExpectedBridgeBuild $ExpectedBridgeBuild -MinStartedAtMs $MinStartedAtMs)) {
      return $false
    }
    $rootHtml = (& curl.exe -q --noproxy '*' -kfsS --max-time 2 "$BaseUrl/" 2>$null | Out-String)
    if ($LASTEXITCODE -ne 0 -or -not $rootHtml) { return $false }
    return (Test-RuntimePayload -RequestPath '/' -Body $rootHtml -ExpectedVersion $ExpectedVersion)
  } catch {
    return $false
  }
}

function Get-ScheduledTaskOwnedPids {
  param(
    [string]$ExpectedTaskPath,
    [string]$TaskExecute = '',
    [string]$TaskArgs = '',
    [string]$TaskWorkDir = ''
  )
  # Query Task Scheduler COM IRunningTask.EnginePID matching the EXACT full
  # registered TaskPath+TaskName (never another folder's same-named task), so
  # only processes spawned by this scheduled task are attributed to it.
  $svc = New-Object -ComObject Schedule.Service
  $svc.Connect()
  $runningTasks = @($svc.GetRunningTasks(1) | Where-Object {
    [string]$_.Path -eq $ExpectedTaskPath
  })
  if ($runningTasks.Count -eq 0) { return }
  $enginePids = @{}
  foreach ($rt in $runningTasks) {
    $ep = [int]$rt.EnginePID
    if ($ep -gt 0) { $enginePids[$ep] = $true }
  }
  if ($enginePids.Count -eq 0) { return }
  $allProcs = @(Get-CimInstance Win32_Process -ErrorAction Stop)
  $launcherPids = @{}
  foreach ($p in $allProcs) {
    $pidInt = [int]$p.ProcessId
    $ppidInt = [int]$p.ParentProcessId
    if (-not ($enginePids.ContainsKey($pidInt) -or $enginePids.ContainsKey($ppidInt))) { continue }
    if (-not (Test-ProcessAppOwned -Proc $p -TaskExecute $TaskExecute)) { continue }
    $cmd = [string]$p.CommandLine
    if (-not $cmd -or $cmd.IndexOf('duckterm.mjs', [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
    if ($cmd -match '(?i)duckterm\.mjs["'']?\s+(start|stop|restart|reload|status|service|config|url|version|upgrade|update)\b') { continue }
    $inAppDir = $TaskWorkDir -and ($cmd.IndexOf($TaskWorkDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)
    $exe = [string]$p.ExecutablePath
    $isTaskExe = $TaskExecute -and $exe -and $exe.Equals($TaskExecute, [StringComparison]::OrdinalIgnoreCase)
    $matchesTaskArgs = if ($TaskArgs) {
      $cmd.IndexOf($TaskArgs, [StringComparison]::OrdinalIgnoreCase) -ge 0
    } else {
      $cmd.IndexOf('--config', [StringComparison]::OrdinalIgnoreCase) -ge 0
    }
    if (($inAppDir -or $isTaskExe) -and $matchesTaskArgs) {
      $launcherPids[$pidInt] = $true
    }
  }
  if ($launcherPids.Count -eq 0) { return }
  $owned = @{}
  foreach ($k in $launcherPids.Keys) { $owned[[int]$k] = $true }
  foreach ($p in $allProcs) {
    $cmd = [string]$p.CommandLine
    if ($cmd -and $cmd.IndexOf('dev-bridge.mjs', [StringComparison]::OrdinalIgnoreCase) -ge 0 -and $launcherPids.ContainsKey([int]$p.ParentProcessId)) {
      $owned[[int]$p.ProcessId] = $true
    }
  }
  foreach ($k in $owned.Keys) { [int]$k }
}

# Same-family LISTEN check: IPv4 targets check IPv4 exact + 0.0.0.0 ONLY
# (never falsely conflating an ipv6Only `::` listener with IPv4; actual
# dual-stack acceptance is proven via the live ESTABLISHED 4-tuple below).
function Test-LocalAddressCoversProbeHost {
  param([string]$LocalAddress, [string]$ProbeHost)
  $raw = ([string]$LocalAddress).Trim().Trim('[', ']').Split('%')[0].ToLowerInvariant()
  $target = ([string]$ProbeHost).Trim().Trim('[', ']').Split('%')[0].ToLowerInvariant()
  if (-not $raw -or -not $target) { return $false }
  $addrObj = $null
  $targetObj = $null
  [void][System.Net.IPAddress]::TryParse($raw, [ref]$addrObj)
  [void][System.Net.IPAddress]::TryParse($target, [ref]$targetObj)
  if ($null -ne $addrObj -and $addrObj.IsIPv4MappedToIPv6) { $addrObj = $addrObj.MapToIPv4() }
  if ($null -ne $targetObj -and $targetObj.IsIPv4MappedToIPv6) { $targetObj = $targetObj.MapToIPv4() }
  $isV4Wild = ($null -ne $addrObj -and $addrObj.Equals([System.Net.IPAddress]::Any))
  $isV6Wild = ($null -ne $addrObj -and $addrObj.Equals([System.Net.IPAddress]::IPv6Any))
  if ($target -eq 'localhost') {
    return $isV4Wild -or $isV6Wild -or ($null -ne $addrObj -and ($addrObj.Equals([System.Net.IPAddress]::Loopback) -or $addrObj.Equals([System.Net.IPAddress]::IPv6Loopback)))
  }
  if ($null -ne $targetObj) {
    if ($targetObj.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
      return $isV4Wild -or ($null -ne $addrObj -and $addrObj.Equals($targetObj))
    }
    if ($targetObj.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
      return $isV6Wild -or ($null -ne $addrObj -and $addrObj.Equals($targetObj))
    }
  }
  return $true
}

function ConvertTo-CanonicalIp {
  param([string]$Raw)
  $s = ([string]$Raw).Trim().Trim('[', ']').Split('%')[0]
  if (-not $s) { return $null }
  $ip = $null
  if (-not [System.Net.IPAddress]::TryParse($s, [ref]$ip)) { return $null }
  if ($ip.IsIPv4MappedToIPv6) { return $ip.MapToIPv4() }
  return $ip
}

function Invoke-HttpOverVerifiedTcpClient {
  param(
    [System.Net.Sockets.TcpClient]$TcpClient,
    [string]$ConnectHost,
    [int]$BindPort,
    [bool]$UseHttps,
    [string]$RequestPath,
    [int]$BudgetMs = 2500
  )
  $ssl = $null
  $mem = $null
  try {
    if ($BudgetMs -le 0) { return $null }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $rawStream = $TcpClient.GetStream()
    $rawStream.ReadTimeout = $BudgetMs
    $rawStream.WriteTimeout = $BudgetMs
    $ioStream = $rawStream
    if ($UseHttps) {
      $certCb = [System.Net.Security.RemoteCertificateValidationCallback]{ param($sender, $cert, $chain, $errors) return $true }
      $ssl = New-Object System.Net.Security.SslStream($rawStream, $false, $certCb)
      $remMs = [int]($BudgetMs - $sw.ElapsedMilliseconds)
      if ($remMs -le 0) { return $null }
      $ssl.ReadTimeout = $remMs
      $ssl.WriteTimeout = $remMs
      # Pin Tls12 for Windows 10 .NET Framework 4.8 Schannel compatibility
      # (passing Tls13 on Win10 fails with SEC_E_ALGORITHM_MISMATCH 0x80090331).
      $ssl.AuthenticateAsClient($ConnectHost, $null, [System.Security.Authentication.SslProtocols]::Tls12, $false)
      $ioStream = $ssl
    }
    $hostHeader = if ($ConnectHost.Contains(':')) { "[$ConnectHost]:$BindPort" } else { "${ConnectHost}:$BindPort" }
    $reqText = "GET $RequestPath HTTP/1.0`r`nHost: $hostHeader`r`nConnection: close`r`nAccept-Encoding: identity`r`n`r`n"
    $reqBytes = [System.Text.Encoding]::ASCII.GetBytes($reqText)
    $remMs = [int]($BudgetMs - $sw.ElapsedMilliseconds)
    if ($remMs -le 0) { return $null }
    $ioStream.WriteTimeout = $remMs
    $ioStream.Write($reqBytes, 0, $reqBytes.Length)
    $ioStream.Flush()
    $mem = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 8192
    $eof = $false
    while ($sw.ElapsedMilliseconds -lt $BudgetMs) {
      $remMs = [int]($BudgetMs - $sw.ElapsedMilliseconds)
      if ($remMs -le 0) { break }
      $ioStream.ReadTimeout = $remMs
      $n = $ioStream.Read($buf, 0, $buf.Length)
      if ($n -le 0) { $eof = $true; break }
      if (($mem.Length + $n) -gt 524288) { return $null }
      $mem.Write($buf, 0, $n)
    }
    if (-not $eof) { return $null }
    $allBytes = $mem.ToArray()
    $sepIdx = -1
    for ($i = 0; $i -le ($allBytes.Length - 4); $i++) {
      if ($allBytes[$i] -eq 13 -and $allBytes[$i + 1] -eq 10 -and $allBytes[$i + 2] -eq 13 -and $allBytes[$i + 3] -eq 10) {
        $sepIdx = $i
        break
      }
    }
    if ($sepIdx -lt 0) { return $null }
    $headerText = [System.Text.Encoding]::ASCII.GetString($allBytes, 0, $sepIdx)
    $headerLines = @($headerText -split "`r`n")
    if ($headerLines.Count -lt 1 -or $headerLines[0] -notmatch '^HTTP/1\.[01]\s+200\b') { return $null }
    $expectedLength = $null
    for ($i = 1; $i -lt $headerLines.Count; $i++) {
      $line = [string]$headerLines[$i]
      if (-not $line) { continue }
      $colon = $line.IndexOf(':')
      if ($colon -le 0) { return $null }
      $hName = $line.Substring(0, $colon).Trim().ToLowerInvariant()
      $hVal = $line.Substring($colon + 1).Trim()
      if ($hName -eq 'transfer-encoding') { return $null }
      if ($hName -eq 'content-length') {
        $parsedLen = [long]0
        if ($hVal -notmatch '^\d+$' -or -not [long]::TryParse($hVal, [ref]$parsedLen)) { return $null }
        if ($null -ne $expectedLength -and $expectedLength -ne $parsedLen) { return $null }
        $expectedLength = $parsedLen
      }
    }
    $bodyStart = $sepIdx + 4
    $bodyByteLen = $allBytes.Length - $bodyStart
    if ($null -ne $expectedLength -and $bodyByteLen -ne $expectedLength) { return $null }
    return [System.Text.Encoding]::UTF8.GetString($allBytes, $bodyStart, $bodyByteLen)
  } catch {
    return $null
  } finally {
    if ($null -ne $mem) { try { $mem.Dispose() } catch {} }
    if ($null -ne $ssl) { try { $ssl.Dispose() } catch {} }
  }
}

function Test-ConnectedEndpointOwner {
  param(
    [string]$ConnectHost,
    [int]$BindPort,
    [hashtable]$OwnedSet,
    [bool]$UseHttps = $false,
    [string]$RequestPath = '',
    [string]$ExpectedVersion = '',
    [string]$ExpectedBridgeBuild = '',
    [long]$MinStartedAtMs = 0
  )
  $tcp = $null
  $didConnect = $false
  try {
    $ipObj = ConvertTo-CanonicalIp -Raw $ConnectHost
    if ($null -ne $ipObj) {
      $tcp = New-Object System.Net.Sockets.TcpClient($ipObj.AddressFamily)
      $ar = $tcp.BeginConnect($ipObj, $BindPort, $null, $null)
    } else {
      $tcp = New-Object System.Net.Sockets.TcpClient
      $ar = $tcp.BeginConnect($ConnectHost, $BindPort, $null, $null)
    }
    if (-not $ar.AsyncWaitHandle.WaitOne(1500, $false)) { return @{ Connected = $false; Ok = $false } }
    try { $tcp.EndConnect($ar) } catch { return @{ Connected = $false; Ok = $false } }
    $didConnect = $true
    $localEp = [System.Net.IPEndPoint]$tcp.Client.LocalEndPoint
    $remoteEp = [System.Net.IPEndPoint]$tcp.Client.RemoteEndPoint
    $clientPort = $localEp.Port
    $clientIp = if ($localEp.Address.IsIPv4MappedToIPv6) { $localEp.Address.MapToIPv4() } else { $localEp.Address }
    $serverIp = if ($remoteEp.Address.IsIPv4MappedToIPv6) { $remoteEp.Address.MapToIPv4() } else { $remoteEp.Address }
    $ownerVerified = $false
    for ($attempt = 0; $attempt -lt 12; $attempt++) {
      $peers = @(Get-NetTCPConnection -LocalPort $BindPort -RemotePort $clientPort -State Established -ErrorAction SilentlyContinue | Where-Object {
        if ([int]$_.OwningProcess -eq $PID -or [int]$_.OwningProcess -le 0) { return $false }
        $cLocal = ConvertTo-CanonicalIp -Raw $_.LocalAddress
        $cRemote = ConvertTo-CanonicalIp -Raw $_.RemoteAddress
        ($null -ne $cLocal -and $cLocal.Equals($serverIp)) -and ($null -ne $cRemote -and $cRemote.Equals($clientIp))
      })
      if ($peers.Count -gt 0) {
        foreach ($peer in $peers) {
          if (-not $OwnedSet.ContainsKey([int]$peer.OwningProcess)) {
            return @{ Connected = $true; Ok = $false }
          }
        }
        $ownerVerified = $true
        break
      }
      Start-Sleep -Milliseconds 25
    }
    if (-not $ownerVerified) { return @{ Connected = $true; Ok = $false } }
    if (-not $RequestPath) { return @{ Connected = $true; Ok = $true } }
    $body = Invoke-HttpOverVerifiedTcpClient -TcpClient $tcp -ConnectHost $ConnectHost -BindPort $BindPort -UseHttps $UseHttps -RequestPath $RequestPath
    $payloadOk = Test-RuntimePayload -RequestPath $RequestPath -Body $body -ExpectedVersion $ExpectedVersion -ExpectedBridgeBuild $ExpectedBridgeBuild -MinStartedAtMs $MinStartedAtMs
    return @{ Connected = $true; Ok = $payloadOk }
  } catch {
    return @{ Connected = $didConnect; Ok = $false }
  } finally {
    if ($null -ne $tcp) { try { $tcp.Close() } catch {} }
  }
}

# Pure PowerShell OS-kernel socket-owner proof (direct zero-proxy TCP connect +
# ESTABLISHED 4-tuple check + same-family LISTEN check + same-connection HTTP/TLS
# identity fetch when ExpectedVersion is given; no `node -e` argv quoting and
# zero owner auth tokens ever read or sent over an unverified socket).
function Test-ExpectedServiceOwner {
  param(
    [int]$BindPort,
    [string]$ProbeHost,
    [string]$BaseUrl = '',
    [string]$ExpectedVersion = '',
    [string]$ExpectedBridgeBuild = '',
    [long]$MinStartedAtMs = 0
  )
  try {
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($null -eq $task -or [string]$task.State -ne 'Running') { return $false }
    $expectedTaskPath = ([string]$task.TaskPath).TrimEnd('\') + '\' + [string]$task.TaskName
    $taskAction = $task.Actions | Select-Object -First 1
    $execute = ([string]$taskAction.Execute).Trim('"')
    $taskArgs = [string]$taskAction.Arguments
    $taskWorkDir = [string]$taskAction.WorkingDirectory
    $ownedList = @(Get-ScheduledTaskOwnedPids -ExpectedTaskPath $expectedTaskPath -TaskExecute $execute -TaskArgs $taskArgs -TaskWorkDir $taskWorkDir)
    if ($ownedList.Count -eq 0) { return $false }
    $ownedSet = @{}
    foreach ($p in $ownedList) { $ownedSet[[int]$p] = $true }
    $probeIp = ConvertTo-CanonicalIp -Raw $ProbeHost
    $listenHost = if ($null -ne $probeIp -and $probeIp.Equals([System.Net.IPAddress]::Any)) {
      '127.0.0.1'
    } elseif ($null -ne $probeIp -and $probeIp.Equals([System.Net.IPAddress]::IPv6Any)) {
      'localhost'
    } else {
      $ProbeHost
    }
    $listeners = @(Get-NetTCPConnection -LocalPort $BindPort -State Listen -ErrorAction Stop | Where-Object {
      Test-LocalAddressCoversProbeHost -LocalAddress $_.LocalAddress -ProbeHost $listenHost
    })
    foreach ($conn in $listeners) {
      if (-not $ownedSet.ContainsKey([int]$conn.OwningProcess)) { return $false }
    }
    $useHttps = $BaseUrl.StartsWith('https:', [StringComparison]::OrdinalIgnoreCase)
    $connectTargets = if ($listenHost -eq 'localhost') { @('127.0.0.1', '::1') } else { @($listenHost) }
    $anyConnected = $false
    foreach ($h in $connectTargets) {
      $reqPath1 = if ($ExpectedVersion) { '/api/runtime-version' } else { '' }
      $res = Test-ConnectedEndpointOwner -ConnectHost $h -BindPort $BindPort -OwnedSet $ownedSet -UseHttps $useHttps -RequestPath $reqPath1 -ExpectedVersion $ExpectedVersion -ExpectedBridgeBuild $ExpectedBridgeBuild -MinStartedAtMs $MinStartedAtMs
      if (-not $res.Connected) { continue }
      $anyConnected = $true
      if (-not $res.Ok) { return $false }
      if ($ExpectedVersion) {
        $res2 = Test-ConnectedEndpointOwner -ConnectHost $h -BindPort $BindPort -OwnedSet $ownedSet -UseHttps $useHttps -RequestPath '/' -ExpectedVersion $ExpectedVersion
        if (-not $res2.Connected -or -not $res2.Ok) { return $false }
      }
    }
    return $anyConnected
  } catch {
    return $false
  }
}

function Resolve-LatestVersion {
  $candidate = ''
  try { $candidate = ([string](Invoke-RestMethod -UseBasicParsing -Uri "https://raw.githubusercontent.com/$repository/main/LATEST")).Trim() } catch {}
  if ($candidate -match '^\d+\.\d+\.\d+$') { return $candidate }
  try {
    $response = Invoke-WebRequest -UseBasicParsing -MaximumRedirection 0 -ErrorAction SilentlyContinue -Uri "https://github.com/$repository/releases/latest"
    $location = [string]$response.Headers.Location
    $candidate = ($location.TrimEnd('/') -split '/')[-1].TrimStart('v')
  } catch {
    if ($_.Exception.Response -and $_.Exception.Response.Headers['Location']) {
      $candidate = ([string]$_.Exception.Response.Headers['Location']).TrimEnd('/').Split('/')[-1].TrimStart('v')
    }
  }
  if ($candidate -match '^\d+\.\d+\.\d+$') { return $candidate }
  try { $candidate = ([string](Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$repository/releases/latest").tag_name).TrimStart('v') } catch {}
  if ($candidate -notmatch '^\d+\.\d+\.\d+$') { throw 'Could not resolve the latest DuckTerm Web version.' }
  return $candidate
}

$arch = Resolve-Architecture
$systemNode = Resolve-SystemNode
if (-not $Flavor) { $Flavor = if ($systemNode) { 'tiny' } else { 'full' } }
if (-not $Tarball) {
  if (-not $Version) { $Version = Resolve-LatestVersion }
  if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "Version must be X.Y.Z (got '$Version')" }
}
Write-Step "platform: win32-$arch | node: $(if ($systemNode) { $systemNode } else { 'bundled' }) | flavor: $Flavor"

$parent = Split-Path -Parent $AppDirectory
New-Item -ItemType Directory -Path $parent -Force | Out-Null
$duckDir = Join-Path $HOME '.duckterm'
New-Item -ItemType Directory -Path $duckDir -Force | Out-Null
$installLockFile = Join-Path $duckDir 'web-install.lock'
$installLockStream = $null
try {
  # Kernel-enforced exclusive FileStream lock (FileShare.None): zero TOCTOU
  # between create and owner-write, and automatically released by the OS if
  # this installer exits abnormally.
  $installLockStream = [IO.File]::Open(
    $installLockFile,
    [IO.FileMode]::OpenOrCreate,
    [IO.FileAccess]::ReadWrite,
    [IO.FileShare]::None
  )
  $installLockStream.SetLength(0)
  $pidBytes = [Text.Encoding]::ASCII.GetBytes("$PID`n")
  $installLockStream.Write($pidBytes, 0, $pidBytes.Length)
  $installLockStream.Flush()
} catch {
  throw "Another DuckTerm Web install is already in progress (lock held: $installLockFile)."
}
$temporary = Join-Path ([IO.Path]::GetTempPath()) ("duckterm-web-install-" + [Guid]::NewGuid().ToString('N'))
$stage = Join-Path $parent (".duckterm-web-stage-" + [Guid]::NewGuid().ToString('N'))
$backup = "$AppDirectory.rollback.$PID"
$archive = Join-Path $temporary 'package.tar.gz'
New-Item -ItemType Directory -Path $temporary,$stage -Force | Out-Null
$activated = $false
$stoppedPreviousTask = $false
$movedOriginalToBackup = $false
$configPath = Join-Path $HOME '.duckterm\config.json'
$configBackup = Join-Path $temporary 'config.json.previous'
$configWasPresent = Test-Path -LiteralPath $configPath -PathType Leaf
if ($configWasPresent) { Copy-Item -LiteralPath $configPath -Destination $configBackup }
$previousTask = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
$previousTaskXml = if ($null -ne $previousTask) { Export-ScheduledTask -TaskName $taskName } else { $null }
$previousTaskWasRunning = $null -ne $previousTask -and $previousTask.State -eq 'Running'
$previousConfig = if ($configWasPresent) {
  try { Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json } catch { $null }
} else { $null }
$previousHost = if ($null -ne $previousConfig -and $null -ne $previousConfig.PSObject.Properties['host']) { [string]$previousConfig.PSObject.Properties['host'].Value } else { '' }
$previousPort = if ($null -ne $previousConfig -and $null -ne $previousConfig.PSObject.Properties['port']) { [int]$previousConfig.PSObject.Properties['port'].Value } else { 0 }
$previousUserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$effectiveHost = if ($Expose) { '0.0.0.0' } elseif ($previousHost) { $previousHost } else { '127.0.0.1' }
$effectivePortForFirewall = if ($Port -gt 0) { $Port } elseif ($previousPort -gt 0) { $previousPort } else { 1420 }
$needsFirewall = $effectiveHost -notin @('127.0.0.1', 'localhost', '::1')
$firewallRuleName = "DuckTerm Web LAN TCP $effectivePortForFirewall"
$firewallRuleWasPresent = $needsFirewall -and $null -ne (Get-NetFirewallRule -DisplayName $firewallRuleName -ErrorAction SilentlyContinue)

try {
  if ($Tarball) {
    if (-not (Test-Path -LiteralPath $Tarball -PathType Leaf)) { throw "Local archive not found: $Tarball" }
    Copy-Item -LiteralPath $Tarball -Destination $archive
    if ($Sha256) {
      $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($actual -ne $Sha256.ToLowerInvariant()) { throw "SHA256 mismatch (want $Sha256 got $actual)" }
      Write-Step 'sha256 verified'
    }
  } else {
    $suffix = if ($Flavor -eq 'tiny') { 'tiny' } else { "full-win32-$arch" }
    $asset = "duckterm-web-v$Version-$suffix.tar.gz"
    $releaseRoot = "https://github.com/$repository/releases/download/v$Version"
    $checksums = [string](Invoke-RestMethod -UseBasicParsing -Uri "$releaseRoot/SHA256SUMS")
    $match = [Regex]::Match($checksums, '(?m)^([0-9a-fA-F]{64})\s+\*?' + [Regex]::Escape($asset) + '\s*$')
    if (-not $match.Success) { throw "Release checksum is missing for $asset" }
    Invoke-WebRequest -UseBasicParsing -Uri "$releaseRoot/$asset" -OutFile $archive
    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $match.Groups[1].Value.ToLowerInvariant()) { throw "SHA256 verification failed for $asset" }
    Write-Step 'sha256 verified'
  }

  & tar.exe -xzf $archive -C $stage
  if ($LASTEXITCODE -ne 0) { throw 'Could not extract the DuckTerm Web package.' }
  foreach ($required in @('package.json','duckterm.mjs','service-manager.mjs','dev-bridge.mjs')) {
    if (-not (Test-Path -LiteralPath (Join-Path $stage $required) -PathType Leaf)) { throw "Package is missing $required" }
  }
  $stagedNode = Join-Path $stage 'node\node.exe'
  if (-not (Test-Node $stagedNode)) { $stagedNode = $systemNode }
  if (-not $stagedNode) { throw 'No compatible Node >=22.5 and package has no bundled runtime.' }
  $packageVersion = (& $stagedNode -p "require(process.argv[1]).version" (Join-Path $stage 'package.json')).Trim()
  if ($packageVersion -notmatch '^\d+\.\d+\.\d+$') { throw "Package version is invalid: $packageVersion" }
  if ($Version -and $packageVersion -ne $Version) { throw "Package version $packageVersion does not match requested $Version" }
  $reported = (& $stagedNode (Join-Path $stage 'duckterm.mjs') version 2>&1 | Out-String).Trim()
  if ($LASTEXITCODE -ne 0 -or $reported -ne "duckterm-web $packageVersion") { throw 'Staged launcher failed its version check.' }
  $expectedBridgeBuild = ''
  $bridgeBuildFile = Join-Path $stage 'bridge-build-id.json'
  if (Test-Path -LiteralPath $bridgeBuildFile -PathType Leaf) {
    try {
      $bb = Get-Content -LiteralPath $bridgeBuildFile -Raw | ConvertFrom-Json
      $bbId = Get-JsonProp $bb 'id'
      if ($bbId) { $expectedBridgeBuild = [string]$bbId }
    } catch {}
  }

  Stop-WebTaskAndWait
  $stoppedPreviousTask = $true
  Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $AppDirectory) {
    Move-Item -LiteralPath $AppDirectory -Destination $backup
    $movedOriginalToBackup = $true
  }
  Move-Item -LiteralPath $stage -Destination $AppDirectory
  $activated = $true
  $node = Join-Path $AppDirectory 'node\node.exe'
  if (-not (Test-Node $node)) { $node = $systemNode }

  # Keep the service on absolute paths, but expose one stable command for new
  # user shells. The wrapper lives with the app so upgrades replace it as part
  # of the same directory transaction; the user PATH contains no versioned
  # Node or release directory.
  $cliWrapper = Join-Path $AppDirectory 'duckterm-web.cmd'
  $escapedNode = $node.Replace('%', '%%')
  $escapedLauncher = (Join-Path $AppDirectory 'duckterm.mjs').Replace('%', '%%')
  @(
    '@echo off',
    'rem DuckTerm Web CLI wrapper',
    ('"{0}" "{1}" %*' -f $escapedNode, $escapedLauncher)
  ) | Set-Content -LiteralPath $cliWrapper -Encoding Ascii

  $pathParts = @(([string]$previousUserPath).Split(';') | Where-Object { $_.Trim() })
  $normalizedAppDirectory = $AppDirectory.TrimEnd('\')
  $hasCliPath = @($pathParts | Where-Object {
    $_.Trim().Trim('"').TrimEnd('\').Equals($normalizedAppDirectory, [StringComparison]::OrdinalIgnoreCase)
  }).Count -gt 0
  if (-not $hasCliPath) {
    $nextUserPath = (@($pathParts) + $AppDirectory) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $nextUserPath, 'User')
  }
  if (($env:Path -split ';') -notcontains $AppDirectory) { $env:Path = "$AppDirectory;$env:Path" }

  if ($Port -gt 0 -or $Expose) {
    $configArgs = @((Join-Path $AppDirectory 'duckterm.mjs'), 'config')
    if ($Expose) { $configArgs += '--lan' }
    if ($Port -gt 0) { $configArgs += @('--port', [string]$Port) }
    & $node @configArgs
    if ($LASTEXITCODE -ne 0) { throw 'Could not save the requested service configuration.' }
  }
  if (-not $NoService) {
    $installActivateMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $previousReconcile = $env:DUCKTERM_RECONCILE_SERVICE
    $env:DUCKTERM_RECONCILE_SERVICE = '1'
    try {
      & $node (Join-Path $AppDirectory 'duckterm.mjs') service install
    } finally {
      $env:DUCKTERM_RECONCILE_SERVICE = $previousReconcile
    }
    if ($LASTEXITCODE -ne 0) { throw 'Could not install the Windows login task.' }
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    $healthy = $false
    $liveConfig = if (Test-Path -LiteralPath $configPath -PathType Leaf) {
      try { Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json } catch { $null }
    } else { $null }
    $cfgPort = Get-JsonProp $liveConfig 'port'
    $cfgHost = Get-JsonProp $liveConfig 'host'
    $effectivePort = if ($Port -gt 0) { $Port } elseif ($null -ne $cfgPort -and [int]$cfgPort -gt 0) { [int]$cfgPort } else { 1420 }
    $probeHost = if ($Expose) { '0.0.0.0' } elseif ($cfgHost) { [string]$cfgHost } else { '127.0.0.1' }
    $probeBase = Get-ProbeBaseUrl -BindHost $probeHost -BindPort $effectivePort
    $probeTargetHost = ([Uri]$probeBase).Host.Trim('[', ']')
    if (-not $expectedBridgeBuild) {
      Write-Step 'note: package has no bridge-build-id.json; verifying via version, startup time, and Task Scheduler owner PID'
    }
    while ([DateTime]::UtcNow -lt $deadline) {
      if ((Test-ExpectedRuntime -BaseUrl $probeBase -ExpectedVersion $packageVersion -ExpectedBridgeBuild $expectedBridgeBuild -MinStartedAtMs $installActivateMs) -and (Test-ExpectedServiceOwner -BindPort $effectivePort -ProbeHost $probeTargetHost -BaseUrl $probeBase -ExpectedVersion $packageVersion -ExpectedBridgeBuild $expectedBridgeBuild -MinStartedAtMs $installActivateMs)) {
        $healthy = $true
        break
      }
      Start-Sleep -Seconds 1
    }
    if (-not $healthy) { throw "The installed service did not report expected v$packageVersion identity on $probeBase before the deadline." }
  } else {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
  }

  Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue
  Write-Step "installed DuckTerm Web v$packageVersion in $AppDirectory"
  Write-Step "CLI registered for new user shells: $cliWrapper"
  & $node (Join-Path $AppDirectory 'duckterm.mjs') status
} catch {
  if ($activated -or $movedOriginalToBackup) {
    Write-Warning 'Installation failed; restoring the previous application.'
    Stop-WebTaskAndWait
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    if ($needsFirewall -and -not $firewallRuleWasPresent) {
      Remove-NetFirewallRule -DisplayName $firewallRuleName -ErrorAction SilentlyContinue
    }
    for ($attempt = 0; $attempt -lt 10; $attempt++) {
      if (-not (Test-Path -LiteralPath $AppDirectory)) { break }
      Remove-Item -LiteralPath $AppDirectory -Recurse -Force -ErrorAction SilentlyContinue
      if (-not (Test-Path -LiteralPath $AppDirectory)) { break }
      Start-Sleep -Milliseconds 200
    }
    if (Test-Path -LiteralPath $backup) {
      if (Test-Path -LiteralPath $AppDirectory) {
        Write-Warning "Rollback could not clear $AppDirectory; refusing to nest backup. Previous install preserved at $backup."
      } else {
        Move-Item -LiteralPath $backup -Destination $AppDirectory
      }
    }
    [Environment]::SetEnvironmentVariable('Path', $previousUserPath, 'User')
    if ($configWasPresent) {
      New-Item -ItemType Directory -Path (Split-Path -Parent $configPath) -Force | Out-Null
      Copy-Item -LiteralPath $configBackup -Destination $configPath -Force
    } else {
      Remove-Item -LiteralPath $configPath -Force -ErrorAction SilentlyContinue
    }
    if ($previousTaskXml) {
      Register-ScheduledTask -TaskName $taskName -Xml $previousTaskXml -Force | Out-Null
      if ($previousTaskWasRunning) { Start-ScheduledTask -TaskName $taskName }
    }
  } elseif ($stoppedPreviousTask -and $previousTaskWasRunning) {
    Start-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  }
  throw
} finally {
  Remove-Item -LiteralPath $temporary,$stage -Recurse -Force -ErrorAction SilentlyContinue
  if ($null -ne $installLockStream) {
    try { $installLockStream.Dispose() } catch {}
  }
}
