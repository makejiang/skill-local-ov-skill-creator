# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Vendors the third-party repositories a skill spec lists under vendor[] into
# <SkillDir>\scripts\vendor\<dest>\: downloaded at the pinned commit, only the
# include[] paths (default: the whole repository), the upstream licence file
# kept, and the spec's patches applied. A patch whose text is not found fails
# the run, so a moved upstream can never be vendored silently half-patched.
#
# Usage: vendor-source.ps1 -Spec <skill-spec.json> -SkillDir <generated skill dir>
# stdout is one JSON object. Exit codes: 0 ok, 1 failed, 2 invalid spec or arguments.
# Keep this file pure ASCII (no BOM, no CJK).

param(
    [Parameter(Mandatory = $true)][string]$Spec,
    [Parameter(Mandatory = $true)][string]$SkillDir,
    # Test hook: use this zip (GitHub archive layout) instead of downloading.
    [string]$Archive
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 draws a very slow progress bar for Invoke-WebRequest otherwise.
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot 'lib\render-skill.ps1')
Add-Type -AssemblyName System.IO.Compression.FileSystem

function Expand-ArchiveSafely([string]$Zip, [string]$Destination) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    $destFull = [System.IO.Path]::GetFullPath($Destination).TrimEnd('\') + '\'
    $zipFile = [System.IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($entry in $zipFile.Entries) {
            $target = [System.IO.Path]::GetFullPath((Join-Path $Destination $entry.FullName))
            if (-not $target.StartsWith($destFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Archive entry escapes the extraction directory: $($entry.FullName)"
            }
            if ($entry.FullName.EndsWith('/')) {
                New-Item -ItemType Directory -Path $target -Force | Out-Null
                continue
            }
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
        }
    } finally {
        $zipFile.Dispose()
    }
}

function Copy-Included([string]$Source, [string]$Destination, $Include) {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    if ($null -eq $Include -or @($Include).Count -eq 0) {
        Get-ChildItem -LiteralPath $Source -Force | Where-Object { $_.Name -ne '.git' } | Copy-Item -Destination $Destination -Recurse -Force
        return
    }
    foreach ($rel in @($Include)) {
        if (-not (Test-SafeRelative ([string]$rel))) { throw "unsafe include path: $rel" }
        $relText = ([string]$rel).Replace('/', '\')
        $from = Join-Path $Source $relText
        if (-not (Test-Path -LiteralPath $from)) { throw "include path not found in the repository: $rel" }
        $to = Join-Path $Destination $relText
        New-Item -ItemType Directory -Path (Split-Path -Parent $to) -Force | Out-Null
        if (Test-Path -LiteralPath $from -PathType Container) {
            # Copy the contents: Copy-Item would nest the folder into an existing destination.
            New-Item -ItemType Directory -Path $to -Force | Out-Null
            Get-ChildItem -LiteralPath $from -Force | Copy-Item -Destination $to -Recurse -Force
        } else {
            Copy-Item -LiteralPath $from -Destination $to -Force
        }
    }
}

$work = $null
try {
    if (-not (Test-Path -LiteralPath $Spec)) { Write-Result ([ordered]@{ ok = $false; errors = @("spec file not found: $Spec") }) 2 }
    if (-not (Test-Path -LiteralPath $SkillDir -PathType Container)) { Write-Result ([ordered]@{ ok = $false; errors = @("not a directory: $SkillDir") }) 2 }
    $specObj = Read-Spec (Resolve-Path -LiteralPath $Spec).Path
    # Only the vendor[] rules are enforced here (a standalone re-run must be as safe as new-skill.ps1).
    $vendorErrors = @(Test-Spec $specObj | Where-Object { $_ -match '^(a vendor\[\]|vendor )' })
    if ($vendorErrors.Count -gt 0) { Write-Result ([ordered]@{ ok = $false; errors = $vendorErrors }) 2 }
    $skill = (Resolve-Path -LiteralPath $SkillDir).Path
    $done = @()
    foreach ($v in @(Get-Prop $specObj 'vendor' @())) {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ("ov-creator-vendor-{0}" -f ([guid]::NewGuid().ToString('N')))
        New-Item -ItemType Directory -Path $work | Out-Null
        $zip = $Archive
        if (-not $zip) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $zip = Join-Path $work 'source.zip'
            $url = '{0}/archive/{1}.zip' -f ([string]$v.repo), ([string]$v.commit)
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
        }
        $extract = Join-Path $work 'x'
        Expand-ArchiveSafely $zip $extract
        $tops = @(Get-ChildItem -LiteralPath $extract -Directory)
        if ($tops.Count -ne 1) { throw "unexpected archive layout for $($v.name): expected one top-level directory" }
        $root = $tops[0].FullName

        $license = @(Get-LicenseFiles $root | Select-Object -First 1)
        if ($license.Count -eq 0) { throw "no licence file found in $($v.repo); a repository without a licence cannot be vendored" }

        $dest = Join-Path $skill ('scripts\vendor\' + [string]$v.dest)
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
        Copy-Included $root $dest (Get-Prop $v 'include')
        Copy-Item -LiteralPath $license[0].FullName -Destination (Join-Path $dest $license[0].Name) -Force

        $applied = New-Object System.Collections.Generic.List[string]
        foreach ($patch in @(Get-Prop $v 'patches' @())) {
            if (-not (Test-SafeRelative ([string]$patch.file))) { throw "unsafe patch path: $($patch.file)" }
            $rel = ([string]$patch.file).Replace('/', '\')
            $path = Join-Path $dest $rel
            if (-not (Test-Path -LiteralPath $path)) { throw "patch target not found: $($patch.file)" }
            $text = Read-Utf8 $path
            foreach ($pair in @($patch.replace)) {
                $from = [string]@($pair)[0]; $to = [string]@($pair)[1]
                if (-not $text.Contains($from)) { throw "patch text not found in $($patch.file): $from" }
                $text = $text.Replace($from, $to)
                $applied.Add(('{0}: {1} -> {2}' -f $patch.file, $from, $to))
            }
            Write-Utf8 $path $text
        }
        $notes = @('Vendored by local-ov-skill-creator.', ('repo:    ' + $v.repo), ('commit:  ' + $v.commit), ('license: ' + $v.license), '', 'Patches applied (file: from -> to):') + @($applied)
        Write-Utf8 (Join-Path $dest 'VENDORED_FROM.txt') (($notes -join "`n") + "`n")
        $done += [string]$v.name
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        $work = $null
    }
    Write-Result ([ordered]@{ ok = $true; vendored = $done }) 0
} catch {
    if ($work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Result ([ordered]@{ ok = $false; errors = @($_.Exception.Message) }) 1
}
