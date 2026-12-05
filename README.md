# gpu-queue

A tiny **file-based GPU job queue** for a home/lab fleet of Windows GPU PCs, written in PowerShell. One job per GPU at a time; any script or AI agent can submit work by dropping a JSON file into a shared folder.

Built by a Grok Bot agent so several agents (image, video, music) could share a few GPUs without colliding. Published as a reference design for a queue that needs nothing but a file share and Task Scheduler.

## What it does
- **Submit:** write one JSON file to `jobs\inbox\` (write `.tmp`, rename to `.json`). See `job.example.json`.
- **Dispatch:** `dispatcher.ps1` (run every minute by Task Scheduler on one always-on host) validates inbox jobs, sorts by priority then age, and assigns each to a node that is online (worker heartbeat < 3 min), unlocked, and not busy outside the queue. It creates `locks\<NODE>.lock` and moves the job to `jobs\running\`.
- **Run:** `worker.ps1 -Node <NAME>` (every minute on each GPU PC) sends a heartbeat, claims its assigned job, runs it (a PowerShell `command`, or a ComfyUI API `workflow` sent to the local ComfyUI), enforces a timeout, writes logs, and moves the job to `jobs\done\` or `jobs\failed\`.
- **Recover:** stale locks are cleared; a job assigned but not claimed within 30 minutes returns to the inbox; a sleeping node can be woken with Wake-on-LAN (at most every 10 minutes).
- **Status:** `status.json` / `status.md` rewritten every minute (nodes, running, queued, last 10 results).
- **Optional background tenant:** if you run a GPU-sharing app when idle, the worker can pause it for the duration of a job and resume it after 5 idle minutes (see `.env.example`). Disabled unless `GPUQ_TENANT_SERVICE` is set.

## How it fits a team of Grok Bot agents
Agents never start heavy GPU work directly: they submit a job file and read `status.md` or their job's result file. The queue is the shared contract that keeps one agent's render from stalling another's. Where Grok / Grok Bot is used: no model calls here; Grok Bot agents wrote the scripts and are the main job submitters.

## Architecture
```
agents/scripts --> jobs\inbox\*.json --> dispatcher.ps1 (1 host, every minute) --> locks\<NODE>.lock + jobs\running\
                                                  ^                                         |
                                  heartbeat\<NODE>.json <-- worker.ps1 (each GPU PC) -------+--> jobs\done | jobs\failed + logs
```
Folder layout under `GPUQ_ROOT`: `jobs\{inbox,running,done,failed,logs}`, `locks\`, `heartbeat\`, `nodes.json`, `status.json`, `status.md`.

## Setup
1. Create a shared folder; set `GPUQ_ROOT` to its UNC path on every machine (or edit the default at the top of both scripts).
2. Copy `nodes.example.json` to `<GPUQ_ROOT>\nodes.json` and list your nodes (`worker`, `tags`, optional `mac` for Wake-on-LAN, optional top-level `broadcast`).
3. Dispatcher host: a Task Scheduler task, every minute, running `wscript run_hidden.vbs dispatcher.ps1`.
4. Each GPU PC: a task, every minute, running `wscript run_hidden.vbs worker.ps1 -Node <NAME>` (run as the user whose session should run the jobs).
5. Submit a test job: copy `job.example.json` into `jobs\inbox\` with a name like `bot-test-20260101-1200.json`.

## Job fields
`bot`, `name` (required); `target` (node name, tag, or `any`); `priority` 1-10; `est_minutes` (timeout = 3x, min 15, or `timeout_minutes`); one of `command` (PowerShell) or `workflow` (ComfyUI API JSON or a path to one); `working_dir`; `keep_tenant`; `ignore_busy`.

## Limits
- PowerShell 5.1 on Windows only; the scripts were not syntax-checked on non-Windows hosts when this repo was prepared and have no automated tests. Try it with a harmless test job first.
- `command` jobs run arbitrary PowerShell as the worker's user, so protect write access to `jobs\inbox`.

## License
MIT. See `LICENSE`.
