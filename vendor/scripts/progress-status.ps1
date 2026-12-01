# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Status file helpers for long-running skill tools in background mode
# (dot-source this file). The tool merges its raw progress data into
# %USERPROFILE%\.openvino\tasks\<skill>\<tool>.json; the skill's status.ps1
# reads that file and renders the one-line text progress shown to the user.
# Any writer (PowerShell or Python) may update the file.

# Log retention policy: files in %USERPROFILE%\.openvino\log (*.log and the
# *.txt diagnostics dumps) are deleted once their last write is older than
# 90 days. Set OPENVINO_LOG_RETENTION_DAYS (positive integer) to change the
# age. The prune is best effort and runs at most once per process, from
# Get-ProgressStatusFile, which every tool launcher calls before it opens its
# own log; it never fails a tool.
$script:LogRetentionPruned = $false
function Remove-ExpiredLogs {
    param([int]$MaxAgeDays = 90)
    if ($script:LogRetentionPruned) { return }
    $script:LogRetentionPruned = $true
    try {
        $days = $MaxAgeDays
        $override = 0
        if ([int]::TryParse([string]$env:OPENVINO_LOG_RETENTION_DAYS, [ref]$override) -and $override -gt 0) { $days = $override }
        $cutoff = (Get-Date).AddDays(-$days)
        Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE '.openvino\log') -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.log', '.txt') -and $_.LastWriteTime -lt $cutoff } | Remove-Item -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Get-ProgressStatusFile {
    param([string]$SkillName, [string]$Tool)
    Remove-ExpiredLogs
    $dir = Join-Path $env:USERPROFILE ".openvino\tasks\$SkillName"
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    return (Join-Path $dir "$Tool.json")
}

# Merge $Fields into the status file atomically and stamp updated_at.
function Write-ProgressStatus {
    param([string]$StatusFile, [System.Collections.IDictionary]$Fields)
    $state = [ordered]@{}
    if (Test-Path -LiteralPath $StatusFile) {
        try {
            $old = Get-Content -LiteralPath $StatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $old.PSObject.Properties) { $state[$p.Name] = $p.Value }
        } catch {}
    }
    foreach ($k in $Fields.Keys) { $state[$k] = $Fields[$k] }
    if ($state['status'] -eq 'success') { $state['progress'] = 100 }
    $state['updated_at'] = (Get-Date).ToString('o')
    $json = $state | ConvertTo-Json -Compress -Depth 6
    $tmp = "$StatusFile.$PID.tmp"
    # status.ps1 may hold the file open for reading at this instant, which
    # makes the replace fail on Windows; retry briefly.
    for ($i = 0; $i -lt 10; $i++) {
        try {
            [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding $false))
            Move-Item -LiteralPath $tmp -Destination $StatusFile -Force -ErrorAction Stop
            return
        } catch {
            Start-Sleep -Milliseconds 50
        }
    }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}
