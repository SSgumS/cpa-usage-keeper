<#
.SYNOPSIS
Runs the offline coworker suites concurrently, one pwsh process per suite.

.DESCRIPTION
Each suite owns a GUID-named temp folder and per-process state, so they can run side by side. Serial
runs take the sum of the suites; this takes roughly the slowest suite. Output of passing suites is
hidden; failing suites print their FAIL lines. Exit code is 0 only when every suite exits 0.

    pwsh -NoProfile -File deploy/coworker/windows/tests/Invoke-CoworkerTests.ps1
    pwsh -NoProfile -File deploy/coworker/windows/tests/Invoke-CoworkerTests.ps1 -Suite Plugin,Maintenance
#>
[CmdletBinding()]
param(
    [string[]] $Suite = @(),
    [ValidateRange(1, 64)] [int] $ThrottleLimit = 8
)

$ErrorActionPreference = 'Stop'

# `pwsh -File` hands a comma list through as one string, so split it here.
$Suite = @($Suite | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

$suites = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'Test-*.ps1' -File | Sort-Object Name)
if ($Suite.Count -gt 0) {
    $suites = @($suites | Where-Object { $name = $_.Name; @($Suite | Where-Object { $name -like "*$_*" }).Count -gt 0 })
}
if ($suites.Count -eq 0) { throw "No suite matched: $($Suite -join ', ')" }

$wall = [System.Diagnostics.Stopwatch]::StartNew()
$results = $suites | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $output = & pwsh -NoProfile -NonInteractive -File $_.FullName 2>&1 | Out-String
    [pscustomobject]@{
        Name     = $_.Name
        ExitCode = $LASTEXITCODE
        Seconds  = [math]::Round($clock.Elapsed.TotalSeconds, 1)
        Output   = $output
    }
}

foreach ($result in ($results | Sort-Object Name)) {
    $status = if ($result.ExitCode -eq 0) { 'PASS' } else { 'FAIL' }
    '{0}  {1,5:N1}s  {2}' -f $status, $result.Seconds, $result.Name
    if ($result.ExitCode -ne 0) {
        $failLines = @($result.Output -split "\r?\n" | Where-Object { $_ -match '^FAIL|Exception|Error' })
        if ($failLines.Count -eq 0) { $failLines = @($result.Output -split "\r?\n" | Select-Object -Last 15) }
        $failLines | ForEach-Object { "      $_" }
    }
}
'wall {0:N1}s' -f $wall.Elapsed.TotalSeconds

$failed = @($results | Where-Object { $_.ExitCode -ne 0 })
if ($failed.Count -gt 0) { exit 1 }
