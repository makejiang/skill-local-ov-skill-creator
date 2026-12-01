# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# @@RUN_PURPOSE@@ Prepares nothing: the environment (install-env.ps1) and the
# models (download-model.ps1) must already exist.
# stdout is JSON Lines; the last line is the terminal success/error status.
# Exit codes: 0 success, 1 failure, 2 invalid arguments, 130 cancelled.
#
# Usage: @@RUN_USAGE@@
#
# Background mode (default, no switch): every status, with its raw progress
# data, is also mirrored into %USERPROFILE%\.openvino\tasks\<skill>\run.json;
# status.ps1 renders it as one line of text progress. client.py adds a
# simulated progress (model loading and inference report none).
# Hosts run this script as a background task and poll status.ps1 -Tool run.

param(
    # GNU-style flags (--text, --device, ...) are passed through to client.py.
    [Parameter(ValueFromRemainingArguments=$true)]
    [string[]]$RestArgs
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:PYTHONIOENCODING = 'utf-8'

$Tool = 'run'
$SkillRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:StatusFile = $null

function Write-Status {
    param(
        [string]$Status,
        [string]$Message,
        [string]$Stage,
        $Progress = $null,
        [string]$Code,
        [string]$Detail
    )
    $payload = [ordered]@{ tool = $Tool; status = $Status }
    if ($Stage) { $payload['stage'] = $Stage }
    if ($Status -ne 'error') { $payload['progress'] = $Progress }
    $payload['message'] = $Message
    if ($Status -eq 'error') {
        $payload['error'] = [ordered]@{ code = $Code; detail = $(if ($Detail) { $Detail } else { $Message }) }
    }
    if ($script:StatusFile) {
        try { Write-ProgressStatus -StatusFile $script:StatusFile -Fields $payload } catch {}
    }
    Write-Output ($payload | ConvertTo-Json -Compress -Depth 5)
}

# --- Status file (background mode) ---
# Created before anything else so that even an invalid call reports through
# status.ps1.
$ProgressScript = Join-Path $PSScriptRoot 'progress-status.ps1'
if (Test-Path $ProgressScript) {
    . $ProgressScript
    $SkillName = '@@SKILL_NAME@@'
    try { $n = (Get-Content (Join-Path $SkillRoot 'meta.json') -Raw -Encoding UTF8 | ConvertFrom-Json).name; if ($n) { $SkillName = $n } } catch {}
    $statusFile = Get-ProgressStatusFile -SkillName $SkillName -Tool $Tool
    Remove-Item -LiteralPath $statusFile -Force -ErrorAction SilentlyContinue
    Write-ProgressStatus -StatusFile $statusFile -Fields ([ordered]@{
        tool = $Tool; status = 'running'; stage = 'start'; progress = 0; step_name = 'Prepare'
        message = 'Task started'; pid = $PID; started_at = (Get-Date).ToString('o')
    })
    $script:StatusFile = $statusFile
    # client.py (via jsonio) merges its statuses into the same file.
    $env:OPENVINO_SKILL_STATUS_FILE = $statusFile
}

# --- Logging ---
$LogDir = Join-Path $env:USERPROFILE '.openvino\log'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$LogFile = Join-Path $LogDir ("@@LOG_PREFIX@@-run-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
function Write-Log($msg) { Add-Content $LogFile "[$(Get-Date)] $msg" }
Write-Log "run.ps1 started"

# --- Make input paths absolute (client.py runs from the skill directory) ---
# Relative paths are the caller's, so resolve them against the caller's
# directory before Push-Location below.
$InputFlags = @()
$SpecJson = Join-Path $SkillRoot 'scripts\skill_spec.json'
try {
    $spec = Get-Content $SpecJson -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $spec.params) { if ($p.kind -eq 'input_file') { $InputFlags += [string]$p.flag } }
} catch {}
$ClientRest = @()
if ($RestArgs) {
    for ($i = 0; $i -lt $RestArgs.Count; $i++) {
        $arg = $RestArgs[$i]
        if ($InputFlags -contains $arg -and ($i + 1) -lt $RestArgs.Count) {
            $ClientRest += $arg
            $i++
            $value = $RestArgs[$i]
            try { if (-not [System.IO.Path]::IsPathRooted($value)) { $value = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $value)) } } catch {}
            $ClientRest += $value
        } elseif ($arg -match '^(--[A-Za-z0-9-]+)=(.*)$' -and ($InputFlags -contains $Matches[1])) {
            # --flag=value form
            $flag = $Matches[1]
            $value = $Matches[2]
            try { if ($value -and -not [System.IO.Path]::IsPathRooted($value)) { $value = [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $value)) } } catch {}
            $ClientRest += ($flag + '=' + $value)
        } else {
            $ClientRest += $arg
        }
    }
}

# --- Locate the managed venv ---
$InfoJson = Join-Path $SkillRoot 'info.json'
$VenvName = $null
if (Test-Path $InfoJson) {
    $VenvName = (Get-Content $InfoJson -Raw -Encoding UTF8 | ConvertFrom-Json).venv_name
}
if (-not $VenvName) {
    Write-Status -Status 'error' -Code 'VENV_MISSING' -Message 'info.json is missing or has no venv_name; reinstall this skill'
    exit 1
}
$VenvPy = Join-Path $env:USERPROFILE ".openvino\venv\$VenvName\Scripts\python.exe"
if (-not (Test-Path $VenvPy)) {
    Write-Status -Status 'error' -Code 'VENV_MISSING' -Message 'Runtime environment is not installed; run scripts\install-env.ps1 first'
    exit 1
}

# --- Launch client.py (it emits its own JSON lines) ---
$ClientArgs = @((Join-Path $SkillRoot 'scripts\client.py'), '--log', $LogFile)
if ($ClientRest) { $ClientArgs += $ClientRest }
Write-Log "Launching client.py (arguments are not logged)"

Push-Location $SkillRoot
try {
    & $VenvPy @ClientArgs
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
    if ($script:StatusFile) {
        # client.py always writes a terminal status; `running` here means it
        # died (crash, kill) before it could.
        try {
            $last = Get-Content -LiteralPath $script:StatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($last.status -eq 'running') {
                Write-ProgressStatus -StatusFile $script:StatusFile -Fields ([ordered]@{
                    status = 'error'; message = 'The run exited unexpectedly; see the log'
                    error = [ordered]@{ code = 'GENERATION_FAILED'; detail = "client.py exited without a terminal status; log: $LogFile" }
                })
            }
        } catch {}
    }
}
Write-Log "client.py exited with code $exitCode"
exit $exitCode
