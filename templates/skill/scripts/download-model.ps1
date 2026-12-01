# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Downloads the models listed in info.json and, when the skill needs it,
# converts them (for example PyTorch to OpenVINO IR). Requires the venv created
# by install-env.ps1. stdout is JSON Lines; the last line is the terminal
# success/error status. Exit codes: 0 success, 1 failure, 130 cancelled.
#
# Background mode (default, no switch): every status, with its raw progress
# data (done_bytes/total_bytes, speed_bps, eta_s), is also mirrored into
# %USERPROFILE%\.openvino\tasks\<skill>\download-model.json; status.ps1 renders
# it as one line of text progress. Hosts run this script as a background task
# and poll status.ps1.

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:PYTHONIOENCODING = 'utf-8'

$Tool = 'download-model'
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
    # download_model_cli.py (via jsonio) merges its statuses into the same file.
    $env:OPENVINO_SKILL_STATUS_FILE = $statusFile
}

try {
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

    Push-Location $SkillRoot
    try {
        & $VenvPy (Join-Path $SkillRoot 'scripts\download_model_cli.py')
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    exit $exitCode
} finally {
    if ($script:StatusFile) {
        # The Python tool always writes a terminal status; `running` here means
        # it died (crash, kill) before it could.
        try {
            $last = Get-Content -LiteralPath $script:StatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($last.status -eq 'running') {
                Write-ProgressStatus -StatusFile $script:StatusFile -Fields ([ordered]@{
                    status = 'error'; message = 'Download exited unexpectedly; see the log'
                    error = [ordered]@{ code = 'DOWNLOAD_FAILED'; detail = 'download_model_cli.py exited without a terminal status' }
                })
            }
        } catch {}
    }
}
