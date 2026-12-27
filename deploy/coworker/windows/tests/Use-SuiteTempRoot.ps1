# Dot-source right after a suite's param() block, then `if ($null -ne $suiteExitCode) { exit $suiteExitCode }`.
# The first pass reruns the suite in a child pwsh whose temp folder is private to this run and removes that
# folder when the child ends, pass or fail. A signal or kill that also ends this process skips the removal.
# Concurrent runs never share or remove each other's folders.
param(
    [Parameter(Mandatory)] [string] $SuiteScriptPath,
    [System.Collections.IDictionary] $SuiteParameters = @{}
)

$suiteExitCode = $null
if ($env:COWORKER_SUITE_TEMP_OWNER -ceq $SuiteScriptPath) { return }

$suiteTempRoot = Join-Path ([IO.Path]::GetTempPath()) ('coworker-run-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $suiteTempRoot -ErrorAction Stop | Out-Null
$suiteSaved = @{}
foreach ($suiteName in 'TEMP', 'TMP', 'TMPDIR', 'COWORKER_SUITE_TEMP_OWNER') {
    $suiteSaved[$suiteName] = [Environment]::GetEnvironmentVariable($suiteName)
}
try {
    $env:TEMP = $env:TMP = $env:TMPDIR = $suiteTempRoot
    $env:COWORKER_SUITE_TEMP_OWNER = $SuiteScriptPath
    $suiteArguments = @(foreach ($suiteName in $SuiteParameters.Keys) { "-$suiteName"; $SuiteParameters[$suiteName] })
    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $SuiteScriptPath @suiteArguments
    $suiteExitCode = $LASTEXITCODE
}
finally {
    foreach ($suiteName in $suiteSaved.Keys) { [Environment]::SetEnvironmentVariable($suiteName, $suiteSaved[$suiteName]) }
    try { Remove-Item -LiteralPath $suiteTempRoot -Recurse -Force }
    catch { Write-Warning "could not remove ${suiteTempRoot}: $($_.Exception.Message)" }
}
