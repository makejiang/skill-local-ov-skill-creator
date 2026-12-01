# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Status poll for install-env (or install-runtime) / download-model / run in background mode.
# Prints ONE JSON line: the run's latest status, `progress_line` (one line of
# text progress the agent shows the user) and a `ui` hint, e.g.
#   40%|########............| 2/5 [Install dependencies... 95 s elapsed]
#   42%|########............| 1.2G/2.8G [Download model 3.5MB/s, 7:30 left]
# The background tool only writes raw progress data into the status file; the
# line is rendered here, in one place.
#
# When it returns:
# - First poll of a run (or the first after the previous poller went away,
#   i.e. nothing returned for longer than a full wait plus a margin): as soon
#   as the run's status file exists.
# - Later polls: every -Wait seconds (default 8), or immediately on a
#   terminal status or when the tool process has gone.
#
# Poll bookkeeping lives in <tool>.polled next to the status file, so this
# script never writes the status file (only the background tool does).
# Exit codes: 0 running/success, 1 error, 2 invalid arguments.

param(
    [Parameter(Position = 0)]
    [string]$Tool,

    # Interval between returns while the run is in progress.
    [int]$Wait = 8
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Write-Json($obj) { Write-Output ($obj | ConvertTo-Json -Compress -Depth 6) }

if ($Tool -notin @('install-env', 'install-runtime', 'download-model', 'run')) {
    Write-Json ([ordered]@{
        tool = 'status'; status = 'error'; message = 'Usage: scripts\status.ps1 -Tool <install-env|install-runtime|download-model|run> [-Wait 8]'
        error = [ordered]@{ code = 'INVALID_ARGS'; detail = "unknown tool: $Tool" }
    })
    exit 2
}

$Wait = [math]::Max(0, $Wait)
# A gap this long since the last return means no poll is in flight any more
# (e.g. the agent lost its session): treat the next poll as a first poll.
$PollerGoneSeconds = $Wait + 30
# How long any poll waits for the run's status file to appear.
$MissingSeconds = 10
$BarWidth = 20

$SkillRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$SkillName = Split-Path $SkillRoot -Leaf
try { $n = (Get-Content (Join-Path $SkillRoot 'meta.json') -Raw -Encoding UTF8 | ConvertFrom-Json).name; if ($n) { $SkillName = $n } } catch {}
# Skill-specific wording for `run` is optional, from info.json:
#   "status": { "run_success_label": "Image generated", "run_result_hint": "Tell the user result.image_path" }
# `run`'s message may carry long paths, so the success line uses the label.
$RunSuccessLabel = 'Task completed'
$RunResultHint = 'Tell the user the contents of result'
try {
    $cfg = (Get-Content (Join-Path $SkillRoot 'info.json') -Raw -Encoding UTF8 | ConvertFrom-Json).status
    if ($cfg.run_success_label) { $RunSuccessLabel = [string]$cfg.run_success_label }
    if ($cfg.run_result_hint) { $RunResultHint = [string]$cfg.run_result_hint }
} catch {}
$TaskDir = Join-Path $env:USERPROFILE ".openvino\tasks\$SkillName"
$StatusFile = Join-Path $TaskDir "$Tool.json"
$PolledFile = Join-Path $TaskDir "$Tool.polled"

function Read-JsonFile($path) {
    try { return ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Get-RunId($state) {
    if (-not $state -or -not $state.pid) { return $null }
    return "$($state.pid)|$($state.started_at)"
}

function Test-Alive($state) {
    if (-not $state -or -not $state.pid) { return $false }
    return [bool](Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue)
}

function Test-Number($v) { return ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) }

$Polled = Read-JsonFile $PolledFile

# A run whose terminal status was already reported is a previous run: a poll
# racing the start of the NEXT run (before it replaces the status file) must
# wait for the new file instead of returning the old result.
function Test-Fresh($state) {
    if (-not $state) { return $false }
    # Older versions of this script marked reported runs inside the status file.
    if ($state.reported) { return $false }
    $runId = Get-RunId $state
    return -not ($Polled -and $runId -and $Polled.run -eq $runId -and $Polled.terminal_reported)
}

function Test-FirstPoll($state) {
    if (-not $Polled -or $Polled.run -ne (Get-RunId $state) -or -not $Polled.last_returned_at) { return $true }
    try { $last = [datetime]::Parse($Polled.last_returned_at, $null, [System.Globalization.DateTimeStyles]::RoundtripKind) } catch { return $true }
    return ((Get-Date) - $last).TotalSeconds -gt $PollerGoneSeconds
}

$inv = [System.Globalization.CultureInfo]::InvariantCulture

function Format-Bytes($n) {
    $n = [double]$n
    foreach ($u in @(@('G', 1GB), @('M', 1MB), @('K', 1KB))) {
        if ($n -ge $u[1]) { return ($n / $u[1]).ToString('0.#', $inv) + $u[0] }
    }
    return ([math]::Floor($n)).ToString($inv) + 'B'
}

function Format-Duration($s) {
    $t = [TimeSpan]::FromSeconds([math]::Round([double]$s))
    if ($t.TotalHours -ge 1) { return '{0}:{1:00}:{2:00}' -f [int][math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds }
    return '{0}:{1:00}' -f $t.Minutes, $t.Seconds
}

function Limit-Text([string]$s, [int]$n) { if ($s.Length -le $n) { return $s } return $s.Substring(0, $n - 1) + [string][char]0x2026 }

# One line of text progress, tqdm style: "40%|########............| 2/5 [...]".
function Format-ProgressLine($o) {
    $status = [string]$o['status']
    $parts = @()

    $p = $null
    if ($status -eq 'success') { $p = 100.0 }
    elseif (Test-Number $o['progress']) { $p = [math]::Max(0.0, [math]::Min(100.0, [double]$o['progress'])) }
    if ($null -ne $p) {
        # While running never show 100% (the task is not done).
        $shown = if ($status -eq 'success') { 100 } elseif ($status -eq 'running') { [math]::Min(99, [math]::Floor($p)) } else { [math]::Floor($p) }
        $filled = [int][math]::Floor($BarWidth * $p / 100.0)
        if ($status -eq 'success') { $filled = $BarWidth }
        # The empty part is drawn with a visible block (light shade), never
        # spaces: markdown/HTML collapses runs of spaces, which would shrink
        # the bar and make the ratio look wrong.
        $parts += ('{0,3}%|{1}{2}|' -f $shown, ([string][char]0x2588 * $filled), ([string][char]0x2591 * ($BarWidth - $filled)))
    }

    if (Test-Number $o['total_bytes']) {
        $done = if ($status -eq 'success') { $o['total_bytes'] } elseif (Test-Number $o['done_bytes']) { $o['done_bytes'] } else { 0 }
        $parts += ('{0}/{1}' -f (Format-Bytes $done), (Format-Bytes $o['total_bytes']))
    } elseif (Test-Number $o['done_bytes']) {
        $parts += ('{0} downloaded' -f (Format-Bytes $o['done_bytes']))
    } elseif ((Test-Number $o['steps']) -and $o['steps'] -gt 0) {
        $step = if ($status -eq 'success') { $o['steps'] } elseif (Test-Number $o['step']) { $o['step'] } else { 0 }
        $parts += ('{0}/{1}' -f $step, $o['steps'])
    }

    if ($status -eq 'success') {
        $label = if ($o['tool'] -eq 'run') { $RunSuccessLabel } else { [string]$o['message'] }
    } elseif ($status -eq 'error') {
        $label = 'Failed: ' + [string]$o['message']
    } else {
        $name = [string]$o['step_name']
        if (-not $name) { $name = [string]$o['message'] }
        $extras = @()
        if ((Test-Number $o['speed_bps']) -and $o['speed_bps'] -gt 0) { $extras += "$(Format-Bytes $o['speed_bps'])B/s" }
        if (Test-Number $o['eta_s']) { $extras += "$(Format-Duration $o['eta_s']) left" }
        if ($extras) {
            $label = "$name " + ($extras -join ', ')
        } else {
            $label = "$name..."
            if (Test-Number $o['step_elapsed_s']) { $label += " $([int]$o['step_elapsed_s']) s elapsed" }
        }
    }
    $parts += "[$(Limit-Text $label 48)]"
    return ($parts -join ' ')
}

$start = Get-Date
$deadline = $start.AddSeconds($Wait)
$missingDeadline = $start.AddSeconds([math]::Min($Wait, $MissingSeconds))
$firstPoll = $null
$state = Read-JsonFile $StatusFile
while ((Get-Date) -lt $deadline) {
    if (Test-Fresh $state) {
        if ($state.status -ne 'running') { break }
        if (-not (Test-Alive $state)) { break }
        if ($null -eq $firstPoll) { $firstPoll = Test-FirstPoll $state }
        if ($firstPoll) { break }
    } elseif ((Get-Date) -gt $missingDeadline) {
        break
    }
    Start-Sleep -Milliseconds 500
    $state = Read-JsonFile $StatusFile
}

if (-not (Test-Fresh $state)) {
    Write-Json ([ordered]@{
        tool = $Tool; status = 'error'; message = "No run status found for $Tool; make sure it was started as a host background task"
        error = [ordered]@{ code = 'TASK_NOT_FOUND'; detail = $StatusFile }
    })
    exit 1
}

$out = [ordered]@{}
foreach ($p in $state.PSObject.Properties) { $out[$p.Name] = $p.Value }
# Written by older versions of the background tools (image progress bar).
foreach ($k in @('url', 'image', 'eta', 'eta_target')) { $out.Remove($k) }
if ($out['status'] -eq 'running' -and -not (Test-Alive $state)) {
    $out['status'] = 'error'
    $out['message'] = "The $Tool process exited unexpectedly"
    $out['error'] = [ordered]@{ code = 'TASK_DIED'; detail = "pid $($state.pid) is gone" }
}
$terminal = $out['status'] -ne 'running'

try {
    if (-not (Test-Path $TaskDir)) { New-Item -ItemType Directory -Path $TaskDir -Force | Out-Null }
    $tmp = "$PolledFile.$PID.tmp"
    $polledJson = [ordered]@{
        run = (Get-RunId $state); last_returned_at = (Get-Date).ToString('o'); terminal_reported = $terminal
    } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($tmp, $polledJson, (New-Object System.Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $PolledFile -Force
} catch {}

# Nothing to do (environment / model already in place): no bar, just the news.
$ReadyText = @{ 'install-env' = 'Runtime environment is ready'; 'install-runtime' = 'Runtime is ready'; 'download-model' = 'Model is ready' }
$alreadyReady = ($out['status'] -eq 'success') -and $out['result'] -and $out['result'].already_present -and $ReadyText.ContainsKey($Tool)
$out['progress_line'] = if ($alreadyReady) { $ReadyText[$Tool] } else { Format-ProgressLine $out }
$instruction = switch ($out['status']) {
    'running' { 'Reply with only the progress_line line, wrapped in inline code (`...`), and no other text; then call this tool again immediately, until status is no longer running.' }
    'success' {
        if ($alreadyReady) { 'Reply with the progress_line sentence as plain text (not a progress bar, no inline code) and no other text, then go straight to the next step.' }
        elseif ($Tool -eq 'run') { 'Reply with the progress_line line wrapped in inline code (`...`), then ' + $RunResultHint + '.' }
        else { 'Reply with the progress_line line wrapped in inline code (`...`) and no other text, then go straight to the next step.' }
    }
    default   { 'Reply with the progress_line line wrapped in inline code (`...`), then report message and error.detail to the user.' }
}
$out['ui'] = [ordered]@{ component = 'progress_line'; instruction = $instruction }
Write-Json $out
exit $(if ($out['status'] -eq 'error') { 1 } else { 0 })
