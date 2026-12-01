# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

# Shared helpers of the creator scripts and build.ps1 (dot-source this file):
# spec loading and validation, token expansion, and rendering of SKILL.md,
# meta.json and info.json from a skill spec.
# Keep this file pure ASCII (no BOM, no CJK): Windows PowerShell 5.1 reads
# BOM-less scripts as ANSI. Chinese text lives in templates\strings.zh.json and
# the template .md files, which are read as UTF-8.

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$script:ParamKinds = @('string', 'text', 'int', 'float', 'flag', 'input_file', 'output_file', 'device')
$script:NonAipcPolicies = @('cloud', 'cpu', 'unsupported')
# Device families a `device` param may offer; gpu also takes an index (gpu.0, gpu.1, ...).
$script:DeviceFamilies = @('cpu', 'gpu', 'npu')

# The shared contract files every generated skill carries verbatim, the single list
# used by build.ps1 (snapshot), new-skill.ps1 (copy) and validate-skill.ps1 (check).
$script:SharedScripts = @('install-env.ps1', 'progress-status.ps1', 'status.ps1', 'jsonio.py', 'model_download.py')
$script:SharedPlatform = 'bin\platform.ps1'

# One JSON object on stdout, then exit: the output contract of every creator script.
function Write-Result($Object, [int]$Code) {
    Write-Output (ConvertTo-Json -InputObject $Object -Depth 6 -Compress)
    exit $Code
}

# Deletes a directory tree, retrying while a scanner or indexer briefly holds a file that was
# just written. Returns $true when the tree is gone.
function Remove-TreeWithRetry([string]$Path, [int]$Attempts = 10) {
    for ($i = 0; $i -lt $Attempts; $i++) {
        if (-not (Test-Path -LiteralPath $Path)) { return $true }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $Path)) { return $true }
        Start-Sleep -Milliseconds 300
    }
    return -not (Test-Path -LiteralPath $Path)
}

# True when a path lies inside a repository's src\skills\ tree: generated skills never go there.
function Test-InsideSrcSkills([string]$Path) {
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\') + '\'
    return ($full -match '(?i)\\src\\skills\\')
}

function Read-Utf8([string]$Path) {
    return [System.IO.File]::ReadAllText($Path, $script:Utf8NoBom)
}

function Write-Utf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function Has-Prop($Object, [string]$Name) {
    return ($null -ne $Object) -and ($null -ne $Object.PSObject.Properties[$Name]) -and ($null -ne $Object.$Name)
}

function Get-Prop($Object, [string]$Name, $Default = $null) {
    if (Has-Prop $Object $Name) { return $Object.$Name }
    return $Default
}

# ConvertTo-Json escapes < > & ' as \uXXXX on Windows PowerShell 5.1; undo that
# so the generated JSON files stay readable.
function ConvertTo-PrettyJson($Object, [int]$Depth = 10) {
    $json = ConvertTo-Json -InputObject $Object -Depth $Depth
    $json = $json.Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0026', '&').Replace('\u0027', "'")
    return $json
}

function Read-Spec([string]$Path) {
    return (Read-Utf8 $Path) | ConvertFrom-Json
}

function Get-Strings([string]$TemplatesDir) {
    return (Read-Utf8 (Join-Path $TemplatesDir 'strings.zh.json')) | ConvertFrom-Json
}

function Format-Str([string]$Template, [hashtable]$Values) {
    $text = $Template
    foreach ($key in $Values.Keys) { $text = $text.Replace('{' + $key + '}', [string]$Values[$key]) }
    return $text
}

# A relative path that stays inside its base: no rooted or drive paths, no "..".
function Test-SafeRelative([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $p = $Path.Replace('\', '/')
    if ($p.StartsWith('/') -or $p -match '^[A-Za-z]:' -or $p.Contains(':')) { return $false }
    foreach ($part in $p.Split('/')) { if ($part -eq '..') { return $false } }
    return $true
}

# The licence files at the top of a source tree (LICENSE, LICENCE.txt, COPYING, ...).
function Get-LicenseFiles([string]$Dir) {
    return @(Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Name -match '^(?i)(LICEN[CS]E|COPYING)' })
}

function Test-ConvertOn($Spec) {
    $convert = Get-Prop $Spec 'convert'
    return ($null -ne $convert) -and [bool](Get-Prop $convert 'enabled' $false)
}

# The spec's device param (kind device), or $null.
function Get-DeviceParam($Spec) {
    foreach ($p in @(Get-Prop $Spec 'params' @())) { if ([string](Get-Prop $p 'kind' 'string') -eq 'device') { return $p } }
    return $null
}

# Returns a list of error strings; empty means the spec is valid.
function Test-Spec($Spec) {
    $errors = New-Object System.Collections.Generic.List[string]
    function Need($cond, $msg) { if (-not $cond) { $errors.Add($msg) } }

    foreach ($f in @('name', 'version', 'display_name', 'display_name_en', 'task_name_zh', 'description_zh',
            'display_description', 'venv_name', 'python_version', 'run_purpose_en', 'run_purpose_zh', 'log_prefix')) {
        Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $Spec $f))) "missing field: $f"
    }
    $name = [string](Get-Prop $Spec 'name')
    if ($name) { Need ($name -match '^local-[a-z0-9]+(-[a-z0-9]+)*$') "name must look like local-<feature> (lowercase, digits, hyphens): $name" }
    $version = [string](Get-Prop $Spec 'version')
    if ($version) { Need ($version -match '^\d+\.\d+\.\d+$') "version must be x.y.z: $version" }
    $logPrefix = [string](Get-Prop $Spec 'log_prefix')
    if ($logPrefix) { Need ($logPrefix -match '^[a-z0-9-]+$') "log_prefix must be lowercase ASCII: $logPrefix" }
    $venv = [string](Get-Prop $Spec 'venv_name')
    if ($venv) { Need ($venv -match '^[A-Za-z0-9._-]+$') "venv_name has invalid characters: $venv" }

    Need (@(Get-Prop $Spec 'requirements' @()).Count -gt 0) 'requirements must list at least one package'
    foreach ($r in @(Get-Prop $Spec 'requirements' @())) { Need (([string]$r) -match '^[^\r\n]+$') "requirements entries must be single lines: $r" }
    $models = @(Get-Prop $Spec 'models' @())
    Need ($models.Count -gt 0) 'models must list at least one model'
    $dirNames = @{}
    foreach ($m in $models) {
        foreach ($f in @('model_id', 'display_name', 'dir_name')) { Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $m $f))) "a models[] entry is missing $f" }
        Need (@(Get-Prop $m 'required_files' @()).Count -gt 0) "models[] $(Get-Prop $m 'model_id' '?'): required_files must not be empty"
        $d = [string](Get-Prop $m 'dir_name')
        if ($d) { if ($dirNames.ContainsKey($d)) { $errors.Add("duplicate models[] dir_name: $d") } else { $dirNames[$d] = $true } }
    }

    $convert = Get-Prop $Spec 'convert'
    $convertOn = Test-ConvertOn $Spec
    if ($convertOn) {
        Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $convert 'dir_name'))) 'convert.dir_name is required when convert.enabled'
        Need (@(Get-Prop $convert 'required_files' @()).Count -gt 0) 'convert.required_files is required when convert.enabled'
        $cd = [string](Get-Prop $convert 'dir_name')
        if ($cd -and $dirNames.ContainsKey($cd)) { $errors.Add("convert.dir_name collides with a models[] dir_name: $cd") }
    }

    foreach ($v in @(Get-Prop $Spec 'vendor' @())) {
        foreach ($f in @('name', 'repo', 'commit', 'license', 'dest')) { Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $v $f))) "a vendor[] entry is missing $f" }
        $c = [string](Get-Prop $v 'commit')
        if ($c) { Need ($c -match '^[0-9a-f]{40}$') "vendor commit must be a full 40-hex SHA (a pinned commit): $c" }
        $r = [string](Get-Prop $v 'repo')
        if ($r) { Need ($r -match '^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') "vendor repo must be an https://github.com/<owner>/<repo> URL: $r" }
        $dest = [string](Get-Prop $v 'dest')
        if ($dest) { Need ($dest -match '^[A-Za-z0-9_-]+$') "vendor dest must be a single directory name: $dest" }
        # Copyleft sources are not vendored (ADR 0003, Q13 of the creator design).
        $lic = [string](Get-Prop $v 'license')
        if ($lic) { Need ($lic -notmatch '(?i)(\b[AL]?GPL|General Public License)') "vendor $(Get-Prop $v 'name' '?'): copyleft licence ($lic) cannot be vendored" }
    }

    $params = @(Get-Prop $Spec 'params' @())
    Need ($params.Count -gt 0) 'params must list at least one argument'
    $names = @{}
    $flags = @{}
    foreach ($p in $params) {
        $pn = [string](Get-Prop $p 'name'); $pf = [string](Get-Prop $p 'flag'); $pk = [string](Get-Prop $p 'kind' 'string')
        Need ($pn -match '^[a-z][a-z0-9_]*$') "param name must be snake_case: $pn"
        Need ($pf -match '^--[a-z][a-z0-9-]*$') "param flag must look like --some-flag: $pf"
        Need ($script:ParamKinds -contains $pk) "param $pn has an unknown kind: $pk"
        Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $p 'help'))) "param $pn needs a help text"
        if ($names.ContainsKey($pn)) { $errors.Add("duplicate param name: $pn") } else { $names[$pn] = $true }
        if ($flags.ContainsKey($pf)) { $errors.Add("duplicate param flag: $pf") } else { $flags[$pf] = $true }
        if ($pf -eq '--log') { $errors.Add('--log is reserved') }
        if ($pk -eq 'output_file') { $errors.Add("param $pn : use the top-level output block, the --output param is added automatically") }
        if ($pn -eq 'device') { Need ($pk -eq 'device') 'param device must use kind device (it accepts cpu, gpu, gpu.N)' }
        if ($pk -eq 'device') {
            $fams = @(@(Get-Prop $p 'choices' @()) | ForEach-Object { [string]$_ })
            Need ($fams.Count -gt 0) "param $pn (kind device) needs choices, e.g. [`"cpu`", `"gpu`"]"
            foreach ($c in $fams) { Need ($script:DeviceFamilies -contains $c) "param $pn (kind device): choice must be one of $($script:DeviceFamilies -join ', '): $c" }
            if (Has-Prop $p 'default') { Need ($fams -contains [string]$p.default) "param $pn (kind device): default must be one of its choices" }
        }
    }
    Need (@($params | Where-Object { [string](Get-Prop $_ 'kind' 'string') -eq 'device' }).Count -le 1) 'at most one param may have kind device'
    foreach ($g in @(Get-Prop $Spec 'exactly_one_of' @())) {
        foreach ($n in @($g)) { Need ($names.ContainsKey([string]$n)) "constraint refers to an unknown param: $n" }
    }

    $output = Get-Prop $Spec 'output'
    Need ($null -ne $output) 'output block is required'
    if ($null -ne $output) {
        $outputKind = [string](Get-Prop $output 'kind')
        Need (@('file', 'text') -contains $outputKind) 'output.kind must be file or text'
        Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $output 'result_key'))) 'output.result_key is required'
        if ($outputKind -eq 'file') {
            $ext = [string](Get-Prop $output 'ext')
            Need ($ext -match '^\.[a-z0-9]+$') 'output.ext must look like .wav'
            Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $output 'dir'))) 'output.dir is required (e.g. Music, Pictures, Documents)'
            Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $output 'prefix'))) 'output.prefix is required'
            if ($names.ContainsKey('output')) { $errors.Add('a param named output is added automatically for file outputs') }
        }
        if ($outputKind -eq 'text') { Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $Spec 'result_presentation'))) 'result_presentation is required when output.kind is text' }
    }
    $storeType = [string](Get-Prop $Spec 'store_type' '')
    if ($storeType) { Need ($storeType -match '^[^\r\n"\\]+$') 'store_type must be one line without double quotes or backslashes' }

    $status = Get-Prop $Spec 'status'
    Need ($null -ne $status) 'status block is required'
    if ($null -ne $status) {
        Need (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $status 'run_success_label'))) 'status.run_success_label is required'
        $hint = [string](Get-Prop $status 'run_result_hint')
        Need (-not [string]::IsNullOrWhiteSpace($hint)) 'status.run_result_hint is required'
        if ($hint) { Need ($hint -notmatch '^(?i)then\b') 'status.run_result_hint must not start with Then' }
    }

    Need ($script:NonAipcPolicies -contains [string](Get-Prop $Spec 'non_aipc' 'cloud')) 'non_aipc must be cloud, cpu or unsupported'
    Need (@(Get-Prop $Spec 'hosts' @()).Count -eq 0) 'hosts is not supported: the creator only produces the generic package'

    # --- Values that end up in file paths, generated scripts or YAML must be plain ---------------
    $dirPattern = '^[A-Za-z0-9._-]+$'
    foreach ($m in $models) {
        $d = [string](Get-Prop $m 'dir_name')
        if ($d) { Need (($d -match $dirPattern) -and ($d -notmatch '^\.+$')) "models[] dir_name must be a plain directory name: $d" }
        foreach ($f in @(Get-Prop $m 'required_files' @())) { Need (Test-SafeRelative ([string]$f)) "models[] $(Get-Prop $m 'model_id' '?'): unsafe required_files entry: $f" }
        foreach ($k in @('revision', 'link')) { if (Has-Prop $m $k) { Need (([string]$m.$k) -match '^[^\r\n"]+$') "models[] $k must be a single line without quotes" } }
        if (Has-Prop $m 'sha256') { Need ($m.sha256 -is [System.Management.Automation.PSCustomObject]) 'models[] sha256 must map file name to hash' }
    }
    if ($convertOn) {
        $cd = [string](Get-Prop $convert 'dir_name')
        if ($cd) { Need (($cd -match $dirPattern) -and ($cd -notmatch '^\.+$')) "convert.dir_name must be a plain directory name: $cd" }
        foreach ($f in @(Get-Prop $convert 'required_files' @())) { Need (Test-SafeRelative ([string]$f)) "unsafe convert.required_files entry: $f" }
        $share = Get-Prop (Get-Prop $Spec 'progress') 'download_share' $null
        if ($null -ne $share) { Need (($share -is [int] -or $share -is [double] -or $share -is [long]) -and $share -ge 1 -and $share -le 95) 'progress.download_share must be a number from 1 to 95' }
    }
    if ($null -ne $output) {
        $od = [string](Get-Prop $output 'dir')
        if ($od) { Need (($od -match '^[A-Za-z0-9 _.-]+$') -and ($od -notmatch '^\.+$')) "output.dir must be one plain folder name under the user profile: $od" }
        $op = [string](Get-Prop $output 'prefix')
        if ($op) { Need ($op -match '^[A-Za-z0-9_-]+$') "output.prefix must be letters, digits, - or _: $op" }
        $rk = [string](Get-Prop $output 'result_key')
        if ($rk) { Need ($rk -match '^[a-z][a-z0-9_]*$') "output.result_key must be snake_case: $rk" }
    }
    foreach ($f in @('run_purpose_en')) {
        $v = [string](Get-Prop $Spec $f)
        if ($v) { Need ($v -match '^[\x20-\x7e]+$') "$f must be one line of printable ASCII (it goes into a PowerShell comment)" }
    }
    foreach ($f in @('display_name', 'display_name_en', 'task_name_zh')) {
        $v = [string](Get-Prop $Spec $f)
        if ($v) { Need ($v -match '^[^\r\n"\\]+$') "$f must be one line without double quotes or backslashes (it goes into YAML frontmatter)" }
    }
    $policy = [string](Get-Prop $Spec 'non_aipc' 'cloud')
    if ($policy -eq 'cpu') {
        $deviceParam = Get-DeviceParam $Spec
        Need (($null -ne $deviceParam) -and (@(Get-Prop $deviceParam 'choices' @()) -contains 'cpu')) 'non_aipc cpu needs a device param (kind device) whose choices include cpu'
    }
    # A language choice that offers Chinese must default to Chinese (this repo's users are Chinese-speaking):
    # language, lang and every *_language / *_lang param (target_language, src_lang, ...).
    foreach ($p in $params) {
        if ([string](Get-Prop $p 'name') -notmatch '^([a-z0-9_]*_)?(lang|language)$') { continue }
        $zh = @(@(Get-Prop $p 'choices' @()) | Where-Object { [string]$_ -match '^(?i)(zh([-_].*)?|chinese)$' })
        if ($zh.Count -eq 0) { continue }
        $def = [string](Get-Prop $p 'default' '')
        Need ($zh -contains $def) "param $($p.name) offers Chinese ($($zh[0])): its default must be $($zh[0])"
    }
    foreach ($g in @(Get-Prop $Spec 'exactly_one_of' @())) {
        foreach ($n in @($g)) {
            foreach ($p in $params) {
                if ([string](Get-Prop $p 'name') -eq [string]$n) {
                    Need (-not (Has-Prop $p 'default')) "param $n is in a constraint group, so it cannot have a default"
                    Need ([string](Get-Prop $p 'kind' 'string') -ne 'flag') "param $n is a flag and cannot be in a constraint group"
                }
            }
        }
    }
    foreach ($fb in @(Get-Prop $Spec 'fallbacks' @())) {
        $fd = [string](Get-Prop $fb 'dir_name')
        $target = @($models | Where-Object { [string](Get-Prop $_ 'dir_name') -eq $fd })
        Need ($target.Count -eq 1) "fallbacks[] dir_name matches no model: $fd"
        Need (([string](Get-Prop $fb 'base_url')) -match '^https://[^\s]+$') "fallbacks[] base_url must be https: $(Get-Prop $fb 'base_url')"
        $files = @(Get-Prop $fb 'files' @())
        foreach ($f in $files) { Need (Test-SafeRelative ([string]$f)) "unsafe fallbacks[] file: $f" }
        if ($target.Count -eq 1) {
            foreach ($rf in @(Get-Prop $target[0] 'required_files' @())) { Need ($files -contains $rf) "fallbacks[] $fd does not list required file: $rf" }
        }
    }
    foreach ($v in @(Get-Prop $Spec 'vendor' @())) {
        foreach ($i in @(Get-Prop $v 'include' @())) { Need (Test-SafeRelative ([string]$i)) "vendor $(Get-Prop $v 'name' '?'): unsafe include path: $i" }
        foreach ($patch in @(Get-Prop $v 'patches' @())) {
            Need (Test-SafeRelative ([string](Get-Prop $patch 'file'))) "vendor $(Get-Prop $v 'name' '?'): unsafe patch file: $(Get-Prop $patch 'file')"
            $pairs = @(Get-Prop $patch 'replace' @())
            Need ($pairs.Count -gt 0) "vendor $(Get-Prop $v 'name' '?'): patch $(Get-Prop $patch 'file' '?') has no replace pairs"
            foreach ($pair in $pairs) {
                $items = @($pair)
                Need (($items.Count -eq 2) -and ($items[0] -is [string]) -and ($items[1] -is [string]) -and ([string]$items[0]).Length -gt 0) "vendor $(Get-Prop $v 'name' '?'): replace must be a list of [from, to] string pairs (patch $(Get-Prop $patch 'file' '?'))"
            }
        }
    }
    return $errors
}

# Fills the implicit parts of a validated spec (the --output param, defaults).
function Get-NormalizedSpec($Spec) {
    $json = ConvertTo-Json -InputObject $Spec -Depth 20
    $copy = $json | ConvertFrom-Json
    $output = $copy.output
    if ($output.kind -eq 'file') {
        $outParam = [pscustomobject]@{ name = 'output'; flag = '--output'; kind = 'string'; help = 'Output file path'; placeholder = '<output-path>' }
        $copy.params = @($copy.params) + @($outParam)
    }
    if (-not (Has-Prop $copy 'non_aipc')) { $copy | Add-Member -NotePropertyName non_aipc -NotePropertyValue 'cloud' }
    return $copy
}

function Expand-Tokens([string]$Text, [hashtable]$Map) {
    foreach ($key in $Map.Keys) { $Text = $Text.Replace('@@' + $key + '@@', [string]$Map[$key]) }
    return $Text
}

function Assert-NoTokens([string]$Text, [string]$What) {
    $m = [regex]::Match($Text, '@@[A-Z_0-9]+@@')
    if ($m.Success) { throw "Unresolved token $($m.Value) in $What" }
}

# --- Usage / parameter documentation -------------------------------------------

function Get-Placeholder($Param) {
    $ph = [string](Get-Prop $Param 'placeholder')
    if ($ph) { return $ph }
    $kind = [string](Get-Prop $Param 'kind' 'string')
    if ($kind -eq 'input_file') { return '<path>' }
    if ($kind -eq 'device') {
        $alts = @(@($Param.choices) | ForEach-Object { [string]$_ })
        if ($alts -contains 'gpu') { $alts += 'gpu.N' }
        return '<' + ($alts -join '|') + '>'
    }
    if ((Has-Prop $Param 'choices') -and @($Param.choices).Count -le 4) { return '<' + ((@($Param.choices) | ForEach-Object { [string]$_ }) -join '|') + '>' }
    return '<' + ([string]$Param.name).Replace('_', '-') + '>'
}

function Get-UsagePart($Param) {
    $kind = [string](Get-Prop $Param 'kind' 'string')
    if ($kind -eq 'flag') { return [string]$Param.flag }
    $ph = Get-Placeholder $Param
    if ($kind -in @('string', 'text') -and -not (Has-Prop $Param 'choices')) { return ('{0} "{1}"' -f $Param.flag, $ph) }
    return ('{0} {1}' -f $Param.flag, $ph)
}

function Get-RunUsage($Spec) {
    $params = @($Spec.params)
    $byName = @{}
    foreach ($p in $params) { $byName[[string]$p.name] = $p }
    $grouped = @{}
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($g in @(Get-Prop $Spec 'exactly_one_of' @())) {
        $alts = @(@($g) | ForEach-Object { Get-UsagePart $byName[[string]$_] })
        $parts.Add('(' + ($alts -join ' | ') + ')')
        foreach ($n in @($g)) { $grouped[[string]$n] = $true }
    }
    $required = New-Object System.Collections.Generic.List[string]
    $optional = New-Object System.Collections.Generic.List[string]
    foreach ($p in $params) {
        if ($grouped.ContainsKey([string]$p.name)) { continue }
        if (Get-Prop $p 'required' $false) { $required.Add((Get-UsagePart $p)) } else { $optional.Add('[' + (Get-UsagePart $p) + ']') }
    }
    $all = @($parts) + @($required) + @($optional)
    return ('scripts\run.ps1 ' + ($all -join ' ')).Trim()
}

function Get-RunParamsDoc($Spec, $Strings) {
    $lines = New-Object System.Collections.Generic.List[string]
    $oneOf = @{}
    foreach ($g in @(Get-Prop $Spec 'exactly_one_of' @())) {
        foreach ($n in @($g)) { $oneOf[[string]$n] = @(@($g) | Where-Object { [string]$_ -ne [string]$n }) }
    }
    $flagOf = @{}
    foreach ($p in @($Spec.params)) { $flagOf[[string]$p.name] = [string]$p.flag }
    foreach ($p in @($Spec.params)) {
        $kind = [string](Get-Prop $p 'kind' 'string')
        $req = if (Get-Prop $p 'required' $false) { $Strings.required } else { $Strings.optional }
        $help = [string]$p.help
        if ($p.name -eq 'output' -and $Spec.output.kind -eq 'file') {
            $help = Format-Str $Strings.output_param_help @{ dir = $Spec.output.dir; ext = $Spec.output.ext; prefix = $Spec.output.prefix }
        }
        $line = ('    - `{0}`: {1}' -f (Get-UsagePart $p), $help)
        if ($p.name -ne 'output') { $line += ('; ' + $req) }
        if ($kind -eq 'flag') { $line += ('; ' + $Strings.flag_note) }
        if ($kind -eq 'input_file') {
            $line += ('; ' + $Strings.input_file_note)
            if (Has-Prop $p 'exts') { $line += ('; ' + $Strings.exts + ': ' + ((@($p.exts) | ForEach-Object { '`' + $_ + '`' }) -join ', ')) }
        }
        if ($oneOf.ContainsKey([string]$p.name)) {
            $others = (@($oneOf[[string]$p.name]) | ForEach-Object { '`' + $flagOf[[string]$_] + '`' }) -join ', '
            $line += ('; ' + (Format-Str $Strings.one_of_note @{ others = $others }))
        }
        if (Has-Prop $p 'choices') {
            $descs = Get-Prop $p 'choice_help'
            $items = @()
            foreach ($c in @($p.choices)) {
                $d = if ($null -ne $descs -and (Has-Prop $descs ([string]$c))) { '->' + $descs.([string]$c) } else { '' }
                $items += ('`{0}`{1}' -f $c, $d)
            }
            $line += ('; ' + $Strings.choices + ': ' + ($items -join ', '))
            if ($kind -eq 'device' -and (@($p.choices) -contains 'gpu')) { $line += ('; ' + $Strings.gpu_index_note) }
        }
        if ((Has-Prop $p 'min') -or (Has-Prop $p 'max')) { $line += ('; ' + $Strings.range + ': ' + (Get-Prop $p 'min' '-') + ' - ' + (Get-Prop $p 'max' '-')) }
        if ((Has-Prop $p 'default') -and $kind -ne 'flag') { $line += ('; ' + $Strings.default + ' `' + [string]$p.default + '`') }
        $lines.Add($line)
    }
    return ($lines -join "`n")
}

function Get-ExampleResult($Spec) {
    $o = $Spec.output
    $result = [ordered]@{}
    $example = ''
    if ($o.kind -eq 'file') {
        $example = ('C:\Users\me\{0}\{1}_1700000000_ab12cd34{2}' -f $o.dir, $o.prefix, $o.ext)
        $result[[string]$o.result_key] = $example
    } else {
        $example = '...'
    }
    foreach ($f in @(Get-Prop $Spec 'result_fields' @())) {
        $k = [string]$f.key
        if (-not $result.Contains($k)) { $result[$k] = '...' }
    }
    $result['timing'] = [ordered]@{ load_s = 3.2; infer_s = 4.8; total_s = 8.1 }
    $json = ConvertTo-Json -InputObject $result -Depth 5 -Compress
    $json = $json.Replace('\u003c', '<').Replace('\u003e', '>')
    return @{ message = $example; json = $json }
}

# --- Frontmatter ---------------------------------------------------------------

function Get-IndentedBlock([string]$Text, [string]$Indent = '  ') {
    $lines = ($Text.Trim() -replace "`r", '') -split "`n"
    return (($lines | ForEach-Object { if ($_.Length -gt 0) { $Indent + $_ } else { '' } }) -join "`n")
}

function Get-Frontmatter($Spec) {
    $zh = Get-IndentedBlock ([string]$Spec.description_zh)
    return ("---`nname: {0}`ndescription: |`n{1}`n---`n" -f $Spec.name, $zh)
}

# --- SKILL.md ------------------------------------------------------------------

function Get-Fragment([string]$TemplatesDir, [string]$Name) {
    # TrimEnd only: the AIPC fragments start with the indentation of a nested list item.
    return (Read-Utf8 (Join-Path $TemplatesDir ('fragments\' + $Name))).TrimEnd()
}

function Get-SkillBodyMap($Spec, [string]$TemplatesDir) {
    $s = Get-Strings $TemplatesDir
    $convert = Get-Prop $Spec 'convert'
    $convertOn = Test-ConvertOn $Spec
    $policy = [string](Get-Prop $Spec 'non_aipc' 'cloud')
    $share = [int](Get-Prop (Get-Prop $Spec 'progress') 'download_share' 60)
    $example = Get-ExampleResult $Spec
    $o = $Spec.output

    $deviceParam = Get-DeviceParam $Spec
    $hasDevice = ($null -ne $deviceParam) -and (@(Get-Prop $deviceParam 'choices' @()) -contains 'cpu')

    $aipc = Get-Fragment $TemplatesDir ("aipc.$policy.md")
    $aipc = Expand-Tokens $aipc @{ TASK_NAME_ZH = $Spec.task_name_zh; CPU_DEVICE_HINT = $(if ($hasDevice) { $s.cpu_device_hint } else { '' }) }

    $resultReport = if ($o.kind -eq 'file') { Format-Str $s.result_report_file @{ key = $o.result_key } } else { Format-Str $s.result_report_text @{ key = $o.result_key } }

    $presentation = ''
    if ($o.kind -eq 'text' -or (Has-Prop $Spec 'result_presentation')) {
        $presentation = "`n" + $s.result_section_head + "`n`n" + ([string](Get-Prop $Spec 'result_presentation')).Trim() + "`n"
    }

    $dev = New-Object System.Collections.Generic.List[string]
    foreach ($v in @(Get-Prop $Spec 'vendor' @())) {
        $dev.Add('- ' + (Format-Str $s.vendor_line @{ name = $v.name; license = $v.license; commit = $v.commit; repo = $v.repo }))
    }
    foreach ($d in @(Get-Prop $Spec 'deviations' @())) { $dev.Add('- ' + [string]$d) }
    $deviations = ''
    if ($dev.Count -gt 0) {
        $url = [string](Get-Prop (Get-Prop $Spec 'source') 'notebook_url' '')
        $deviations = "`n" + $s.deviations_head + "`n`n" + (Format-Str $s.deviations_intro @{ url = $url }) + "`n`n" + ($dev -join "`n") + "`n"
    }

    $resultFields = if ($o.kind -eq 'file') { Format-Str $s.result_fields_file @{ key = $o.result_key } } else { $s.result_fields_text }
    $extra = @(Get-Prop $Spec 'result_fields' @()) | ForEach-Object { '`{0}`({1})' -f $_.key, $_.desc }
    if (@($extra).Count -gt 0) { $resultFields = $resultFields + $s.sep + (@($extra) -join $s.sep) }

    return @{
        NAME                       = [string]$Spec.name
        AIPC_STEP                  = $aipc
        VENV_SIZE_HINT             = [string](Get-Prop $Spec 'venv_size_hint' $s.venv_size_default)
        DOWNLOAD_STEP_DESC         = $(if ($convertOn) { $s.download_step_desc_convert } else { $s.download_step_desc })
        RUN_USAGE                  = (Get-RunUsage $Spec)
        RUN_STEP_DESC              = [string]$Spec.run_purpose_zh
        RESULT_REPORT              = $resultReport
        INVALID_ARGS_HINT          = $s.invalid_args_hint
        INFER_STEP_NAME            = [string](Get-Prop (Get-Prop $Spec 'progress') 'infer_step_name' 'Run inference')
        DOWNLOAD_PROGRESS_DOC      = $(if ($convertOn) { Format-Str $s.download_progress_doc_convert @{ n = $share } } else { $s.download_progress_doc })
        CONVERT_STAGE_NAME         = $(if ($convertOn) { $s.sep + '`convert-model`' } else { '' })
        FIRST_MODEL_ID             = [string]@($Spec.models)[0].model_id
        SUCCESS_LABEL              = [string]$Spec.status.run_success_label
        EXAMPLE_OUTPUT             = $example.message.Replace('\', '\\')
        EXAMPLE_RESULT             = $example.json
        RESULT_PRESENTATION        = $presentation
        DEVIATIONS                 = $deviations
        DOWNLOAD_TOOL_DESC         = $(if ($convertOn) { Format-Str $s.download_tool_desc_convert @{ dir = $convert.dir_name } } else { $s.download_tool_desc })
        DOWNLOAD_TOOL_STAGES       = $(if ($convertOn) { Format-Str $s.download_tool_stages_convert @{ n = $share } } else { $s.download_tool_stages })
        CONVERT_RESULT_KEY         = $(if ($convertOn) { ', "converted_dir"' } else { '' })
        RUN_PARAMS_DOC             = (Get-RunParamsDoc $Spec $s)
        RUN_RESULT_FIELDS          = $resultFields
        CLOUD_CONSTRAINT           = $(if ($policy -eq 'cloud') { $s.cloud_constraint } else { '' })
    }
}

function Join-SkillMd($Spec, [string]$TemplatesDir) {
    $map = Get-SkillBodyMap $Spec $TemplatesDir
    $body = Read-Utf8 (Join-Path $TemplatesDir 'SKILL.body.md')
    # The fragment carries tokens of its own: expand them first.
    $map['RUNTIME_CONSTRAINTS'] = Expand-Tokens ((Get-Fragment $TemplatesDir 'constraints.generic.md') + "`n") $map
    $text = (Get-Frontmatter $Spec) + "`n" + (Expand-Tokens $body $map)
    $text = $text -replace "`r`n", "`n"
    $text = [regex]::Replace($text, "\n{3,}", "`n`n")
    Assert-NoTokens $text 'SKILL.md'
    return $text.TrimEnd() + "`n"
}

# --- meta.json / info.json ------------------------------------------------------

function Get-MetaJson($Spec, [string]$TemplatesDir) {
    # The store section every shipping skill uses (Chinese, so it lives in strings.zh.json).
    $storeDefault = [string](Get-Strings $TemplatesDir).store_type_default
    $meta = [ordered]@{
        author           = 'Intel'
        description      = '|'
        detail_describe  = [string](Get-Prop $Spec 'detail_describe' $Spec.display_description)
        display_description = [string]$Spec.display_description
        display_name     = [string]$Spec.display_name
        name             = [string]$Spec.name
        scope            = @('main')
        type             = [string](Get-Prop $Spec 'store_type' $storeDefault)
        use_cases        = @(Get-Prop $Spec 'use_cases' @())
        version          = [string]$Spec.version
    }
    return (ConvertTo-PrettyJson $meta) + "`n"
}

function Get-InfoJson($Spec) {
    $models = @()
    foreach ($m in @($Spec.models)) {
        $e = [ordered]@{ model_id = [string]$m.model_id; display_name = [string]$m.display_name; dir_name = [string]$m.dir_name; required_files = @($m.required_files) }
        if (Has-Prop $m 'allow_patterns') { $e['allow_patterns'] = @($m.allow_patterns) }
        if (Has-Prop $m 'link') { $e['link'] = [string]$m.link }
        # Integrity pins understood by the shared model_download.py.
        if (Has-Prop $m 'revision') { $e['revision'] = [string]$m.revision }
        if (Has-Prop $m 'sha256') {
            $pins = [ordered]@{}
            foreach ($prop in $m.sha256.PSObject.Properties) { $pins[$prop.Name] = [string]$prop.Value }
            $e['sha256'] = $pins
        }
        $models += , $e
    }
    $info = [ordered]@{
        venv_name      = [string]$Spec.venv_name
        python_version = [string]$Spec.python_version
        status         = [ordered]@{ run_success_label = [string]$Spec.status.run_success_label; run_result_hint = [string]$Spec.status.run_result_hint }
        models         = $models
    }
    return (ConvertTo-PrettyJson $info) + "`n"
}

# Names used by the disclaimer: models plus every vendored source, so the user
# sees each third-party origin with its licence.
function Get-DisclaimerInfoJson($Spec) {
    $models = @()
    foreach ($m in @($Spec.models)) {
        $e = [ordered]@{ model_id = [string]$m.model_id; display_name = [string]$m.display_name }
        if (Has-Prop $m 'link') { $e['link'] = [string]$m.link }
        $models += , $e
    }
    foreach ($v in @(Get-Prop $Spec 'vendor' @())) {
        $models += , ([ordered]@{ model_id = [string]$v.name; display_name = ('{0} ({1}, source code)' -f $v.name, $v.license); link = [string]$v.repo })
    }
    return ConvertTo-PrettyJson ([ordered]@{ models = $models })
}

function Get-RequirementsText($Spec) {
    # The spec's lines are kept exactly as written (pins, URLs, options); modelscope, which the
    # shared model_download.py needs, is added only when the spec does not list it itself.
    $user = @(@($Spec.requirements) | ForEach-Object { [string]$_ })
    $listsModelscope = $false
    foreach ($r in $user) { if ($r -match '^(?i)modelscope\b') { $listsModelscope = $true } }
    $lines = New-Object System.Collections.Generic.List[string]
    if (-not $listsModelscope) { $lines.Add('modelscope') }
    $seen = @{}
    foreach ($r in $user) {
        if ($seen.ContainsKey($r)) { continue }
        $seen[$r] = $true
        $lines.Add($r)
    }
    return ($lines -join "`n") + "`n"
}
