# Dot-source right after a suite's last production dot-source. Loading the deployment scripts reads this
# machine's real deployment; this points every state path at an empty temp folder and reloads the
# defaults, so no suite depends on an installed keeper or changes one.
$isolationRealRoot = $script:CoworkerProtectedStateRoot
$script:CoworkerProtectedStateRoot = Join-Path ([IO.Path]::GetTempPath()) ('coworker-state-' + [guid]::NewGuid().ToString('N'))
$script:CoworkerNetworkScopePath = Join-Path $script:CoworkerProtectedStateRoot 'network-scope.json'
$script:CoworkerOwnershipReceiptPath = Join-Path $script:CoworkerProtectedStateRoot 'install-receipt.json'
$script:CoworkerDeploymentLocationsPath = Join-Path $script:CoworkerProtectedStateRoot 'deployment-locations.json'
$script:CoworkerAllowedRemoteAddress = 'Any'
Import-CoworkerDeploymentLocations

# A state path added to Common later would still point at the real folder.
$isolationLeaks = @(Get-Variable -Scope Script -Name 'Coworker*' | Where-Object {
        $_.Value -is [string] -and $_.Value.StartsWith($isolationRealRoot, [StringComparison]::OrdinalIgnoreCase)
    } | ForEach-Object Name)
if ($isolationLeaks.Count) {
    throw "These paths still point at the real deployment; isolate them here: $($isolationLeaks -join ', ')"
}
