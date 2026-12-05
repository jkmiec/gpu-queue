# GPU Queue dispatcher - runs on the dispatcher host every minute (Task "GPU Queue Dispatcher").
# Hands each GPU node one job at a time using locks\<NODE>.lock. See README.md.
$ErrorActionPreference = 'Continue'
$Q = if ($env:GPUQ_ROOT) { $env:GPUQ_ROOT } else { '\\fileserver\share\gpu-queue' }
$J = "$Q\jobs"
$mtx = New-Object System.Threading.Mutex($false, 'Global\GpuQueueDispatcher')
if (-not $mtx.WaitOne(0)) { exit 0 }
foreach ($d in 'inbox','running','done','failed','logs') { New-Item -ItemType Directory -Force "$J\$d" | Out-Null }
New-Item -ItemType Directory -Force "$Q\locks","$Q\heartbeat" | Out-Null
function Log($m) { "$(Get-Date -f 'yyyy-MM-dd HH:mm:ss') $m" | Add-Content "$J\logs\dispatcher.log" }
function ReadJson($p) { [IO.File]::ReadAllText($p) | ConvertFrom-Json }
function WriteJson($o, $p) { $t = "$p.tmp"; [IO.File]::WriteAllText($t, ($o | ConvertTo-Json -Depth 50)); Move-Item -Force $t $p }
function SetProp($o, $n, $v) { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v -Force }
$bcast = '255.255.255.255'   # override with "broadcast" in nodes.json (your subnet's broadcast address)
function Send-WoL($mac) {
  $b = [byte[]]($mac -split '[:-]' | % { [Convert]::ToByte($_, 16) })
  $pkt = [byte[]](,0xFF * 6) + ($b * 16)
  $u = New-Object Net.Sockets.UdpClient; $u.EnableBroadcast = $true
  foreach ($port in 7, 9) { [void]$u.Send($pkt, $pkt.Length, $bcast, $port) }; $u.Close()
}
try {
  $cfg = ReadJson "$Q\nodes.json"
  if ($cfg.broadcast) { $bcast = "$($cfg.broadcast)" }
  $nodes = @($cfg.nodes | ? { $_.worker })
  $now = Get-Date
  $hb = @{}
  foreach ($n in $nodes) {
    $f = "$Q\heartbeat\$($n.name).json"
    if (Test-Path $f) { try { $h = ReadJson $f; SetProp $h 'age_s' ([int]($now - [datetime]$h.time).TotalSeconds); $hb[$n.name] = $h } catch {} }
  }
  # stale lock cleanup: lock whose job is no longer in running\
  foreach ($l in Get-ChildItem "$Q\locks\*.lock" -EA 0) {
    $jid = (Get-Content $l.FullName -Raw).Trim()
    if (-not (Test-Path "$J\running\$jid.json") -and ($now - $l.LastWriteTime).TotalMinutes -gt 2) { Remove-Item $l.FullName -Force; Log "removed stale lock $($l.Name) ($jid)" }
  }
  # running jobs whose node died: assigned but never claimed for 30 min -> back to inbox
  foreach ($r in Get-ChildItem "$J\running\*.json" -EA 0) {
    try { $job = ReadJson $r.FullName } catch { continue }
    if ($job.state -eq 'assigned' -and ($now - [datetime]$job.assigned_at).TotalMinutes -gt 30) {
      SetProp $job 'state' 'queued'; SetProp $job 'requeued' ([int]$job.requeued + 1)
      WriteJson $job "$J\inbox\$($r.Name)"; Remove-Item $r.FullName -Force
      Remove-Item "$Q\locks\$($job.node).lock" -Force -EA 0
      Log "$($r.BaseName) not picked up by $($job.node) in 30 min, requeued"
    }
  }
  # inbox: validate, sort by priority (high first) then age
  $pending = @()
  foreach ($f in Get-ChildItem "$J\inbox\*.json" -EA 0) {
    if (($now - $f.LastWriteTime).TotalSeconds -lt 5) { continue }   # still being written
    try { $job = ReadJson $f.FullName } catch { Move-Item -Force $f.FullName "$J\failed\$($f.Name)"; Log "$($f.Name) bad JSON -> failed"; continue }
    if (-not $job.command -and -not $job.workflow) { SetProp $job 'error' 'job needs "command" or "workflow"'; WriteJson $job "$J\failed\$($f.Name)"; Remove-Item $f.FullName; Log "$($f.Name) invalid -> failed"; continue }
    if (-not $job.submitted_at) { SetProp $job 'submitted_at' $f.LastWriteTime.ToString('s') }
    $p = 5; if ($job.priority -ne $null) { $p = [int]$job.priority }
    $pending += [pscustomobject]@{ file = $f; job = $job; pri = $p; t = $f.LastWriteTime }
  }
  $pending = @($pending | Sort-Object @{e='pri';Descending=$true}, @{e='t';Ascending=$true})
  $taken = @{}
  foreach ($p in $pending) {
    $job = $p.job; $tgt = if ($job.target) { "$($job.target)" } else { 'any' }
    $cands = @($nodes | ? { $tgt -eq 'any' -or $_.name -eq $tgt -or ($_.tags -contains $tgt) })
    if (-not $cands) { SetProp $job 'error' "unknown target '$tgt'"; WriteJson $job "$J\failed\$($p.file.Name)"; Remove-Item $p.file.FullName; Log "$($p.file.Name) unknown target -> failed"; continue }
    $chosen = $null
    foreach ($n in $cands) {
      if ($taken[$n.name] -or (Test-Path "$Q\locks\$($n.name).lock")) { continue }
      $h = $hb[$n.name]
      if (-not $h -or $h.age_s -gt 180) {
        if ($n.mac) {
          $wf = "$Q\heartbeat\$($n.name).wol"
          if (-not (Test-Path $wf) -or ($now - (Get-Item $wf).LastWriteTime).TotalMinutes -gt 10) { Send-WoL $n.mac; Set-Content $wf $now.ToString('s'); Log "Wake-on-LAN sent to $($n.name) for $($p.file.BaseName)" }
        }
        continue
      }
      if ($h.busy -and -not $job.ignore_busy) { continue }
      $chosen = $n; break
    }
    if (-not $chosen) { continue }
    $lock = "$Q\locks\$($chosen.name).lock"
    try { $fs = [IO.File]::Open($lock, 'CreateNew', 'Write'); $w = New-Object IO.StreamWriter($fs); $w.Write($p.file.BaseName); $w.Close() } catch { continue }
    SetProp $job 'id' $p.file.BaseName; SetProp $job 'state' 'assigned'; SetProp $job 'node' $chosen.name; SetProp $job 'assigned_at' (Get-Date).ToString('s')
    WriteJson $job "$J\running\$($p.file.Name)"; Remove-Item $p.file.FullName -Force
    $taken[$chosen.name] = $true
    Log "$($p.file.BaseName) [$($job.bot)] -> $($chosen.name)"
  }
  # status
  $run = @(Get-ChildItem "$J\running\*.json" -EA 0 | % { try { ReadJson $_.FullName } catch {} })
  $inb = @(Get-ChildItem "$J\inbox\*.json" -EA 0 | sort LastWriteTime | % { try { $x = ReadJson $_.FullName; SetProp $x 'id' $_.BaseName; $x } catch {} })
  $recent = @(Get-ChildItem "$J\done\*.json","$J\failed\*.json" -EA 0 | sort LastWriteTime -Desc | select -First 10 | % { try { $x = ReadJson $_.FullName; SetProp $x 'folder' $_.Directory.Name; $x } catch {} })
  $st = [ordered]@{
    updated = (Get-Date).ToString('s')
    nodes = @($nodes | % { $h = $hb[$_.name]; [ordered]@{ name = $_.name; online = [bool]($h -and $h.age_s -le 180); heartbeat_age_s = $h.age_s; busy_outside_queue = $h.busy; busy_reason = $h.busy_reason; tenant = $h.tenant; locked_by = $(if (Test-Path "$Q\locks\$($_.name).lock") { (Get-Content "$Q\locks\$($_.name).lock" -Raw).Trim() } else { $null }) } })
    running = @($run | % { [ordered]@{ id = $_.id; bot = $_.bot; name = $_.name; node = $_.node; state = $_.state; started_at = $_.started_at } })
    queued = @($inb | % { [ordered]@{ id = $_.id; bot = $_.bot; name = $_.name; target = $_.target; priority = $_.priority; est_minutes = $_.est_minutes } })
    recent = @($recent | % { [ordered]@{ id = $_.id; bot = $_.bot; node = $_.node; result = $_.folder; exit_code = $_.exit_code; finished_at = $_.finished_at } })
  }
  WriteJson $st "$Q\status.json"
  $md = @("# GPU Queue status", "Updated $($st.updated)", "", "## GPUs", "| Node | Online | Locked by (queue job) | Busy outside queue | Tenant |", "|---|---|---|---|---|")
  foreach ($n in $st.nodes) { $md += "| $($n.name) | $($n.online) | $($n.locked_by) | $(if($n.busy_outside_queue){"yes: $($n.busy_reason)"}else{'no'}) | $($n.tenant) |" }
  $md += "", "## Running", "| Job | Bot | Node | State | Started |", "|---|---|---|---|---|"
  foreach ($r in $st.running) { $md += "| $($r.id) | $($r.bot) | $($r.node) | $($r.state) | $($r.started_at) |" }
  $md += "", "## Queued (in run order)", "| Job | Bot | Target | Priority | Est min |", "|---|---|---|---|---|"
  foreach ($r in $st.queued) { $md += "| $($r.id) | $($r.bot) | $($r.target) | $($r.priority) | $($r.est_minutes) |" }
  $md += "", "## Last 10 finished", "| Job | Bot | Node | Result | Exit | Finished |", "|---|---|---|---|---|---|"
  foreach ($r in $st.recent) { $md += "| $($r.id) | $($r.bot) | $($r.node) | $($r.result) | $($r.exit_code) | $($r.finished_at) |" }
  [IO.File]::WriteAllText("$Q\status.md", ($md -join "`r`n"))
} catch { Log "loop error: $($_ | Out-String)" }
finally { $mtx.ReleaseMutex() }
