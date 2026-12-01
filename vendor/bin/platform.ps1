$ErrorActionPreference = 'Stop'

# Prints one line of JSON describing the host: {"os":..,"cpu":..,"is_aipc":..}
#   os      windows | mac | linux
#   cpu     CPU vendor only: intel | amd | apple | qualcomm | <first word of model, lowercase> | unknown
#   is_aipc true for a qualifying Intel CPU or a Windows host with an Intel Arc GPU
# Exit codes: 0 ok, 1 CPU query failed, 2 bad arguments.
# Must stay compatible with Windows PowerShell 5.1 as well as pwsh.

Push-Location $PSScriptRoot
try {
    $usage = 'Usage: platform.ps1 [--test <cpu-model-name>] [--test-gpu <gpu-name>] [--test-os <windows|mac|linux>]'

    $testName = $null
    $testGpuNames = @()
    $testOs = $null
    $i = 0
    while ($i -lt $args.Count) {
        $flag = [string]$args[$i]
        $hasValue = ($i + 1) -lt $args.Count
        if ($flag -ceq '--test' -and $hasValue -and $null -eq $testName) {
            $testName = ([string]$args[$i + 1]).Trim()
        }
        elseif ($flag -ceq '--test-gpu' -and $hasValue -and
                $testGpuNames -notcontains ([string]$args[$i + 1]).Trim()) {
            $testGpuNames += ([string]$args[$i + 1]).Trim()
        }
        elseif ($flag -ceq '--test-os' -and $hasValue -and $null -eq $testOs -and
                @('windows', 'mac', 'linux') -ccontains [string]$args[$i + 1]) {
            $testOs = [string]$args[$i + 1]
        }
        else {
            [Console]::Error.WriteLine($usage)
            exit 2
        }
        $i += 2
    }

    function Get-HostOs {
        # $IsMacOS / $IsLinux do not exist in Windows PowerShell 5.1 (always Windows there).
        if ($IsMacOS) { return 'mac' }
        if ($IsLinux) { return 'linux' }
        return 'windows'
    }

    function Get-CpuModelName([string]$HostOs) {
        switch ($HostOs) {
            'mac' {
                $name = & sysctl -n machdep.cpu.brand_string
                if ($LASTEXITCODE -ne 0) { throw 'sysctl failed' }
                return ([string]($name | Select-Object -First 1)).Trim()
            }
            'linux' {
                $line = Get-Content -LiteralPath '/proc/cpuinfo' |
                    Where-Object { $_ -match '^model name\s*:' } |
                    Select-Object -First 1
                if (-not $line) { return '' }
                return (([string]$line -split ':', 2)[1]).Trim()
            }
            default {
                $name = Get-CimInstance -Query 'SELECT Name FROM Win32_Processor' |
                    ForEach-Object { ([string]$_.Name).Trim() } |
                    Where-Object { $_ } |
                    Select-Object -First 1
                return [string]$name
            }
        }
    }

    function Get-CpuVendor([string]$ModelName) {
        if (-not $ModelName) { return 'unknown' }
        # Also covers engineering samples such as "Genuine Intel(R) 0000".
        if ($ModelName -match '^(Genuine\s*)?Intel') { return 'intel' }
        if ($ModelName -match '^AMD') { return 'amd' }
        if ($ModelName -match '^Apple') { return 'apple' }
        if ($ModelName -match 'Qualcomm|Snapdragon') { return 'qualcomm' }
        if ($ModelName -match '^([A-Za-z0-9]+)') { return $Matches[1].ToLowerInvariant() }
        return 'unknown'
    }

    function Get-GpuNames([string]$HostOs) {
        if ($HostOs -ne 'windows') { return @() }
        return @(Get-CimInstance -Query 'SELECT Name FROM Win32_VideoController' |
            ForEach-Object { ([string]$_.Name).Trim() } |
            Where-Object { $_ })
    }

    function Test-IntelArcGpu([string]$HostOs, [string[]]$GpuNames) {
        if ($HostOs -ne 'windows') { return $false }
        foreach ($gpuName in $GpuNames) {
            if ($gpuName -match '(?i)intel' -and $gpuName -match '(?i)arc') {
                return $true
            }
        }
        return $false
    }

    function Test-Aipc([string]$ModelName) {
        if ((Get-CpuVendor $ModelName) -ne 'intel') { return $false }
        if ((Get-HostOs) -ne 'windows') { return $false }

        # Drop trailing letters-only suffix tokens such as "Plus" or "BFC".
        $tokens = @($ModelName -split ' ' | Where-Object { $_ })
        while ($tokens.Count -gt 1 -and $tokens[-1] -cmatch '^[A-Za-z]+$') {
            $tokens = $tokens[0..($tokens.Count - 2)]
        }
        $code = if ($tokens.Count -gt 0) { $tokens[-1] } else { '' }
        if ($code.Length -eq 0) { return $false }

        $first = [int][char]$code[0]
        if ($first -lt [int][char]'0' -or $first -gt [int][char]'9') { return $false }
        if ($code[0] -eq [char]'1') { return $false }
        return $ModelName.Contains('Ultra') -or $first -ge [int][char]'3'
    }

    if ($null -ne $testName) {
        $modelName = $testName
    }
    else {
        try {
            $modelName = Get-CpuModelName (Get-HostOs)
        }
        catch {
            [Console]::Error.WriteLine('error: failed to query CPU model')
            exit 1
        }
    }
    $hostOs = if ($null -ne $testOs) { $testOs } else { Get-HostOs }
    $gpuNames = if ($testGpuNames.Count -gt 0) {
        $testGpuNames
    }
    elseif ($null -ne $testName) {
        @()
    }
    else {
        Get-GpuNames $hostOs
    }

    $info = [ordered]@{
        os      = $hostOs
        cpu     = Get-CpuVendor $modelName
        is_aipc = [bool]((Test-Aipc $modelName) -or (Test-IntelArcGpu $hostOs $gpuNames))
    }
    Write-Output (ConvertTo-Json -InputObject $info -Compress)
}
finally {
    Pop-Location
}
