# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Validates a generated skill and packs it into one release zip. The zip wraps
# the skill in one top-level directory named after it, the layout of the repo's
# own release packages. The creator makes only this generic package: host
# specific variants are not produced.
#
# Usage: package-skill.ps1 -SkillDir <generated skill dir> [-OutDir <dir>]
#
# stdout is one JSON object {"ok":..,"packages":[{"path":..,"bytes":..}]}.
# Exit codes: 0 ok, 1 failed (validation errors or packing failure), 2 bad arguments.
# Keep this file pure ASCII (no BOM, no CJK).

param(
    [Parameter(Mandatory = $true)][string]$SkillDir,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\render-skill.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# Zip with forward-slash entry names and one top-level directory (Windows
# PowerShell 5.1's own zip cmdlets write backslashes).
function New-SkillZip([string]$SourceDir, [string]$TopName, [string]$ZipPath) {
    if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
    $sourceFull = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
    $stream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::Create)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($file in Get-ChildItem -LiteralPath $SourceDir -Recurse -File -Force) {
                $relative = $file.FullName.Substring($sourceFull.Length + 1).Replace('\', '/')
                $entryName = $TopName + '/' + $relative
                $entry = $archive.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
                $entryStream = $entry.Open()
                try {
                    $in = [System.IO.File]::OpenRead($file.FullName)
                    try { $in.CopyTo($entryStream) } finally { $in.Dispose() }
                } finally { $entryStream.Dispose() }
            }
        } finally { $archive.Dispose() }
    } finally { $stream.Dispose() }
}

try {
    if (-not (Test-Path -LiteralPath $SkillDir -PathType Container)) { Write-Result ([ordered]@{ ok = $false; errors = @("not a directory: $SkillDir") }) 2 }
    $root = (Resolve-Path -LiteralPath $SkillDir).Path
    $out = if ($OutDir) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir) } else { Split-Path -Parent $root }
    if (($out.TrimEnd('\') + '\').StartsWith($root.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-Result ([ordered]@{ ok = $false; errors = @("-OutDir must not be inside the skill directory: $out") }) 2
    }
    if (Test-InsideSrcSkills $out) {
        Write-Result ([ordered]@{ ok = $false; errors = @("-OutDir must not be inside a src\skills\ tree: $out") }) 2
    }
    New-Item -ItemType Directory -Path $out -Force | Out-Null

    $raw = & (Join-Path $PSScriptRoot 'validate-skill.ps1') -SkillDir $root
    $validation = (@($raw) -join "`n") | ConvertFrom-Json
    if (-not $validation.ok) { Write-Result ([ordered]@{ ok = $false; errors = @($validation.errors); warnings = @($validation.warnings) }) 1 }

    $spec = Read-Spec (Join-Path $root 'scripts\skill_spec.json')
    $name = [string]$spec.name
    $version = [string]$spec.version

    $mainZip = Join-Path $out ("{0}-{1}.zip" -f $name, $version)
    New-SkillZip $root $name $mainZip
    $packages = @([ordered]@{ path = $mainZip; bytes = (Get-Item -LiteralPath $mainZip).Length })
    Write-Result ([ordered]@{ ok = $true; warnings = @($validation.warnings); packages = $packages }) 0
} catch {
    Write-Result ([ordered]@{ ok = $false; errors = @($_.Exception.Message) }) 1
}
