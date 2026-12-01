# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

param(
    [string]$SkillRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path,

    # Default on: stdout is JSON Lines (tool/status/stage/progress/message, plus
    # error{code,detail} on failure); the last line is the terminal status.
    # Pass -Json:$false for the legacy free-text output.
    [bool]$Json = $true
)

$ErrorActionPreference = 'Stop'
# Chinese messages must survive the trip to the host: Windows PowerShell 5.1 and
# child Python processes otherwise use the ANSI code page (GBK) and garble them.
# Setting the console encoding can throw on a host without a console; ignore that.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$env:PYTHONIOENCODING = 'utf-8'

# Background mode is on by default (no switch) for skills that ship
# progress-status.ps1 next to this script (currently only local-txt2img): every
# status, with its raw progress data (step/steps, step_name, step_elapsed_s), is
# mirrored into the per-skill status file
# (%USERPROFILE%\.openvino\tasks\<skill>\install-env.json); the skill's
# status.ps1 renders it as one line of text progress. Hosts run this script as
# a background task and poll status.ps1. Skills that do not ship
# progress-status.ps1 are unaffected.

# The install is reported as $StepTotal user-visible steps: `step` is the number
# of completed steps. Each step owns a share of the percentage, sized by how long
# it usually takes; step N runs from $StepBounds[N-1] to $StepBounds[N]:
#   Check uv 0-5, Create venv 5-10, Install pip 10-20, Install dependencies 20-95, Install extras 95-100.
# Within a step the percentage advances as a simulated, fast-then-slow share
# (see Invoke-UvStep), so a long step such as installing requirements never
# looks stuck.
$script:StepBounds = @(0, 5, 10, 20, 95, 100)
$script:StepTotal = $script:StepBounds.Count - 1
$script:StepDone = 0
$script:StepName = ''
# Set once this run actually installs anything (uv bootstrap or any uv call);
# a run that installs nothing reports result.already_present = true.
$script:Changed = $false

function Write-Status {
    param(
        [string]$Status,
        [string]$Message,
        [string]$Stage,
        $Progress = $null,
        [string]$Code,
        [string]$Detail,
        $Ui = $null,
        $StepElapsed = $null,
        $Result = $null
    )
    if ($script:ProgressStatusFile) {
        # step_elapsed_s is always written so a later status without it clears it.
        $fields = [ordered]@{
            status = $Status; message = $Message
            step = $script:StepDone; steps = $script:StepTotal; step_name = $script:StepName; step_elapsed_s = $StepElapsed
        }
        if ($Stage) { $fields['stage'] = $Stage }
        if ($Status -ne 'error') { $fields['progress'] = $Progress }
        if ($Result) { $fields['result'] = $Result }
        if ($Status -eq 'error') {
            $fields['error'] = [ordered]@{ code = $Code; detail = $(if ($Detail) { $Detail } else { $Message }) }
        }
        try { Write-ProgressStatus -StatusFile $script:ProgressStatusFile -Fields $fields } catch {}
    }
    if (-not $Json) { return }
    $payload = [ordered]@{ tool = 'install-env'; status = $Status }
    if ($Stage) { $payload['stage'] = $Stage }
    if ($Status -ne 'error') { $payload['progress'] = $Progress }
    $payload['message'] = $Message
    if ($Result) { $payload['result'] = $Result }
    if ($Ui) { $payload['ui'] = $Ui }
    if ($Status -eq 'error') {
        $payload['error'] = [ordered]@{ code = $Code; detail = $(if ($Detail) { $Detail } else { $Message }) }
    }
    Write-Output ($payload | ConvertTo-Json -Compress -Depth 5)
}

# Starts user-visible step $Index (1-based) of $script:StepTotal.
function Enter-InstallStep {
    param([int]$Index, [string]$Name, [string]$Stage, [string]$Message)
    $script:StepDone = $Index - 1
    $script:StepName = $Name
    Write-Status -Status 'running' -Stage $Stage -Progress ([double]$script:StepBounds[$script:StepDone]) -Message $Message
}

# Native tool output goes to the log in JSON mode so stdout stays pure JSON.
function Out-Sink {
    process {
        if ($Json) { if ($script:LogFile) { Add-Content $script:LogFile "[$(Get-Date)] $_" } }
        else { $_ | Out-Host }
    }
}

# Runs uv. In JSON mode it runs uv in the background and emits a heartbeat
# `running` line every few seconds, because uv gives no usable progress when its
# output is redirected. The percentage is simulated: within the current step's
# share it eases from the step start toward (but never past 95% of) the step
# end with elapsed time, so the progress keeps creeping forward; the message
# carries the elapsed time plus uv's latest output line. Sets $LASTEXITCODE
# like a native call.
function Invoke-UvStep {
    param(
        [string[]]$UvArgs,
        [string]$Stage,
        [string]$Message,
        [double]$Tau = 90
    )
    $script:Changed = $true
    $From = [double]$script:StepBounds[$script:StepDone]
    $To = [double]$script:StepBounds[$script:StepDone + 1]
    if (-not $Json) {
        & $UvExe @UvArgs 2>&1 | Out-Sink
        return
    }

    $outFile = Join-Path ([System.IO.Path]::GetTempPath()) "uv-out-$PID-$([guid]::NewGuid().ToString('N')).txt"
    $errFile = Join-Path ([System.IO.Path]::GetTempPath()) "uv-err-$PID-$([guid]::NewGuid().ToString('N')).txt"
    $quoted = $UvArgs | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }
    try {
        $proc = Start-Process -FilePath $UvExe -ArgumentList ($quoted -join ' ') -NoNewWindow -PassThru `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        # Windows PowerShell 5.1 reports ExitCode as $null unless the process
        # handle was opened before the process exited.
        $null = $proc.Handle
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $lastBeat = -100.0
        while (-not $proc.HasExited) {
            Start-Sleep -Milliseconds 500
            $elapsed = $watch.Elapsed.TotalSeconds
            if (($elapsed - $lastBeat) -lt 3) { continue }
            $lastBeat = $elapsed
            $percent = $From + ($To - $From) * 0.95 * (1 - [math]::Exp(-$elapsed / $Tau))
            $text = "$Message (elapsed $([int]$elapsed) s)"
            try {
                $tail = (Get-Content -LiteralPath $errFile -Tail 1 -ErrorAction Stop) -join ''
                $tail = ($tail -replace '\[[0-9;?]*[A-Za-z]', '').Trim()
                if ($tail) {
                    if ($tail.Length -gt 80) { $tail = $tail.Substring(0, 80) + '...' }
                    $text += ": $tail"
                }
            } catch {}
            Write-Status -Status 'running' -Stage $Stage -Progress ([math]::Round($percent, 1)) -Message $text -StepElapsed ([int]$elapsed)
        }
        $proc.WaitForExit()
        $code = $proc.ExitCode
        foreach ($f in @($outFile, $errFile)) {
            if (Test-Path -LiteralPath $f) {
                Get-Content -LiteralPath $f -ErrorAction SilentlyContinue | ForEach-Object { Add-Content $script:LogFile "[$(Get-Date)] $_" }
            }
        }
        $global:LASTEXITCODE = $code
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

if ($Json) {
    # Shadow Write-Host: plain text goes to the log; "ERROR:" lines become the
    # terminal error status (every failure path prints one right before exit 1).
    function Write-Host {
        param([Parameter(Position = 0, ValueFromRemainingArguments = $true)]$Object)
        $text = ($Object -join ' ').Trim()
        if (-not $text) { return }
        if ($script:LogFile) { Add-Content $script:LogFile "[$(Get-Date)] $text" }
        if ($text -match '^ERROR:\s*(.*)$') {
            Write-Status -Status 'error' -Code 'ENV_INSTALL_FAILED' -Message "Environment install failed: $($Matches[1])" -Detail $text
        }
    }
}

# --- Status file (background mode) ---
$script:ProgressStatusFile = $null
$ProgressScript = Join-Path $PSScriptRoot 'progress-status.ps1'
if (Test-Path $ProgressScript) {
    . $ProgressScript
    $SkillName = Split-Path $SkillRoot -Leaf
    $MetaJson = Join-Path $SkillRoot 'meta.json'
    if (Test-Path $MetaJson) {
        try { $n = (Get-Content $MetaJson -Raw -Encoding UTF8 | ConvertFrom-Json).name; if ($n) { $SkillName = $n } } catch {}
    }
    $statusFile = Get-ProgressStatusFile -SkillName $SkillName -Tool 'install-env'
    Remove-Item -LiteralPath $statusFile -Force -ErrorAction SilentlyContinue
    Write-ProgressStatus -StatusFile $statusFile -Fields ([ordered]@{
        tool = 'install-env'; status = 'running'; stage = 'start'; progress = 0
        step = 0; steps = $script:StepTotal; step_name = 'Prepare'
        message = 'Task started'; pid = $PID; started_at = (Get-Date).ToString('o')
    })
    $script:ProgressStatusFile = $statusFile
}
# Announce the start right away (progress 0), before the slower setup below
# (info.json, environment cleanup, logging), so the host's first status query
# already finds a status file and shows a 0% bar instead of waiting for it.
$script:StepName = 'Prepare'
Write-Status -Status 'running' -Stage 'start' -Progress 0 -Message 'Task started'


$SharedUvDir = Join-Path $env:USERPROFILE '.local\bin'
$UvExe = Join-Path $SharedUvDir 'uv.exe'
$LegacyUvExe = Join-Path $SkillRoot 'bin\uv.exe'
$EnvJson = Join-Path $SkillRoot 'info.json'
#$MirrorIndex = 'https://mirrors.cloud.tencent.com/pypi/simple/'
#$MirrorIndex = 'https://pypi.tuna.tsinghua.edu.cn/simple/'
#$MirrorIndex = 'https://mirrors.aliyun.com/pypi/simple/'
$MirrorIndex = 'https://mirrors.huaweicloud.com/repository/pypi/simple/'

if (-not (Test-Path $EnvJson)) {
    Write-Host "ERROR: info.json not found at `"$EnvJson`"."
    exit 1
}

$config = Get-Content $EnvJson -Raw -Encoding UTF8 | ConvertFrom-Json
$VenvName = $config.venv_name
# venv_name becomes a directory under ~\.openvino\venv that `uv venv --clear`
# empties, so it must be a plain directory name (no separators, no "..", no
# drive/rooted path). Every shipped info.json already satisfies this.
if ($VenvName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' -or $VenvName.Contains('..')) {
    Write-Host "ERROR: Invalid venv_name in info.json: `"$VenvName`" (must be a plain directory name)."
    exit 1
}
$PythonVersion = if ($config.python_version) { $config.python_version } else { '3.11' }

$VenvDir = Join-Path $env:USERPROFILE ".openvino\venv\$VenvName"
$VenvPy = Join-Path $VenvDir 'Scripts\python.exe'

# Restricted hosts can reject uv's normal %LOCALAPPDATA% cache cleanup. Keep
# the cache in the OS-managed temporary directory for every skill instead.
$env:UV_CACHE_DIR = Join-Path ([System.IO.Path]::GetTempPath()) 'openvino-uv-cache'

# --- Logging ---
$LogDir = Join-Path $env:USERPROFILE '.openvino\log'
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$LogTimestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$LogFile = Join-Path $LogDir "install-env-$LogTimestamp.log"
Add-Content $LogFile "[$(Get-Date)] Log initialized for $SkillRoot."

function Write-Log($msg) { Add-Content $LogFile "[$(Get-Date)] $msg" }

# --- First-run fix: drop case-duplicate environment variables -----------------
# Some hosts (e.g. the WorkBuddy sandbox) inject BOTH "HTTP_PROXY" and
# "http_proxy" into child processes. Windows lookup itself is case-insensitive,
# but Windows PowerShell 5.1's Start-Process builds a case-sensitive dictionary
# from the raw environment block and aborts with "Item has already been added"
# before the child even starts (Invoke-UvStep's Start-Process call is the known
# victim). The Env: provider cannot enumerate a duplicated block either, which
# is exactly what we exploit as the probe: while Get-ChildItem Env: throws,
# remove one occurrence of each known case-duplicated variable and re-probe.
# SetEnvironmentVariable($null) removes exactly one case-insensitive match per
# call, so hosts that inject a single spelling are left untouched.
function Remove-CaseDuplicateEnvironmentVariables {
    try { $null = Get-ChildItem Env: -ErrorAction Stop; return } catch { }
    Write-Log 'Case-duplicate environment variables detected (e.g. HTTP_PROXY + http_proxy); cleaning.'
    foreach ($name in @('http_proxy', 'https_proxy', 'all_proxy', 'no_proxy', 'ftp_proxy')) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
        Write-Log "Removed one case-insensitive occurrence of '$name' from the process environment."
        try { $null = Get-ChildItem Env: -ErrorAction Stop; return } catch { }
    }
    Write-Log 'WARNING: case-duplicate environment variables remain after cleanup; Start-Process may fail.'
}
Remove-CaseDuplicateEnvironmentVariables

try {

function Get-WheelPackageInfo {
    param(
        [System.IO.FileInfo]$WheelFile
    )

    $wheelBaseName = [System.IO.Path]::GetFileNameWithoutExtension($WheelFile.Name)
    $wheelParts = $wheelBaseName -split '-'
    if ($wheelParts.Length -lt 2) {
        return $null
    }

    [PSCustomObject]@{
        PackageName = ($wheelParts[0] -replace '[-_.]+', '-').ToLowerInvariant()
        Version     = $wheelParts[1]
    }
}

function Invoke-PythonScript {
    param(
        [string]$PythonExe,
        [string]$Script,
        [string[]]$Arguments = @(),
        [switch]$SuppressStderr
    )

    $tempScript = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), ([System.IO.Path]::GetRandomFileName() + '.py'))
    try {
        Set-Content -Path $tempScript -Value $Script -Encoding ascii
        if ($SuppressStderr) {
            return & $PythonExe $tempScript @Arguments 2>$null
        }

        return & $PythonExe $tempScript @Arguments
    } finally {
        Remove-Item $tempScript -Force -ErrorAction SilentlyContinue
    }
}

function Get-InstalledPackageVersion {
    param(
        [string]$PythonExe,
        [string]$PackageName
    )

    $script = @'
import importlib.metadata
import re
import sys

def normalize(name):
    return re.sub(r"[-_.]+", "-", name).lower()

target = normalize(sys.argv[1])
for distribution in importlib.metadata.distributions():
    name = distribution.metadata.get("Name")
    if name and normalize(name) == target:
        print(distribution.version)
        sys.exit(0)

sys.exit(1)
'@

    $installedVersion = Invoke-PythonScript -PythonExe $PythonExe -Script $script -Arguments @($PackageName) -SuppressStderr
    if ($LASTEXITCODE -ne 0 -or -not $installedVersion) {
        return $null
    }

    return ($installedVersion | Select-Object -First 1).Trim()
}

function Test-InstalledVersionOlderThanWheel {
    param(
        [string]$PythonExe,
        [string]$InstalledVersion,
        [string]$WheelVersion
    )

    $script = @'
import re
import sys

installed, wheel = sys.argv[1], sys.argv[2]

def split_version(value):
    parts = []
    for part in re.split(r"([0-9]+)", value.lower()):
        if not part:
            continue
        parts.append(int(part) if part.isdigit() else part)
    return parts

version_class = None
try:
    from packaging.version import Version
    version_class = Version
except Exception:
    try:
        from pip._vendor.packaging.version import Version
        version_class = Version
    except Exception:
        version_class = None

if version_class is not None:
    try:
        sys.exit(0 if version_class(installed) < version_class(wheel) else 1)
    except Exception:
        pass

sys.exit(0 if split_version(installed) < split_version(wheel) else 1)
'@

    Invoke-PythonScript -PythonExe $PythonExe -Script $script -Arguments @($InstalledVersion, $WheelVersion) | Out-Null
    return $LASTEXITCODE -eq 0
}

# --- uv bootstrap helpers ---
# uv is never fetched from a third-party file host. Each helper installs uv
# through an official channel and returns the path of the uv.exe it produced,
# or $null when that channel is unavailable. None of them put the new uv.exe on
# this process's PATH, so every helper resolves the file by path itself.

function Resolve-WingetUv {
    # winget's portable installer publishes a symlink under ...\WinGet\Links.
    # Prefer the real file under ...\WinGet\Packages so the shared copy made by
    # the caller is a plain file: restricted hosts such as WorkBuddy reject
    # symlinks.
    if (-not $env:LOCALAPPDATA) { return $null }
    foreach ($relative in @('Microsoft\WinGet\Packages', 'Microsoft\WinGet\Links')) {
        $root = Join-Path $env:LOCALAPPDATA $relative
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $hit = Get-ChildItem -LiteralPath $root -Filter 'uv.exe' -Recurse -File -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

function Install-UvWithPip {
    # `pip install --user` keeps the host's system site-packages untouched and
    # works without administrator rights. mirror first, PyPI second --
    # same order as every other pip install in this script.
    $python = (Get-Command python.exe -ErrorAction SilentlyContinue).Source
    if ($python) {
        $runner = $python
        $prefix = @('-m', 'pip')
    } else {
        $runner = (Get-Command pip.exe -ErrorAction SilentlyContinue).Source
        if (-not $runner) { $runner = (Get-Command pip3.exe -ErrorAction SilentlyContinue).Source }
        if (-not $runner) { return $null }
        $prefix = @()
    }

    Write-Host '  Installing uv with pip...'
    Write-Log "Installing uv via pip: $runner"

    # pip refuses `--user` outright inside a virtual environment ("User
    # site-packages are not visible in this virtualenv"), and the python on a
    # host's PATH very often IS a venv. Pick the flag accordingly, and still
    # retry without it when pip.exe was found without a python to interrogate.
    $flagSets = New-Object System.Collections.ArrayList
    $inVirtualEnv = $false
    if ($python) {
        & $python -c "import sys; sys.exit(0 if sys.prefix != sys.base_prefix else 1)" | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $inVirtualEnv = $true
            Write-Log 'pip belongs to a virtual environment; installing without --user.'
        }
    }
    if (-not $inVirtualEnv) { [void]$flagSets.Add(@('--user')) }
    [void]$flagSets.Add(@())

    $installed = $false
    foreach ($index in @($MirrorIndex, '')) {
        foreach ($flags in $flagSets) {
            $pipArguments = $prefix + @('install') + $flags + @('--disable-pip-version-check', 'uv')
            if ($index) { $pipArguments += @('--index-url', $index) }
            # Out-Host keeps the tool's progress visible without letting it
            # become part of this function's return value: a PowerShell
            # function returns everything written to the output stream.
            & $runner @pipArguments | Out-Sink
            if ($LASTEXITCODE -eq 0) { $installed = $true; break }
        }
        if ($installed) { break }
    }
    if (-not $installed) {
        Write-Log 'pip could not install uv.'
        return $null
    }

    # The scripts directory pip installed into is not on PATH; ask Python for
    # both the per-user and the current-environment locations.
    $scriptDirs = @()
    if ($python) {
        foreach ($scheme in @('nt_user', '')) {
            $expression = if ($scheme) {
                "import sysconfig; print(sysconfig.get_path('scripts', scheme='$scheme'))"
            } else {
                "import sysconfig; print(sysconfig.get_path('scripts'))"
            }
            $reported = & $python -c $expression
            if ($LASTEXITCODE -eq 0 -and $reported) { $scriptDirs += ($reported | Select-Object -First 1).Trim() }
        }
    } elseif ($runner) {
        $scriptDirs += (Split-Path $runner -Parent)
    }
    if ($env:APPDATA) {
        $scriptDirs += (Get-ChildItem -LiteralPath (Join-Path $env:APPDATA 'Python') -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Join-Path $_.FullName 'Scripts' })
    }
    foreach ($dir in $scriptDirs) {
        if (-not $dir) { continue }
        $candidate = Join-Path $dir 'uv.exe'
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }

    Write-Log 'pip reported success but uv.exe was not found in any scripts directory.'
    return $null
}

function Install-UvWithWinget {
    $winget = (Get-Command winget.exe -ErrorAction SilentlyContinue).Source
    if (-not $winget) { return $null }

    Write-Host '  Installing uv with winget...'
    Write-Log 'Installing uv via winget (astral-sh.uv).'
    # The agreement flags are required for an unattended run; without them
    # winget waits for interactive confirmation and the skill appears to hang.
    & $winget install --id=astral-sh.uv -e --silent `
        --accept-source-agreements --accept-package-agreements | Out-Sink
    Write-Log "winget exit code: $LASTEXITCODE"
    return (Resolve-WingetUv)
}

function Install-UvFromArchive {
    # Last resort: the pinned release archive published by Astral itself.
    $url = 'https://releases.astral.sh/github/uv/releases/download/0.12.14/uv-x86_64-pc-windows-msvc.zip'
    $expectedHash = '02cecb254f37f3396da625680796d3990164a590fb5611d46f719ad83e7b9a89'
    Write-Host '  Downloading the uv release archive...'
    Write-Log "Downloading uv archive from $url"

    $archive = Join-Path ([System.IO.Path]::GetTempPath()) "uv-archive-$PID.zip"
    $extractDir = Join-Path ([System.IO.Path]::GetTempPath()) "uv-archive-$PID"
    Remove-Item -LiteralPath $archive, $extractDir -Recurse -Force -ErrorAction SilentlyContinue

    $curlExe = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
    if ($curlExe) {
        & $curlExe -fL --ssl-no-revoke -o $archive $url | Out-Sink
    }
    if (-not (Test-Path -LiteralPath $archive)) {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $archive
        } catch {
            Write-Log "uv archive download failed: $($_.Exception.Message)"
        }
    }
    if (-not (Test-Path -LiteralPath $archive)) { return $null }

    $actualHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        Write-Log "uv archive SHA-256 mismatch: expected $expectedHash, got $actualHash"
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        return $null
    }

    try {
        Expand-Archive -LiteralPath $archive -DestinationPath $extractDir -Force
    } catch {
        Write-Log "uv archive could not be extracted: $($_.Exception.Message)"
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        return $null
    }
    Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue

    $hit = Get-ChildItem -LiteralPath $extractDir -Filter 'uv.exe' -Recurse -File -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($hit) { return $hit.FullName }

    Write-Log 'uv.exe was not present in the release archive.'
    return $null
}

# --- Step 1: Ensure UV ---
# One shared private copy lives at %USERPROFILE%\.local\bin\uv.exe. Sources are
# tried in order and the first usable one wins:
#   1. an existing shared copy
#   2. a uv.exe bundled with an older skill package (bin\uv.exe)
#   3. a uv.exe already on PATH
#   4. pip install --user uv
#   5. winget install --id=astral-sh.uv -e
#   6. the pinned release archive at https://releases.astral.sh
# Whatever a step produces is copied into the shared location as a plain file.
Write-Host '[1/4] Checking UV installation...'
Enter-InstallStep -Index 1 -Name 'Check uv' -Stage 'uv' -Message 'Checking uv'

# pip, winget, and uv itself all write normal progress to
# stderr. Under $ErrorActionPreference = 'Stop' that becomes a terminating
# NativeCommandError whenever the caller captures this script through a `2>&1 |`
# pipeline (run.ps1's test harness, and hosts that capture run.ps1's combined
# output, do exactly this), which would abort the install mid-way and leave a
# broken venv. Every step from here on checks its result explicitly, so switch
# to 'Continue' and restore the previous preference after the uv section.
$PrevErrorActionPreference = $ErrorActionPreference
$ErrorActionPreference = 'Continue'

if (-not (Test-Path $UvExe)) {
    $script:Changed = $true
    if (-not (Test-Path $SharedUvDir)) {
        New-Item -ItemType Directory -Path $SharedUvDir -Force | Out-Null
    }

    $uvSource = $null
    if (Test-Path $LegacyUvExe) {
        Write-Host "  Migrating uv.exe from `"$LegacyUvExe`" to `"$UvExe`"..."
        $uvSource = $LegacyUvExe
    } else {
        $uvSource = (Get-Command uv.exe -ErrorAction SilentlyContinue).Source
        if ($uvSource) {
            Write-Host "  Found uv.exe on PATH at `"$uvSource`". Copying to `"$UvExe`"..."
        }
    }

    foreach ($method in @('pip', 'winget', 'archive')) {
        if ($uvSource -or (Test-Path $UvExe)) { break }
        switch ($method) {
            'pip'       { $uvSource = Install-UvWithPip }
            'winget'    { $uvSource = Install-UvWithWinget }
            'archive'   { $uvSource = Install-UvFromArchive }
        }
    }

    if (-not (Test-Path $UvExe)) {
        if (-not $uvSource) {
            Write-Host 'ERROR: Failed to install uv.exe, please check your network connection and try again.'
            Write-Log 'Every uv bootstrap channel failed.'
            $ErrorActionPreference = $PrevErrorActionPreference
            exit 1
        }

        # Copy through a private temporary file, then rename it into the shared
        # location. Two skills can be launched at once on a fresh host; no
        # caller may ever observe a partially copied uv.exe.
        $UvTemp = Join-Path $SharedUvDir "uv.exe.partial-$PID"
        try {
            Copy-Item -LiteralPath $uvSource -Destination $UvTemp -Force
            if (-not (Test-Path -LiteralPath $UvTemp)) {
                Write-Host 'ERROR: Failed to install uv.exe, please check your network connection and try again.'
                Write-Log "Could not copy uv.exe from $uvSource."
                $ErrorActionPreference = $PrevErrorActionPreference
                exit 1
            }
            Move-Item -LiteralPath $UvTemp -Destination $UvExe -Force
        } finally {
            Remove-Item -LiteralPath $UvTemp -Force -ErrorAction SilentlyContinue
        }
    }
}
Write-Host "  UV is available: $UvExe"

# --- Step 2: Create Python venv ---
Write-Host "[2/4] Ensuring Python venv at $VenvDir ..."
Enter-InstallStep -Index 2 -Name 'Create venv' -Stage 'venv' -Message 'Preparing the Python virtual environment'
if (-not (Test-Path $VenvPy)) {
    Write-Host "  Creating Python $PythonVersion virtual environment..."
    # --seed installs pip/setuptools/wheel into the venv. Required because
    # setup_extra.py installs MeloTTS via `python -m pip install` (uv venv
    # creates a pip-less environment by default, which fails with
    # "No module named pip").
    # --clear replaces any pre-existing directory. Without it, a venv creation
    # that was interrupted mid-way (leaving a dir with only .gitignore /
    # CACHEDIR.TAG and no python.exe) makes every later run fail with
    # "A directory already exists" - uv refuses to overwrite by default. The
    # outer `if (-not (Test-Path $VenvPy))` guard means we only get here when
    # the venv is missing or incomplete, so clearing is always safe.
    Invoke-UvStep -UvArgs @('venv', '--clear', '--seed', '--python', $PythonVersion, $VenvDir) -Stage 'venv' -Message 'Creating the Python virtual environment'
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'ERROR: Failed to create Python virtual environment.'
        exit 1
    }
}

# Self-heal: ensure pip is present in the venv even when we DID NOT just create
# it. The --seed flag above only runs on the create branch, so a venv built by
# an OLDER install-env.ps1 (before --seed was added) is reused as-is and stays
# pip-less. setup_extra.py then fails every `python -m pip install` with
# "No module named pip" and MeloTTS/TTS silently never installs. Probe pip on
# every run and seed it on demand so pre-existing pip-less venvs recover without
# a full rebuild. Cheap when pip is already there (one --version call).
Enter-InstallStep -Index 3 -Name 'Install pip' -Stage 'venv' -Message 'Checking pip'
& $VenvPy -m pip --version > $null 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host '  pip missing from venv (older uv venv had no --seed); installing pip...'
    Write-Log 'pip missing from venv; seeding pip via uv pip install.'
    Invoke-UvStep -UvArgs @('pip', 'install', '--python', $VenvPy, 'pip', '--index-url', $MirrorIndex) -Stage 'venv' -Message 'Installing pip'
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  Mirror($MirrorIndex) failed, retrying pip install from official PyPI..."
        Invoke-UvStep -UvArgs @('pip', 'install', '--python', $VenvPy, 'pip') -Stage 'venv' -Message 'Installing pip from the official index'
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'ERROR: Failed to install pip into the venv.'
        Write-Log 'ERROR: Failed to seed pip into the venv.'
        exit 1
    }
}
Write-Host "  Python venv is ready."

# --- Step 3: Install requirements.txt ---
Write-Host '[3/4] Installing requirements...'
Enter-InstallStep -Index 4 -Name 'Install dependencies' -Stage 'requirements' -Message 'Installing dependencies (the first install can take several minutes)'
$RequirementsFile = Join-Path $SkillRoot 'requirements.txt'
$WheelsDir = Join-Path $SkillRoot 'wheels'
Write-Log "Installing requirements from $RequirementsFile with wheels from $WheelsDir"

if (Test-Path $RequirementsFile) {
    $RequirementsShaFile = Join-Path $VenvDir 'requirements.sha'
    $RequirementsHash = (Get-FileHash -Path $RequirementsFile -Algorithm SHA256).Hash
    $ExistingRequirementsHash = if (Test-Path $RequirementsShaFile) { (Get-Content $RequirementsShaFile -Raw).Trim() } else { '' }

    if ($ExistingRequirementsHash -eq $RequirementsHash) {
        Write-Host '  requirements.txt unchanged. Skipping install.'
        Write-Log 'requirements.txt unchanged. Skipping install.'
    } else {
        $basePipArgs = @('pip', 'install', '--python', $VenvPy, '-r', $RequirementsFile)
        if (Test-Path $WheelsDir) {
            $basePipArgs += '--find-links'
            $basePipArgs += $WheelsDir
        }

        Write-Host "  Installing from requirements.txt (Mirror($MirrorIndex))..."
        Write-Log "Installing from requirements.txt with args: $($basePipArgs -join ' ') --index-url $MirrorIndex"
        Invoke-UvStep -UvArgs ($basePipArgs + @('--index-url', $MirrorIndex)) -Stage 'requirements' -Tau 150 -Message 'Installing dependencies'
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  Mirror($MirrorIndex) failed, retrying from official PyPI..."
            Write-Log "  Mirror($MirrorIndex) failed, retrying from official PyPI..."
            Invoke-UvStep -UvArgs $basePipArgs -Stage 'requirements' -Tau 150 -Message 'Installing dependencies from the official index'
            if ($LASTEXITCODE -ne 0) {
                Write-Host 'ERROR: Failed to install requirements.'
                Write-Log 'ERROR: Failed to install requirements.'
                exit 1
            }
        }

        Set-Content -Path $RequirementsShaFile -Value $RequirementsHash -Encoding ascii
    }
} else {
    Write-Host '  No requirements.txt found. Skipping.'
}
Write-Log "Finished installing requirements."

# --- Step 4: Install extra .whl files ---
Write-Host '[4/4] Installing extra wheel files...'
Enter-InstallStep -Index 5 -Name 'Install extras' -Stage 'wheels' -Message 'Installing extras'
$WheelUrlsFile = Join-Path $SkillRoot 'wheel-urls.txt'
if (Test-Path $WheelUrlsFile) {
    $curlExe = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
    if (-not $curlExe) {
        Write-Host 'ERROR: curl.exe is required to download the special wheel.'
        exit 1
    }

    if (-not (Test-Path $WheelsDir)) {
        New-Item -ItemType Directory -Path $WheelsDir -Force | Out-Null
    }

    foreach ($wheelUrlLine in Get-Content -LiteralPath $WheelUrlsFile) {
        $wheelEntry = $wheelUrlLine.Trim()
        if (-not $wheelEntry -or $wheelEntry.StartsWith('#')) { continue }

        $wheelFields = $wheelEntry -split '\s+', 2
        if ($wheelFields.Count -ne 2 -or $wheelFields[1] -notmatch '^sha256:[A-Fa-f0-9]{64}$') {
            Write-Host "ERROR: Invalid wheel entry in $WheelUrlsFile`: $wheelEntry"
            Write-Log "ERROR: Invalid wheel entry: $wheelEntry"
            exit 1
        }
        $wheelUrl = $wheelFields[0]
        $expectedWheelHash = $wheelFields[1].Substring('sha256:'.Length)

        try {
            $wheelUri = [System.Uri]$wheelUrl
            if ($wheelUri.Scheme -notin @('https')) { throw 'Only HTTPS wheel URLs are supported.' }
            $wheelName = [System.Uri]::UnescapeDataString([System.IO.Path]::GetFileName($wheelUri.AbsolutePath))
            if (-not $wheelName.EndsWith('.whl', [System.StringComparison]::OrdinalIgnoreCase)) {
                throw 'The URL does not point to a .whl file.'
            }
        } catch {
            Write-Host "ERROR: Invalid wheel URL in $WheelUrlsFile`: $wheelUrl"
            Write-Log "ERROR: Invalid wheel URL: $wheelUrl ($($_.Exception.Message))"
            exit 1
        }

        $wheelPath = Join-Path $WheelsDir $wheelName
        if (-not (Test-Path $wheelPath)) {
            $partialPath = "$wheelPath.partial-$PID"
            Write-Host "  Downloading $wheelName with curl..."
            Write-Log "Downloading managed wheel with curl GET: $wheelUrl"
            try {
                & $curlExe -fL --ssl-no-revoke --retry 3 --retry-delay 1 -o $partialPath $wheelUrl 2>&1 | Out-Sink
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path $partialPath) -or (Get-Item $partialPath).Length -eq 0) {
                    Write-Host "ERROR: Failed to download $wheelName."
                    Write-Log "ERROR: curl failed to download $wheelUrl (exit=$LASTEXITCODE)."
                    exit 1
                }
                Move-Item -LiteralPath $partialPath -Destination $wheelPath -Force
            } finally {
                Remove-Item -LiteralPath $partialPath -Force -ErrorAction SilentlyContinue
            }
        }

        $managedWheel = Get-Item -LiteralPath $wheelPath
        $wheelInfo = Get-WheelPackageInfo -WheelFile $managedWheel
        if (-not $wheelInfo) {
            Write-Host "ERROR: Unable to parse package info from $wheelName."
            exit 1
        }

        $wheelHash = (Get-FileHash -LiteralPath $wheelPath -Algorithm SHA256).Hash
        if (-not $wheelHash.Equals($expectedWheelHash, [System.StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $wheelPath -Force -ErrorAction SilentlyContinue
            Write-Host "ERROR: SHA-256 mismatch for $wheelName."
            Write-Log "ERROR: SHA-256 mismatch for ${wheelName}: expected $expectedWheelHash, got $wheelHash."
            exit 1
        }
        $wheelShaFile = Join-Path $VenvDir "managed-wheel-$($wheelInfo.PackageName).sha"
        $installedVersion = Get-InstalledPackageVersion -PythonExe $VenvPy -PackageName $wheelInfo.PackageName
        $installedWheelHash = if (Test-Path $wheelShaFile) { (Get-Content $wheelShaFile -Raw).Trim() } else { '' }
        if ($installedVersion -and $installedWheelHash -eq $wheelHash) {
            Write-Host "  $($wheelInfo.PackageName) managed wheel is already installed. Skipping."
            continue
        }

        # The special build has the same version as the public package. A local
        # path plus --reinstall-package replaces the public build
        $managedPipArgs = @(
            'pip', 'install', '--python', $VenvPy, $wheelPath,
            '--reinstall-package', $wheelInfo.PackageName,
            '--find-links', $WheelsDir
        )
        Write-Host "  Installing managed wheel $wheelName..."
        Invoke-UvStep -UvArgs ($managedPipArgs + @('--index-url', $MirrorIndex)) -Stage 'wheels' -Tau 60 -Message "Installing $wheelName"
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  Mirror($MirrorIndex) failed for $wheelName, retrying from official PyPI..."
            Invoke-UvStep -UvArgs $managedPipArgs -Stage 'wheels' -Tau 60 -Message "Installing $wheelName from the official index"
            if ($LASTEXITCODE -ne 0) {
                Write-Host "ERROR: Failed to install $wheelName."
                exit 1
            }
        }
        Set-Content -Path $wheelShaFile -Value $wheelHash -Encoding ascii
    }
}

if (Test-Path $WheelsDir) {
    $whlFiles = Get-ChildItem (Join-Path $WheelsDir '*.whl') -ErrorAction SilentlyContinue
    if ($whlFiles) {
        foreach ($whl in $whlFiles) {
            $wheelInfo = Get-WheelPackageInfo -WheelFile $whl
            $shouldInstallWheel = $true

            if ($wheelInfo) {
                $installedVersion = Get-InstalledPackageVersion -PythonExe $VenvPy -PackageName $wheelInfo.PackageName
                if (-not $installedVersion) {
                    Write-Host "  $($wheelInfo.PackageName) is not installed. Installing $($whl.Name)..."
                } elseif (Test-InstalledVersionOlderThanWheel -PythonExe $VenvPy -InstalledVersion $installedVersion -WheelVersion $wheelInfo.Version) {
                    Write-Host "  $($wheelInfo.PackageName) $installedVersion is older than wheel $($wheelInfo.Version). Installing $($whl.Name)..."
                } else {
                    Write-Host "  $($wheelInfo.PackageName) $installedVersion is already newer than or equal to wheel $($wheelInfo.Version). Skipping."
                    $shouldInstallWheel = $false
                }
            } else {
                Write-Host "  Unable to parse package info from $($whl.Name). Installing."
            }

            if (-not $shouldInstallWheel) {
                continue
            }

            Write-Host "  Installing $($whl.Name) (Mirror($MirrorIndex) for deps)..."
            Invoke-UvStep -UvArgs @('pip', 'install', '--python', $VenvPy, $whl.FullName, '--index-url', $MirrorIndex, '--find-links', $WheelsDir) -Stage 'wheels' -Tau 60 -Message "Installing $($whl.Name)"
            if ($LASTEXITCODE -ne 0) {
                Write-Host "  Mirror($MirrorIndex) failed for $($whl.Name), retrying from official PyPI..."
                Invoke-UvStep -UvArgs @('pip', 'install', '--python', $VenvPy, $whl.FullName, '--find-links', $WheelsDir) -Stage 'wheels' -Tau 60 -Message "Installing $($whl.Name) from the official index"
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "ERROR: Failed to install $($whl.Name)."
                    exit 1
                }
            }
        }
    } else {
        Write-Host '  No wheel files found. Skipping.'
    }
} else {
    Write-Host '  No wheels directory found. Skipping.'
}

# Restore the caller's error handling now that the uv (stderr-noisy) steps are done.
$ErrorActionPreference = $PrevErrorActionPreference

Write-Host ''
Write-Host 'Environment setup complete.'
$script:StepDone = $script:StepTotal
$script:StepName = 'Done'
Write-Status -Status 'success' -Progress 100 -Message 'Runtime environment is ready' -Result ([ordered]@{ already_present = (-not $script:Changed) })
exit 0

} catch {
    Write-Log "Unexpected failure: $($_ | Out-String)"
    Write-Status -Status 'error' -Code 'ENV_INSTALL_FAILED' -Message "Environment install failed: $($_.Exception.Message)" -Detail ($_ | Out-String)
    exit 1
} finally {
    if ($script:ProgressStatusFile) {
        # Every success path writes `success` before exiting, so a status that
        # is still `running` here means an exit path that printed no ERROR line.
        try {
            $last = Get-Content -LiteralPath $script:ProgressStatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($last.status -eq 'running') {
                Write-ProgressStatus -StatusFile $script:ProgressStatusFile -Fields ([ordered]@{
                    status = 'error'; message = 'Environment install failed; see the log'
                    error = [ordered]@{ code = 'ENV_INSTALL_FAILED'; detail = $LogFile }
                })
            }
        } catch {}
    }
}
