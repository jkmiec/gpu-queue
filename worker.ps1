# GPU Queue worker - runs every minute on each GPU PC (Task "GPU Queue Worker").
# Reports a heartbeat, runs the job the dispatcher host assigned to this node, pauses/resumes background tenant. See README.md.
param([Parameter(Mandatory)][string]$Node)
$ErrorActionPreference = 'Continue'
$Q = if ($env:GPUQ_ROOT) { $env:GPUQ_ROOT } else { '\\fileserver\share\gpu-queue' }
$J = "$Q\jobs"
# Optional: a background GPU tenant (e.g. a GPU-sharing service) that the queue pauses while a job runs and resumes after 5 idle minutes.
# Set GPUQ_TENANT_SERVICE to its Windows service name and create two scheduled tasks to stop/start it. Leave unset to disable.
$TenantSvc = $env:GPUQ_TENANT_SERVICE
$TenantStop = if ($env:GPUQ_TENANT_STOP_TASK) { $env:GPUQ_TENANT_STOP_TASK } else { 'GpuQueue Tenant Stop' }
$TenantStart = if ($env:GPUQ_TENANT_START_TASK) { $env:GPUQ_TENANT_START_TASK } else { 'GpuQueue Tenant Start' }
$mtx = New-Object System.Threading.Mutex($false, 'Global\GpuQueueWorker')
if (-not $mtx.WaitOne(0)) { exit 0 }
$flag = "$Q\locks\$Node.tenant_paused"
$lastEnd = "$Q\heartbeat\$Node.lastjob"
function Log($m) { "$(Get-Date -f 'yyyy-MM-dd HH:mm:ss') [$Node] $m" | Add-Content "$J\logs\worker_$Node.log" }
function ReadJson($p) { [IO.File]::ReadAllText($p) | ConvertFrom-Json }
function WriteJson($o, $p) { $t = "$p.tmp"; [IO.File]::WriteAllText($t, ($o | ConvertTo-Json -Depth 50)); Move-Item -Force $t $p }
function SetProp($o, $n, $v) { $o | Add-Member -NotePropertyName $n -NotePropertyValue $v -Force }
function Tenant { if (-not $TenantSvc) { return 'disabled' }; $s = Get-Service $TenantSvc -EA 0; if ($s) { "$($s.Status)" } else { 'not installed' } }
function KeepTenantOff { if ((Test-Path $flag) -and (Tenant) -eq 'Running') { & schtasks.exe /run /tn $TenantStop *> $null; Log 'background tenant restarted by something else during job; paused again' } }
function BusyCheck {
  $r = @()
  try { $q = Invoke-RestMethod http://127.0.0.1:8188/queue -TimeoutSec 3; $n = @($q.queue_running).Count + @($q.queue_pending).Count; if ($n) { $r += "ComfyUI queue $n" } } catch {}
  # bot scripts running straight on python (outside ComfyUI's own server process)
  $py = @(Get-CimInstance Win32_Process -Filter "Name='python.exe' or Name='pythonw.exe'" -EA 0 | ? { $_.CommandLine -and $_.CommandLine -notmatch 'Comfy-Desktop|comfyui|main\.py\s.*--(listen|port)' -and $_.CommandLine -match '\.py' })
  if ($py) { $r += "python: " + (($py | % { if ($_.CommandLine -match '([^\\"\s]+\.py)\b') { $matches[1] } else { 'python' } }) -join ',') }
  $r -join '; '
}
function Beat($extra) {
  $b = BusyCheck
  $h = [ordered]@{ node = $Node; time = (Get-Date).ToString('s'); host = $env:COMPUTERNAME; busy = [bool]$b; busy_reason = $b; tenant = (Tenant); running_job = $extra }
  try { $g = (& nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total --format=csv,noheader 2>$null) -join ' / '; $h.gpu = $g } catch {}
  WriteJson ([pscustomobject]$h) "$Q\heartbeat\$Node.json"
}
try {
  Beat $null
  $mine = @(Get-ChildItem "$J\running\*.json" -EA 0 | % { try { $x = ReadJson $_.FullName; if ($x.node -eq $Node -and $x.state -eq 'assigned') { SetProp $x '_path' $_.FullName; $x } } catch {} } | select -First 1)
  if ($mine) {
    $job = $mine[0]; $path = $job._path; $job.PSObject.Properties.Remove('_path')
    $id = $job.id; $logBase = "$J\logs\$id"
    SetProp $job 'state' 'running'; SetProp $job 'started_at' (Get-Date).ToString('s'); SetProp $job 'host' $env:COMPUTERNAME; WriteJson $job $path
    Log "start $id ($($job.bot))"
    if ((Tenant) -eq 'Running' -and -not $job.keep_tenant) {
      & schtasks.exe /run /tn $TenantStop *> $null
      for ($i = 0; $i -lt 12 -and (Tenant) -eq 'Running'; $i++) { Start-Sleep 5 }
      if ((Tenant) -ne 'Running') { Set-Content $flag (Get-Date).ToString('s'); Log 'background tenant paused' } else { Log 'WARNING: could not pause background tenant (the tenant stop task is missing or not allowed)' }
    }
    $timeout = 120; if ($job.timeout_minutes) { $timeout = [int]$job.timeout_minutes } elseif ($job.est_minutes) { $timeout = [Math]::Max(15, 3 * [int]$job.est_minutes) }
    $deadline = (Get-Date).AddMinutes($timeout); $code = $null; $err = $null
    try {
      if ($job.command) {
        $wd = if ($job.working_dir) { $job.working_dir } else { $env:TEMP }
        [IO.File]::WriteAllText("$logBase.cmd.ps1", "$($job.command)`r`nif (`$LASTEXITCODE) { exit `$LASTEXITCODE }")
        $p = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$logBase.cmd.ps1`"" -WorkingDirectory $wd -WindowStyle Hidden -PassThru -RedirectStandardOutput "$logBase.out.txt" -RedirectStandardError "$logBase.err.txt"
        $null = $p.Handle
        while (-not $p.HasExited) { if ((Get-Date) -gt $deadline) { $p.Kill(); $err = "timed out after $timeout min"; break }; Start-Sleep 30; KeepTenantOff; Beat $id }
        $p.WaitForExit(); $code = $p.ExitCode
      } else {
        $wf = $job.workflow
        if ($wf -is [string]) { $wf = ReadJson $wf }   # path to an API-format workflow file
        $body = @{ prompt = $wf; client_id = "gpuqueue-$id" } | ConvertTo-Json -Depth 60
        $r = Invoke-RestMethod http://127.0.0.1:8188/prompt -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 60
        $pid2 = $r.prompt_id; SetProp $job 'prompt_id' $pid2; WriteJson $job $path
        while ($true) {
          if ((Get-Date) -gt $deadline) { $err = "timed out after $timeout min"; break }
          Start-Sleep 15; KeepTenantOff; Beat $id
          $h = Invoke-RestMethod "http://127.0.0.1:8188/history/$pid2" -TimeoutSec 10
          if ($h.$pid2) { $s = $h.$pid2.status; $code = if ($s.status_str -eq 'error') { 1 } else { 0 }; ($h.$pid2 | ConvertTo-Json -Depth 20) | Set-Content "$logBase.comfy.json"; break }
        }
      }
    } catch { $err = "$_"; $code = 1 }
    SetProp $job 'finished_at' (Get-Date).ToString('s'); SetProp $job 'exit_code' $code; if ($err) { SetProp $job 'error' $err }
    SetProp $job 'logs' "$logBase.*"
    $dest = if (-not $err -and $code -eq 0) { 'done' } else { 'failed' }
    SetProp $job 'state' $dest
    WriteJson $job "$J\$dest\$id.json"; Remove-Item $path -Force -EA 0
    Remove-Item "$Q\locks\$Node.lock" -Force -EA 0
    Set-Content $lastEnd (Get-Date).ToString('s')
    Log "$dest $id exit=$code $err"
    Beat $null
  }
  # resume background tenant only if the queue paused it, nothing is queued here, and the GPU has been idle 5+ min
  if ((Test-Path $flag) -and -not (Test-Path "$Q\locks\$Node.lock")) {
    $idleSince = if (Test-Path $lastEnd) { [datetime](Get-Content $lastEnd -Raw).Trim() } else { (Get-Item $flag).LastWriteTime }
    $waiting = @(Get-ChildItem "$J\inbox\*.json" -EA 0 | % { try { $x = ReadJson $_.FullName; if ($x.target -eq $Node -or -not $x.target -or $x.target -eq 'any') { 1 } } catch {} })
    if (-not (BusyCheck) -and -not $waiting -and ((Get-Date) - $idleSince).TotalMinutes -ge 5) {
      & schtasks.exe /run /tn $TenantStart *> $null
      Remove-Item $flag -Force; Log 'GPU idle 5 min, background tenant resumed'
    }
  }
} catch { Log "error: $($_ | Out-String)" }
finally { $mtx.ReleaseMutex() }
