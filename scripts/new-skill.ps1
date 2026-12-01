# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Scaffolds a generated skill from a skill spec JSON: a complete, contract-
# conforming release layout whose only unfinished parts are the engine files
# the agent writes from the source notebook (scripts\engine.py and, when the
# spec converts models, scripts\convert_model.py).
#
# Usage: new-skill.ps1 -Spec <skill-spec.json> [-OutDir <dir>] [-Force] [-SkipVendor]
#
# stdout is one JSON object: {"ok":true,...} or {"ok":false,"errors":[...]}.
# Exit codes: 0 ok, 1 failed, 2 invalid spec or arguments.
# Keep this file pure ASCII (no BOM, no CJK).

param(
    [Parameter(Mandatory = $true)][string]$Spec,
    [string]$OutDir = (Get-Location).Path,
    [switch]$Force,
    [switch]$SkipVendor,
    # Test hook: a local archive used instead of downloading vendor sources.
    [string]$VendorArchive
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\render-skill.ps1')

$CreatorRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$TemplatesDir = Join-Path $CreatorRoot 'templates'

# Shared files: the snapshot built into the creator package, else the repo.
function Get-SharedRoot {
    $vendor = Join-Path $CreatorRoot 'vendor'
    if (Test-Path (Join-Path $vendor 'scripts\install-env.ps1')) {
        return @{ Scripts = (Join-Path $vendor 'scripts'); Platform = (Join-Path $vendor 'bin\platform.ps1'); Docs = (Join-Path $vendor 'docs') }
    }
    $common = [System.IO.Path]::GetFullPath((Join-Path $CreatorRoot '..\..\..\common'))
    $platform = [System.IO.Path]::GetFullPath((Join-Path $CreatorRoot '..\..\platform.ps1'))
    if ((Test-Path (Join-Path $common 'scripts\install-env.ps1')) -and (Test-Path $platform)) {
        return @{ Scripts = (Join-Path $common 'scripts'); Platform = $platform; Docs = (Join-Path $common 'docs') }
    }
    throw 'Shared files not found: build the creator (build.ps1) or run it from the repository.'
}

try {
    if (-not (Test-Path -LiteralPath $Spec)) { Write-Result ([ordered]@{ ok = $false; errors = @("spec file not found: $Spec") }) 2 }
    $specObj = Read-Spec (Resolve-Path -LiteralPath $Spec).Path
    $errors = @(Test-Spec $specObj)
    if ($errors.Count -gt 0) { Write-Result ([ordered]@{ ok = $false; errors = $errors }) 2 }
    $norm = Get-NormalizedSpec $specObj

    $outRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
    $skillDir = Join-Path $outRoot ([string]$norm.name)
    if (Test-InsideSrcSkills $skillDir) {
        Write-Result ([ordered]@{ ok = $false; errors = @("generated skills must not be written into a src\skills\ tree (hand them over with docs\new-skill-guide.md): $skillDir") }) 2
    }
    $shared = Get-SharedRoot
    if (Test-Path -LiteralPath $skillDir) {
        if (-not $Force) { Write-Result ([ordered]@{ ok = $false; errors = @("output already exists (use -Force to replace it): $skillDir") }) 2 }
        Remove-Item -LiteralPath $skillDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path (Join-Path $skillDir 'scripts') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $skillDir 'bin') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $skillDir 'docs') -Force | Out-Null

    # Shared contract files, copied verbatim.
    Copy-Item -LiteralPath $shared.Platform -Destination (Join-Path $skillDir $script:SharedPlatform) -Force
    foreach ($f in $script:SharedScripts) {
        Copy-Item -LiteralPath (Join-Path $shared.Scripts $f) -Destination (Join-Path $skillDir "scripts\$f") -Force
    }

    # Skill-specific template files with their tokens filled in.
    $convertOn = Test-ConvertOn $norm
    $tokens = @{
        SKILL_NAME  = [string]$norm.name
        RUN_USAGE   = (Get-RunUsage $norm)
        RUN_PURPOSE = [string]$norm.run_purpose_en
        LOG_PREFIX  = [string]$norm.log_prefix
    }
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $TemplatesDir 'skill\scripts') -File) {
        if ($file.Name -eq 'convert_model.py' -and -not $convertOn) { continue }
        $text = Expand-Tokens (Read-Utf8 $file.FullName) $tokens
        Assert-NoTokens $text $file.Name
        Write-Utf8 (Join-Path $skillDir "scripts\$($file.Name)") $text
    }

    # Metadata, runtime spec, requirements, SKILL.md.
    Write-Utf8 (Join-Path $skillDir 'scripts\skill_spec.json') ((ConvertTo-PrettyJson $norm 12) + "`n")
    Write-Utf8 (Join-Path $skillDir 'meta.json') (Get-MetaJson $norm $TemplatesDir)
    Write-Utf8 (Join-Path $skillDir 'info.json') (Get-InfoJson $norm)
    Write-Utf8 (Join-Path $skillDir 'requirements.txt') (Get-RequirementsText $norm)
    Write-Utf8 (Join-Path $skillDir 'SKILL.md') (Join-SkillMd $norm $TemplatesDir)

    # Disclaimer: the shared renderer, fed the models plus every vendored source.
    $tmpInfo = Join-Path ([System.IO.Path]::GetTempPath()) ("ov-creator-info-{0}.json" -f ([guid]::NewGuid().ToString('N')))
    try {
        Write-Utf8 $tmpInfo (Get-DisclaimerInfoJson $norm)
        $renderer = Join-Path $shared.Scripts 'render-disclaimer.ps1'
        & $renderer -InfoJson $tmpInfo -Template (Join-Path $shared.Docs 'disclaimer.md') -Output (Join-Path $skillDir 'docs\disclaimer.md')
    } finally {
        Remove-Item -LiteralPath $tmpInfo -Force -ErrorAction SilentlyContinue
    }

    # Third-party sources, pinned and patched.
    $vendored = @()
    if (@(Get-Prop $norm 'vendor' @()).Count -gt 0 -and -not $SkipVendor) {
        $vendorArgs = @{ Spec = (Resolve-Path -LiteralPath $Spec).Path; SkillDir = $skillDir }
        if ($VendorArchive) { $vendorArgs['Archive'] = $VendorArchive }
        $vendorOut = @(& (Join-Path $PSScriptRoot 'vendor-source.ps1') @vendorArgs)
        $vendorExit = $LASTEXITCODE
        if ($vendorExit -ne 0) {
            $detail = 'vendor-source.ps1 failed'
            try { $detail = (@((($vendorOut -join "`n") | ConvertFrom-Json).errors) -join '; ') } catch {}
            # Do not leave a half-built skill behind: the next run would need -Force.
            if (-not (Remove-TreeWithRetry $skillDir)) { $detail += "; the partial output could not be removed: $skillDir" }
            throw "vendoring failed: $detail"
        }
        $vendored = @(@(Get-Prop $norm 'vendor' @()) | ForEach-Object { [string]$_.name })
    }

    $todo = @('Write scripts\engine.py (load/run) from the notebook inference cells')
    if ($convertOn) { $todo += 'Write scripts\convert_model.py (convert) from the notebook conversion cells' }
    if (@(Get-Prop $norm 'vendor' @()).Count -gt 0 -and $SkipVendor) { $todo += 'Run scripts\vendor-source.ps1 (vendoring was skipped)' }
    $todo += 'Copy bundled files the engine needs into the package (for example model helper files), then run validate-skill.ps1 and package-skill.ps1'

    Write-Result ([ordered]@{
        ok        = $true
        skill_dir = $skillDir
        name      = [string]$norm.name
        vendored  = $vendored
        todo      = $todo
    }) 0
} catch {
    Write-Result ([ordered]@{ ok = $false; errors = @($_.Exception.Message) }) 1
}
