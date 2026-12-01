# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Static validation of a generated skill against the repo's tool contract.
# Nothing is executed and nothing is written: this only reads the package.
#
# Usage: validate-skill.ps1 -SkillDir <generated skill dir>
#
# stdout is one JSON object {"ok":..,"errors":[..],"warnings":[..]}.
# Exit codes: 0 valid (warnings allowed), 1 errors found, 2 bad arguments.
# Keep this file pure ASCII (no BOM, no CJK).

param(
    [Parameter(Mandatory = $true)][string]$SkillDir
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\render-skill.ps1')

$errors = New-Object System.Collections.Generic.List[string]
$warnings = New-Object System.Collections.Generic.List[string]

function Finish {
    $ok = ($errors.Count -eq 0)
    Write-Output (ConvertTo-Json -InputObject ([ordered]@{ ok = $ok; errors = @($errors); warnings = @($warnings) }) -Depth 4 -Compress)
    if ($ok) { exit 0 } else { exit 1 }
}

if (-not (Test-Path -LiteralPath $SkillDir -PathType Container)) {
    Write-Output (ConvertTo-Json -InputObject ([ordered]@{ ok = $false; errors = @("not a directory: $SkillDir"); warnings = @() }) -Compress)
    exit 2
}
$root = (Resolve-Path -LiteralPath $SkillDir).Path
$dirName = Split-Path -Leaf $root
$TemplatesDir = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')).Path 'templates'

function Read-Json([string]$Path, [string]$What) {
    try { return (Read-Utf8 $Path) | ConvertFrom-Json } catch { $errors.Add("$What is not valid JSON: $($_.Exception.Message)"); return $null }
}

# --- Required files and forbidden leftovers ---------------------------------------
# The shared contract files plus every template script (convert_model.py only when converting, checked below).
$verbatim = @($script:SharedPlatform) + @($script:SharedScripts | ForEach-Object { "scripts\$_" })
$templateScripts = @(Get-ChildItem -LiteralPath (Join-Path $TemplatesDir 'skill\scripts') -File | Where-Object { $_.Name -ne 'convert_model.py' } | ForEach-Object { "scripts\$($_.Name)" })
$required = @('SKILL.md', 'meta.json', 'info.json', 'requirements.txt', 'docs\disclaimer.md', 'scripts\skill_spec.json') + $verbatim + $templateScripts
foreach ($r in $required) { if (-not (Test-Path -LiteralPath (Join-Path $root $r))) { $errors.Add("missing file: $r") } }
foreach ($bad in @('tests', 'run', 'build.ps1', '.disclaimer_accepted', 'dist')) {
    if (Test-Path -LiteralPath (Join-Path $root $bad)) { $errors.Add("must not ship: $bad") }
}
foreach ($cache in @(Get-ChildItem -LiteralPath $root -Recurse -Force -Directory -Filter '__pycache__' -ErrorAction SilentlyContinue)) {
    $errors.Add("must not ship: $($cache.FullName.Substring($root.Length + 1))")
}
if ($errors.Count -gt 0 -and -not (Test-Path -LiteralPath (Join-Path $root 'scripts\skill_spec.json'))) { Finish }

# --- JSON files -------------------------------------------------------------------
$spec = Read-Json (Join-Path $root 'scripts\skill_spec.json') 'scripts\skill_spec.json'
$meta = Read-Json (Join-Path $root 'meta.json') 'meta.json'
$info = Read-Json (Join-Path $root 'info.json') 'info.json'
if ($null -eq $spec -or $null -eq $meta -or $null -eq $info) { Finish }

$specErrors = @(Test-Spec $spec)
foreach ($e in $specErrors) {
    # The normalized spec of a package already carries the automatic --output param.
    if ($e -like '*output_file*' -or $e -like 'a param named output*') { continue }
    $errors.Add("skill_spec.json: $e")
}

if ($meta.name -ne $dirName) { $errors.Add("meta.json name '$($meta.name)' must equal the directory name '$dirName'") }
if ($meta.name -ne $spec.name) { $errors.Add('meta.json name differs from skill_spec.json name') }
if ($meta.version -ne $spec.version) { $errors.Add("meta.json version '$($meta.version)' differs from skill_spec.json version '$($spec.version)'") }
if ($meta.PSObject.Properties['id']) { $warnings.Add('meta.json carries an id: ids are assigned by the store, remove it unless it was assigned') }
foreach ($k in @('display_name', 'display_description', 'detail_describe', 'use_cases', 'version', 'name')) {
    if (-not (Has-Prop $meta $k)) { $errors.Add("meta.json is missing $k") }
}

if (-not (Has-Prop $info 'venv_name')) { $errors.Add('info.json is missing venv_name') }
if (-not (Has-Prop $info 'python_version')) { $errors.Add('info.json is missing python_version') }
if ($info.venv_name -ne $spec.venv_name) { $errors.Add('info.json venv_name differs from skill_spec.json') }
$status = Get-Prop $info 'status'
if ($null -eq $status -or -not (Has-Prop $status 'run_success_label') -or -not (Has-Prop $status 'run_result_hint')) {
    $errors.Add('info.json status needs run_success_label and run_result_hint')
} elseif ([string]$status.run_result_hint -match '^(?i)then\b') {
    $errors.Add('info.json status.run_result_hint must not start with Then')
}
$models = @(Get-Prop $info 'models' @())
if ($models.Count -eq 0) { $errors.Add('info.json models[] is empty') }
foreach ($m in $models) {
    foreach ($f in @('model_id', 'display_name', 'dir_name', 'required_files')) {
        if (-not (Has-Prop $m $f)) { $errors.Add("info.json models[] entry is missing $f") }
    }
}
if ($info.PSObject.Properties['mem_need_gb']) { $errors.Add('info.json must not carry mem_need_gb (server-era field)') }

# --- Encoding: pure ASCII, no BOM, in everything the host executes ---------------------
# (-Include is ignored together with -LiteralPath on Windows PowerShell 5.1, so filter by extension.)
$scriptFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object { @('.ps1', '.py') -contains $_.Extension -and $_.FullName -notmatch '\\scripts\\vendor\\' })
# The shared contract files ($verbatim) are verbatim copies from src\common; their
# encoding is the repo's business, not the generated skill's.
foreach ($f in $scriptFiles) {
    $rel = $f.FullName.Substring($root.Length + 1)
    if ($verbatim -contains $rel) { continue }
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $errors.Add("BOM in $rel") }
    $line = 1
    foreach ($b in $bytes) {
        if ($b -eq 10) { $line++ }
        if ($b -gt 127) { $errors.Add("non-ASCII byte in $rel (line $line)"); break }
    }
}

# --- PowerShell syntax --------------------------------------------------------------
foreach ($f in @($scriptFiles | Where-Object { $_.Extension -eq '.ps1' })) {
    $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$parseErrors)
    foreach ($pe in @($parseErrors)) { $errors.Add("PowerShell syntax error in $($f.Name) line $($pe.Extent.StartLineNumber): $($pe.Message)") }
}

# --- Python syntax (ast.parse: writes no __pycache__) -------------------------------------
$python = $null
foreach ($candidate in @('python', 'py')) {
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        # On machines without Python, `python` can be the Microsoft Store alias stub: it must really run.
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $null = & $cmd.Source -I -c 'import sys' 2>&1; $works = ($LASTEXITCODE -eq 0) } catch { $works = $false } finally { $ErrorActionPreference = $previous }
        if ($works) { $python = $cmd.Source; break }
    }
}
# $null when the file parses, else the parser's last line. The 2>&1 only captures the
# checker's own message; it is not a tool call.
function Get-PythonSyntaxError([string]$Path) {
    # Windows PowerShell 5.1 turns native stderr into a terminating error under 'Stop'.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $python -I -c "import ast,sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())" $Path 2>&1
        $pyExit = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($pyExit -eq 0) { return $null }
    return ((@($out) | Select-Object -Last 1) -join ' ')
}

if ($null -eq $python) {
    $warnings.Add('python not found: the Python syntax check was skipped')
} else {
    foreach ($f in @($scriptFiles | Where-Object { $_.Extension -eq '.py' })) {
        $syntax = Get-PythonSyntaxError $f.FullName
        if ($null -ne $syntax) { $errors.Add("Python syntax error in $($f.Name): $syntax") }
    }
}

# --- Engine files must be written, not stubs ------------------------------------------------
$enginePath = Join-Path $root 'scripts\engine.py'
if (Test-Path -LiteralPath $enginePath) {
    $engineText = Read-Utf8 $enginePath
    if ($engineText -match 'NotImplementedError\("engine\.') { $errors.Add('scripts\engine.py is still the unimplemented stub') }
    foreach ($fn in @('load', 'run')) {
        if ($engineText -notmatch "(?m)^def\s+$fn\s*\(") { $errors.Add("scripts\engine.py does not define $fn()") }
    }
    if ($engineText -match '(?m)^(import|from)\s+(torch|openvino|numpy|scipy|librosa|soundfile)\b') {
        $errors.Add('scripts\engine.py imports a heavy package at module level; import it inside load()/run()')
    }
}
$convertOn = Test-ConvertOn $spec
$convertPath = Join-Path $root 'scripts\convert_model.py'
if ($convertOn) {
    if (-not (Test-Path -LiteralPath $convertPath)) { $errors.Add('convert.enabled but scripts\convert_model.py is missing') }
    else {
        $convertText = Read-Utf8 $convertPath
        if ($convertText -match 'NotImplementedError\("convert_model\.') { $errors.Add('scripts\convert_model.py is still the unimplemented stub') }
        if ($convertText -notmatch '(?m)^def\s+convert\s*\(') { $errors.Add('scripts\convert_model.py does not define convert()') }
    }
} elseif (Test-Path -LiteralPath $convertPath) {
    $warnings.Add('scripts\convert_model.py exists but convert is not enabled in skill_spec.json')
}

# --- requirements.txt ----------------------------------------------------------------
$reqPath = Join-Path $root 'requirements.txt'
if (Test-Path -LiteralPath $reqPath) {
    foreach ($line in ((Read-Utf8 $reqPath) -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        # modelscope stays unpinned like in every shipping skill.
        if ($t -notmatch '==' -and $t -ne 'modelscope') { $warnings.Add("requirements.txt line is not pinned with ==: $t") }
    }
}

# --- Vendored sources ------------------------------------------------------------------
foreach ($v in @(Get-Prop $spec 'vendor' @())) {
    $dest = Join-Path $root ('scripts\vendor\' + [string]$v.dest)
    if (-not (Test-Path -LiteralPath $dest)) { $errors.Add("vendored source missing: scripts\vendor\$($v.dest)"); continue }
    $licenses = @(Get-LicenseFiles $dest)
    if ($licenses.Count -eq 0) { $errors.Add("vendored source $($v.name) has no licence file") }
    foreach ($lic in $licenses) {
        if ($lic.Length -eq 0) { $errors.Add("vendored source $($v.name): the licence file $($lic.Name) is empty") }
    }
    $fromPath = Join-Path $dest 'VENDORED_FROM.txt'
    if (-not (Test-Path -LiteralPath $fromPath)) { $errors.Add("vendored source $($v.name) has no VENDORED_FROM.txt") }
    elseif (-not (Read-Utf8 $fromPath).Contains([string]$v.commit)) { $errors.Add("vendored source $($v.name): VENDORED_FROM.txt does not record the pinned commit") }
    foreach ($inc in @(Get-Prop $v 'include' @())) {
        if (-not (Test-Path -LiteralPath (Join-Path $dest ([string]$inc).Replace('/', '\')))) { $errors.Add("vendored source $($v.name): included path missing: $inc") }
    }
    # A patch can break syntax: parse every patched Python file.
    foreach ($patch in @(Get-Prop $v 'patches' @())) {
        $patched = Join-Path $dest ([string]$patch.file).Replace('/', '\')
        if (-not (Test-Path -LiteralPath $patched)) { $errors.Add("vendored source $($v.name): patched file missing: $($patch.file)"); continue }
        if ($null -ne $python -and $patched.EndsWith('.py')) {
            $syntax = Get-PythonSyntaxError $patched
            if ($null -ne $syntax) { $errors.Add("vendored source $($v.name): the patched file $($patch.file) does not parse: $syntax") }
        }
    }
}

# --- Disclaimer ----------------------------------------------------------------------------
$disclaimerPath = Join-Path $root 'docs\disclaimer.md'
if (Test-Path -LiteralPath $disclaimerPath) {
    $d = Read-Utf8 $disclaimerPath
    if ($d.Contains('{model list}')) { $errors.Add('docs\disclaimer.md still has the literal {model list}') }
    foreach ($m in $models) { if (-not $d.Contains([string]$m.display_name)) { $errors.Add("docs\disclaimer.md does not list model: $($m.display_name)") } }
    foreach ($v in @(Get-Prop $spec 'vendor' @())) { if (-not $d.Contains([string]$v.name)) { $errors.Add("docs\disclaimer.md does not list vendored source: $($v.name)") } }
}

# --- Error codes the package's own tools can report ------------------------------------------
# Python tools: the jsonio.<CODE> constants they use (a constant whose value is its own name).
# PowerShell tools: the codes they write themselves (-Code 'X' or code = 'X').
function Get-ToolErrorCodes {
    $known = @{}
    $jsonio = Join-Path $root 'scripts\jsonio.py'
    if (Test-Path -LiteralPath $jsonio) {
        foreach ($m in [regex]::Matches((Read-Utf8 $jsonio), '(?m)^([A-Z][A-Z_]+)\s*=\s*"\1"')) { $known[$m.Groups[1].Value] = $true }
    }
    $codes = New-Object System.Collections.Generic.SortedSet[string]
    foreach ($f in $scriptFiles) {
        $text = Read-Utf8 $f.FullName
        if ($f.Extension -eq '.py') {
            foreach ($m in [regex]::Matches($text, '\bjsonio\.([A-Z][A-Z_]+)\b')) { if ($known.ContainsKey($m.Groups[1].Value)) { $null = $codes.Add($m.Groups[1].Value) } }
        } else {
            foreach ($m in [regex]::Matches($text, "(?:-Code\s+|\bcode\s*=\s*)'([A-Z][A-Z_]+)'")) { $null = $codes.Add($m.Groups[1].Value) }
        }
    }
    return @($codes)
}

# --- SKILL.md ------------------------------------------------------------------------------
$skillPath = Join-Path $root 'SKILL.md'
if (Test-Path -LiteralPath $skillPath) {
    $s = (Read-Utf8 $skillPath) -replace "`r`n", "`n"
    if (-not $s.StartsWith("---`n")) { $errors.Add('SKILL.md has no frontmatter') }
    elseif ($s -notmatch "(?m)^name:\s*$([regex]::Escape($dirName))\s*$") { $errors.Add("SKILL.md frontmatter name must be $dirName") }
    if ($s -notmatch '(?m)^description:') { $errors.Add('SKILL.md frontmatter has no description') }
    if ($s -match '@@[A-Z_0-9]+@@') { $errors.Add("SKILL.md has an unresolved token: $($Matches[0])") }
    $headingsFile = Join-Path $TemplatesDir 'required-headings.txt'
    if (Test-Path -LiteralPath $headingsFile) {
        foreach ($h in ((Read-Utf8 $headingsFile) -split "`r?`n")) {
            if ($h.Trim() -ne '' -and -not $s.Contains($h.Trim())) { $errors.Add("SKILL.md is missing the section: $($h.Trim())") }
        }
    }
    foreach ($p in @($spec.params)) { if (-not $s.Contains([string]$p.flag)) { $errors.Add("SKILL.md does not mention the run argument $($p.flag)") } }
    foreach ($code in (Get-ToolErrorCodes)) {
        if (-not $s.Contains($code)) { $errors.Add("SKILL.md failure table does not mention $code") }
    }
    foreach ($tool in @('bin\platform.ps1', 'scripts\install-env.ps1', 'scripts\download-model.ps1', 'scripts\run.ps1', 'scripts\status.ps1')) {
        if (-not $s.Contains($tool)) { $errors.Add("SKILL.md does not mention the tool $tool") }
    }
    if (-not $s.Contains([string]$spec.output.result_key)) { $errors.Add("SKILL.md does not mention result.$($spec.output.result_key)") }
}

Finish
