# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Build-time helper: renders common\docs\disclaimer.md for one skill.
#  - Each entry of the skill's info.json models[] becomes one
#    "- [display_name](https://www.modelscope.cn/models/<model_id>)" line in place of the
#    "- {model list}" line. display_name is optional and falls back to model_id.
#    An optional link replaces the default ModelScope URL (for models hosted elsewhere).
#  - A skill with no models[] (or an empty one) gets the whole "download models" item
#    removed: the {model list} line and the parent bullet line right above it.
# Keep this file pure ASCII (no BOM, no CJK): Windows PowerShell 5.1 reads BOM-less
# scripts as ANSI.

param(
    [Parameter(Mandatory = $true)][string]$InfoJson,
    [Parameter(Mandatory = $true)][string]$Template,
    [Parameter(Mandatory = $true)][string]$Output
)

$ErrorActionPreference = 'Stop'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$placeholder = '{model list}'

$info = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $InfoJson).Path, $utf8NoBom) | ConvertFrom-Json
$models = @()
if ($info.PSObject.Properties['models'] -and $null -ne $info.models) { $models = @($info.models) }

$text = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Template).Path, $utf8NoBom)
$newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }

function Get-Indent([string]$s) { return $s.Length - $s.TrimStart().Length }

$lines = [System.Collections.Generic.List[string]]::new()
$replaced = $false
foreach ($line in ($text -split '\r?\n')) {
    if (-not $line.Contains($placeholder)) {
        $lines.Add($line)
        continue
    }
    $replaced = $true
    if ($models.Count -eq 0) {
        # No models: drop the parent bullet ("download the following models") too.
        if ($lines.Count -gt 0 -and (Get-Indent $lines[$lines.Count - 1]) -lt (Get-Indent $line)) {
            $lines.RemoveAt($lines.Count - 1)
        }
        continue
    }
    $prefix = $line.Substring(0, $line.IndexOf($placeholder))
    foreach ($model in $models) {
        $id = [string]$model.model_id
        if ([string]::IsNullOrWhiteSpace($id)) { throw "A models[] entry in $InfoJson has no model_id." }
        $name = $id
        if ($model.PSObject.Properties['display_name'] -and -not [string]::IsNullOrWhiteSpace([string]$model.display_name)) {
            $name = [string]$model.display_name
        }
        $url = "https://www.modelscope.cn/models/$id"
        if ($model.PSObject.Properties['link'] -and -not [string]::IsNullOrWhiteSpace([string]$model.link)) {
            $url = [string]$model.link
        }
        $lines.Add("$prefix[$name]($url)")
    }
}
if (-not $replaced) { throw "Placeholder $placeholder not found in $Template." }

# Resolve against PowerShell's location, not the process cwd (build.ps1 uses Push-Location).
$outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
New-Item -ItemType Directory -Path (Split-Path -Parent $outPath) -Force | Out-Null
[IO.File]::WriteAllText($outPath, ($lines -join $newline), $utf8NoBom)
