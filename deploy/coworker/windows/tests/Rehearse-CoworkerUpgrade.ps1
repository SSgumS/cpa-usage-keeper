#Requires -Version 7.0
<#
.SYNOPSIS
    Rehearses the guided upgrade on real Windows with the real release ZIPs under a second identity.

.DESCRIPTION
    Run elevated by scripts/release-coworker.sh. The live keeper runs on the same machine, so the
    release ZIPs are rewritten to a rehearsal service name, port, mutex and folders inside one
    sandbox, two barriers prove that rewrite before any bundle script runs, and cleanup acts only on
    exact rehearsal names and paths. A fingerprint of the live deployment must not change.
    Not named Test-*.ps1, so the suite runner and CI never start it.

.PARAMETER Payload
    Folder prepared on Linux: source and target (each a ZIP and checksums.txt), main.db and
    main-noquota.db. The source is the newest published coworker beta below the target.

.PARAMETER Out
    Folder for logs and coworker database copies. It must lie outside the sandbox.

.PARAMETER CleanupOnly
    Removes what a rehearsal leaves behind, then exits.
#>
param(
    [string] $Payload,
    [string] $Out,
    [switch] $CleanupOnly,
    [ValidateSet('Main', 'Controller', 'Stub', 'Inspect')] [string] $Mode = 'Main',
    [string] $PlanPath
)

$ErrorActionPreference = 'Stop'

$script:RehearsalName = 'CpaKeeperRehearsal'
$script:RehearsalScope = '10.255.255.254'
$script:RehearsalPassword = 'rehearsal-login-password'
$script:RehearsalKey = 'rehearsal-management-key'
$script:RehearsalSelf = $PSCommandPath
$script:LiveServiceName = 'CPAUsageKeeperCoworker'
$script:LiveFragments = @(
    'CPAUsageKeeperCoworker', '8317', '8318', '8319', 'Program Files\CLIProxyAPI', 'ProgramData\CPAUsageKeeperCoworker'
)

# ---------------------------------------------------------------------------
# Identity rewrite and barriers. No Windows call, so they can be checked on Linux.
# ---------------------------------------------------------------------------

function ConvertTo-RehearsalLiteral {
    param([Parameter(Mandatory)] [string] $Text)
    return "'" + $Text.Replace("'", "''") + "'"
}

function Get-RehearsalPathText {
    param([Parameter(Mandatory)] [string] $Sandbox, [Parameter(Mandatory)] [string] $Child)
    $separator = if ($Sandbox.Contains('\')) { '\' } else { '/' }
    return $Sandbox + $separator + $Child
}

# Each entry is one whole source line, without its indentation, and its rehearsal replacement. A
# Fragment entry names a live path inside the one line that starts with Line, and replaces only that.
function Get-RehearsalIdentity {
    param(
        [Parameter(Mandatory)] [string] $Sandbox,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [int] $StubPort
    )
    $stub = "http://127.0.0.1:$StubPort"
    $common = 'CoworkerKeeper.Common.ps1'
    $entry = { param($Key, $File, $Line, $New) [pscustomobject]@{ Key = $Key; File = $File; Line = $Line; New = $New } }
    & $entry 'service' $common '$script:CoworkerServiceName = ''CPAUsageKeeperCoworker''' "`$script:CoworkerServiceName = '$($script:RehearsalName)'"
    & $entry 'port' $common '$script:CoworkerPort = 8319' "`$script:CoworkerPort = $Port"
    & $entry 'mutex' $common '$script:CoworkerOperationLockName = ''Global\CPAUsageKeeperCoworkerDeployment''' "`$script:CoworkerOperationLockName = 'Global\$($script:RehearsalName)'"
    & $entry 'state' $common '$script:CoworkerProtectedStateRoot = ''C:\ProgramData\CPAUsageKeeperCoworker''' `
        "`$script:CoworkerProtectedStateRoot = $(ConvertTo-RehearsalLiteral (Get-RehearsalPathText $Sandbox 'state'))"
    & $entry 'profile' $common '$coworkerUserProfileFolder = [Environment]::GetFolderPath(''UserProfile'')' `
        "`$coworkerUserProfileFolder = $(ConvertTo-RehearsalLiteral (Get-RehearsalPathText $Sandbox 'profile'))"
    & $entry 'install-root' $common '$script:CpaInstallRoot = ''C:\Program Files\CLIProxyAPI''' `
        "`$script:CpaInstallRoot = $(ConvertTo-RehearsalLiteral (Get-RehearsalPathText $Sandbox 'cpa'))"
    & $entry 'manager-url' 'Manage-CoworkerKeeper.ps1' '$script:ManagerCreditManagerBaseUrl = ''http://127.0.0.1:8317''' "`$script:ManagerCreditManagerBaseUrl = '$stub'"
    # Parameter defaults the manager always overrides; rewritten so that no live address is left.
    & $entry 'install-url' 'Install-CoworkerKeeper.ps1' '[string] $CreditManagerBaseUrl = ''http://127.0.0.1:8317'',' "[string] `$CreditManagerBaseUrl = '$stub',"
    & $entry 'pricing-url' 'Test-CreditManagerPricingGate.ps1' '[string] $BaseUrl = ''http://127.0.0.1:8317'',' "[string] `$BaseUrl = '$stub',"
    # Operator help that names the live state folder.
    [pscustomobject]@{
        Key = 'help-text'; File = 'Manage-CoworkerKeeper.ps1'; Line = '''loc.fixAppRoot'''
        Fragment = 'C:\ProgramData\CPAUsageKeeperCoworker'; New = (Get-RehearsalPathText $Sandbox 'state').Replace('''', '''''')
    }
}

# A source release without the bulk firewall lookup spends minutes per scan, so its two scans get the
# same lookup here: bulk reads while a scan runs, answered through per-rule cmdlet stand-ins.
function Get-RehearsalFirewallIdentity {
    $proxies = @('function New-RehearsalFirewallIndex { $i = @{}; foreach ($k in ''Address'', ''Port'', ''Application'', ''Service'') { try { $m = @{}; foreach ($f in @(& "NetSecurity\Get-NetFirewall${k}Filter" -PolicyStore ActiveStore -ErrorAction Stop)) { $id = [string]$f.InstanceID; $m[$id] = if ($m.ContainsKey($id)) { $null } else { $f } }; $i[$k] = $m } catch { } }; return $i }')
    foreach ($kind in 'Address', 'Port', 'Application', 'Service') {
        $proxies += "function Get-NetFirewall${kind}Filter { [CmdletBinding()] param([Parameter(ValueFromPipeline)] `$Rule) process { `$id = [string]`$Rule.InstanceID; `$hit = if (`$id -and `$script:fwIndex -and `$script:fwIndex['$kind']) { `$script:fwIndex['$kind'][`$id] }; if (`$hit) { `$hit } else { `$Rule | NetSecurity\Get-NetFirewall${kind}Filter -ErrorAction SilentlyContinue } } }"
    }
    foreach ($name in 'Test-CoworkerPortCovered', 'Get-CoworkerForeignExposureNotice') {
        $new = "function $name { `$script:fwIndex = New-RehearsalFirewallIndex; try { ${name}__inner @args } finally { `$script:fwIndex = `$null } }`r`nfunction ${name}__inner {"
        if ($proxies) { $new = ($proxies -join "`r`n") + "`r`n" + $new; $proxies = @() }
        [pscustomobject]@{ Key = "firewall-$name"; File = 'CoworkerKeeper.Common.ps1'; Line = "function $name {"; New = $new }
    }
}

function Get-RehearsalBytesSha256 {
    param([Parameter(Mandatory)] [byte[]] $Bytes)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

# Inventory names as the manager pins them (relative to the package top folder) to SHA-256.
function Get-RehearsalZipHashes {
    param([Parameter(Mandatory)] [string] $ZipPath)
    $hashes = @{}
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $archive.Entries) {
            if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\')) { continue }
            $name = $entry.FullName.Replace('\', '/')
            $name = $name.Substring($name.IndexOf('/') + 1)
            $memory = [IO.MemoryStream]::new()
            $stream = $entry.Open()
            try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
            $hashes[$name] = Get-RehearsalBytesSha256 $memory.ToArray()
        }
    }
    finally { $archive.Dispose() }
    return $hashes
}

# Writes a copy of a release ZIP with the identity lines replaced. -PinMap also replaces pinned
# source hashes in the manager. Returns the old and new hash of every identity-rewritten script.
function Convert-RehearsalZip {
    param(
        [Parameter(Mandatory)] [string] $Source,
        [Parameter(Mandatory)] [string] $Destination,
        [Parameter(Mandatory)] [object[]] $Identity,
        [hashtable] $PinMap = @{},
        [string] $SkipKey = ''
    )
    $encoding = [Text.UTF8Encoding]::new($false)
    $changed = @{}
    $matched = @{}
    $input_ = [IO.Compression.ZipFile]::OpenRead($Source)
    $output = [IO.Compression.ZipFile]::Open($Destination, 'Create')
    try {
        foreach ($entry in $input_.Entries) {
            $target = $output.CreateEntry($entry.FullName)
            if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\')) { continue }
            $memory = [IO.MemoryStream]::new()
            $stream = $entry.Open()
            try { $stream.CopyTo($memory) } finally { $stream.Dispose() }
            $bytes = $memory.ToArray()
            $parts = $entry.FullName.Replace('\', '/').Split('/')
            if ($parts.Count -eq 3 -and $parts[1] -ceq 'coworker-deploy') {
                $leaf = $parts[2]
                $entries = @($Identity | Where-Object { $_.File -ceq $leaf })
                $isManager = $leaf -ceq 'Manage-CoworkerKeeper.ps1'
                if ($entries.Count -gt 0) {
                    $original = Get-RehearsalBytesSha256 $bytes
                    $text = $encoding.GetString($bytes)
                    foreach ($item in $entries) {
                        $isFragment = [bool]$item.PSObject.Properties['Fragment']
                        $pattern = if ($isFragment) {
                            '(?m)^(?<indent>[ \t]*' + [regex]::Escape($item.Line) + '[^\r\n]*)'
                        }
                        else { '(?m)^(?<indent>\uFEFF?[ \t]*)' + [regex]::Escape($item.Line) + '(?=\r?$)' }
                        $count = [regex]::Matches($text, $pattern).Count
                        if ($count -ne 1) { throw "identity line '$($item.Key)' matches $count times in $leaf of $Source" }
                        $matched[$item.Key] = $true
                        if ($item.Key -ceq $SkipKey) { continue }
                        $replacement = $item.New
                        $fragment = if ($isFragment) { $item.Fragment } else { '' }
                        $text = [regex]::Replace($text, $pattern, {
                                param($m)
                                if ($fragment) { $m.Groups['indent'].Value.Replace($fragment, $replacement) }
                                else { $m.Groups['indent'].Value + $replacement }
                            })
                    }
                    if ($isManager) {
                        foreach ($old in $PinMap.Keys) {
                            if (-not $text.Contains("'$old'")) { throw "the manager in $Source does not pin $old" }
                            $text = $text.Replace("'$old'", "'$($PinMap[$old])'")
                        }
                    }
                    $bytes = $encoding.GetBytes($text)
                    $changed["coworker-deploy/$leaf"] = [pscustomobject]@{ Old = $original; New = (Get-RehearsalBytesSha256 $bytes) }
                }
            }
            $writer = $target.Open()
            try { $writer.Write($bytes, 0, $bytes.Length) } finally { $writer.Dispose() }
        }
    }
    finally {
        $input_.Dispose()
        $output.Dispose()
    }
    foreach ($item in $Identity) {
        if (-not $matched[$item.Key]) { throw "identity file $($item.File) is missing from $Source" }
    }
    return $changed
}

# Barrier (a): no script of a rewritten bundle names a live value outside comments.
function Get-RehearsalLiveValues {
    param([Parameter(Mandatory)] [string] $ZipPath)
    $archive = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $scripts = @($archive.Entries | Where-Object { $_.FullName.Replace('\', '/') -cmatch '/coworker-deploy/[^/]+\.ps1$' })
        if ($scripts.Count -eq 0) { throw "no deployment script found in $ZipPath" }
        foreach ($entry in $scripts) {
            $reader = [IO.StreamReader]::new($entry.Open())
            try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
            $tokens = $null
            $errors = $null
            $null = [Management.Automation.Language.Parser]::ParseInput($text, [ref] $tokens, [ref] $errors)
            if (@($errors).Count -gt 0) { throw "$($entry.Name) does not parse after the rewrite: $($errors[0].Message)" }
            # Pinned SHA-256 values can hold a port number by chance.
            $code = (@($tokens | Where-Object { $_.Kind -ne 'Comment' } | ForEach-Object { $_.Text }) -join ' ') -replace '\b[0-9a-fA-F]{64}\b', 'sha256'
            foreach ($fragment in $script:LiveFragments) {
                if ($code.IndexOf($fragment, [StringComparison]::OrdinalIgnoreCase) -ge 0) { "$($entry.Name): $fragment" }
            }
        }
    }
    finally { $archive.Dispose() }
}

function Test-RehearsalPathInside {
    param([AllowEmptyString()] [string] $Path, [Parameter(Mandatory)] [string] $Root)
    if (-not $Path) { return $false }
    $full = $Path.Replace('\', '/')
    if ($full.Split('/') -contains '..') { return $false }
    return $full.StartsWith($Root.Replace('\', '/').TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)
}

# Barrier (b): what a process really holds after loading the rewritten Common.
function Assert-RehearsalVariables {
    param(
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $Sandbox,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [string] $WorkFolder
    )
    if (Test-Path -LiteralPath $WorkFolder) { Remove-Item -LiteralPath $WorkFolder -Recurse -Force }
    New-Item -ItemType Directory -Path $WorkFolder | Out-Null
    [IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $WorkFolder)
    $common = @(Get-ChildItem -LiteralPath $WorkFolder -Recurse -Filter 'CoworkerKeeper.Common.ps1')
    if ($common.Count -ne 1) { throw "expected one CoworkerKeeper.Common.ps1 in $ZipPath" }
    $report = Join-Path $WorkFolder 'variables.json'
    $plan = Join-Path $WorkFolder 'inspect.json'
    @{ Common = $common[0].FullName; Report = $report } | ConvertTo-Json | Set-Content -LiteralPath $plan
    & (Get-Process -Id $PID).Path -NoProfile -File $script:RehearsalSelf -Mode Inspect -PlanPath $plan
    if ($LASTEXITCODE -ne 0) { throw "loading the rewritten Common of $ZipPath failed" }
    $values = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json -AsHashtable
    $expected = @{
        CoworkerServiceName       = $script:RehearsalName
        CoworkerServiceIdentity   = "NT SERVICE\$($script:RehearsalName)"
        CoworkerPort              = "$Port"
        CoworkerOperationLockName = "Global\$($script:RehearsalName)"
    }
    foreach ($name in $expected.Keys) {
        if ([string]$values[$name] -cne $expected[$name]) { throw "barrier (b): $name is '$($values[$name])', not '$($expected[$name])'" }
    }
    $folders = @(
        'CpaInstallRoot', 'CoworkerDefaultAppRoot', 'CoworkerAppRoot', 'CoworkerDefaultIncumbentAppRoot', 'IncumbentAppRoot',
        'CoworkerDefaultConfigRoot', 'CoworkerConfigRoot', 'CoworkerProtectedStateRoot', 'CoworkerNetworkScopePath',
        'CoworkerOwnershipReceiptPath', 'CoworkerDeploymentLocationsPath')
    foreach ($name in $folders) {
        if (-not (Test-RehearsalPathInside ([string]$values[$name]) $Sandbox)) { throw "barrier (b): $name '$($values[$name])' is not inside the sandbox" }
    }
    foreach ($name in $values.Keys) {
        $value = [string]$values[$name]
        if ($value -match '^[A-Za-z]:\\' -and -not (Test-RehearsalPathInside $value $Sandbox)) {
            throw "barrier (b): $name '$value' is a folder outside the sandbox"
        }
    }
}

# The prompt table. A prompt that is not listed is refused.
function Get-RehearsalPromptKind {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Prompt)
    $table = [ordered]@{
        'menu'          = '^Choose an action number'
        'locations'     = "^Type 'yes' to use these folders"
        'continue'      = '^Continue to review the install\?'
        'read'          = '^Approve Read on all direct files listed above\?'
        'inherit'       = '^Approve inherited settings'
        'scope'         = '^Allowed IPv4 sources'
        'scope-approve' = '^Approve TCP \d+ on the Domain and Private profiles'
        'window'        = '^(Is now a good time to install|Is the maintenance window open)\?'
        'model'         = '^Pricing model name'
        'key'           = '^CPA management key'
        'password'      = '^Coworker admin login password'
        'password2'     = '^Repeat the login password'
        'INSTALL'       = '^Type INSTALL '
        'UPGRADE'       = "^Type 'UPGRADE' "
        'RECOVER'       = "^Type 'RECOVER' "
        'RESUME'        = "^Type 'RESUME' "
    }
    foreach ($kind in $table.Keys) {
        if ($Prompt -cmatch $table[$kind]) { return $kind }
    }
    return ''
}

# Runs inside the manager's call stack, where $script: names the manager's scope, so the constants
# are read unqualified.
function Get-RehearsalAnswer {
    param([Parameter(Mandatory)] [string] $Kind)
    switch -CaseSensitive ($Kind) {
        'locations' { return 'yes' }
        { $_ -cin @('continue', 'read', 'inherit', 'scope-approve', 'window') } { return 'yes' }
        'scope' { return $RehearsalScope }
        'model' { return '' }
        'key' { return $RehearsalKey }
        { $_ -cin @('password', 'password2') } { return $RehearsalPassword }
        { $_ -cin @('INSTALL', 'UPGRADE', 'RECOVER', 'RESUME') } { return $Kind }
        default { throw "no answer for prompt kind '$Kind'" }
    }
}

# ---------------------------------------------------------------------------
# Child modes
# ---------------------------------------------------------------------------

function Invoke-RehearsalInspect {
    $plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
    . $plan.Common
    $values = @{}
    foreach ($variable in @(Get-Variable -Scope Script)) {
        if ($variable.Name -cmatch '^(Coworker|Cpa|Incumbent)' -and ($variable.Value -is [string] -or $variable.Value -is [int])) {
            $values[$variable.Name] = [string]$variable.Value
        }
    }
    $values | ConvertTo-Json | Set-Content -LiteralPath $plan.Report
}

# Loopback stand-in for Main Keeper health and the Credit Manager pricing route.
function Invoke-RehearsalStub {
    $plan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
    $listener = [Net.HttpListener]::new()
    $listener.Prefixes.Add("http://127.0.0.1:$($plan.StubPort)/")
    $listener.Start()
    $zero = [ordered]@{ input = 1; output = 1; reasoning = 0; cached = 0; cache_read = 0; cache_creation = 0 }
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        try {
            $request = $context.Request
            $body = [IO.StreamReader]::new($request.InputStream).ReadToEnd()
            $status = 404
            $answer = '{}'
            if ($request.Url.AbsolutePath -ceq '/healthz') {
                $status = if (Test-Path -LiteralPath $plan.FailFlag) { 500 } else { 200 }
                $answer = '{"status":"ok"}'
            }
            elseif ($request.Url.AbsolutePath -ceq '/v0/management/credit-manager/pricing/effective') {
                $items = @((ConvertFrom-Json $body).items | Where-Object { $_ } | ForEach-Object {
                        [ordered]@{ provider = [string]$_.provider; model = [string]$_.model; status = 'priced'; allowed = $true; rule_id = 'rehearsal'; price = $zero }
                    })
                $status = 200
                $answer = ConvertTo-Json -InputObject ([ordered]@{ revision = 'sha256:' + ('a' * 64); items = [object[]]$items }) -Depth 6 -Compress
            }
            $bytes = [Text.Encoding]::UTF8.GetBytes($answer)
            $context.Response.StatusCode = $status
            $context.Response.ContentType = 'application/json'
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        }
        catch { Write-Host "stub request failed: $($_.Exception.Message)" }
        finally {
            # Close throws when the client is gone, as after a stopped service; the stub must outlive that.
            try { $context.Response.Close() }
            catch { Write-Host "stub response dropped: $($_.Exception.Message)" }
        }
    }
}

# One operator session through the unchanged launcher, which starts the manager with its real '&'.
function Invoke-RehearsalController {
    $global:RehearsalPlan = Get-Content -LiteralPath $PlanPath -Raw | ConvertFrom-Json
    $global:RehearsalMenus = 0

    function global:Read-Host {
        param([Parameter(Position = 0)] [string] $Prompt, [switch] $AsSecureString)
        $plan = $global:RehearsalPlan
        $record = [ordered]@{ Kind = (Get-RehearsalPromptKind $Prompt); Prompt = $Prompt }
        try {
            if (-not $record.Kind) { throw "unexpected prompt: $Prompt" }
            # The caller's variables are visible here: never answer for anything but the rehearsal.
            $service = Get-Variable -Name CoworkerServiceName -ValueOnly
            $port = Get-Variable -Name CoworkerPort -ValueOnly
            if ($service -cne $RehearsalName -or $port -ne $plan.Port) { throw "refusing to answer: the manager holds service '$service' and port $port" }
            if ($record.Kind -ceq 'locations') {
                $summary = @((Get-Variable -Name current -ValueOnly).Summary)
                if ($summary.Count -ne 4) { throw 'the location summary is not readable' }
                foreach ($row in $summary) {
                    if (-not (Test-RehearsalPathInside $row.Path $plan.Sandbox)) { throw "refusing to answer: $($row.Path) is outside the sandbox" }
                }
            }
            if ($record.Kind -ceq 'menu') {
                $status = Get-Variable -Name status -ValueOnly
                # -ValueOnly emits an array as one object; .Value lets @() keep its items.
                $actions = @((Get-Variable -Name actions).Value)
                $record.State = [string]$status.State
                $record.Actions = @($actions | ForEach-Object { $_.Id })
                # A comma-separated action walks into a submenu; 'exit' always follows.
                $steps = @(([string]$plan.Action) -split ',') + 'exit'
                $global:RehearsalMenus++
                if ($global:RehearsalMenus -gt $steps.Count) { throw 'a menu was shown more often than planned' }
                $wanted = $steps[$global:RehearsalMenus - 1]
                $index = [array]::IndexOf([string[]]$record.Actions, $wanted)
                if ($index -lt 0 -or -not $actions[$index].Enabled) {
                    $reason = if ($index -lt 0) { 'absent' } else { $actions[$index].Reason }
                    $record.Unavailable = "menu action '$wanted' is not available in state $($record.State): $reason"
                    $wanted = 'exit'
                    $index = [array]::IndexOf([string[]]$record.Actions, $wanted)
                }
                $answer = "$index"
            }
            else { $answer = Get-RehearsalAnswer $record.Kind }
            Write-Host "REHEARSAL prompt '$($record.Kind)': $Prompt"
        }
        catch {
            $record.Error = $_.Exception.Message
            throw
        }
        finally {
            ($record | ConvertTo-Json -Compress -Depth 4) | Add-Content -LiteralPath $plan.PromptLog
        }
        if ($AsSecureString) { return (ConvertTo-SecureString -String $answer -AsPlainText -Force) }
        return $answer
    }

    $plan = $global:RehearsalPlan
    # The launcher's parameters and functions become this scope's, as they do for an operator.
    . $plan.Launcher
    $code = Invoke-CoworkerDeploymentLauncher -PackagePath $plan.Zip -ChecksumPath $plan.Checksum -Language 'en' `
        -ProgramDataRoot $plan.ProgramData -ReplaceableRoots ([string[]]$plan.ReplaceableRoots)
    exit $code
}

# ---------------------------------------------------------------------------
# Windows: live fingerprint and cleanup
# ---------------------------------------------------------------------------

function Get-RehearsalSandbox {
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $local) { throw 'the local application data folder is unknown' }
    return Join-Path $local 'cpa-coworker-tests\t\rehearsal'
}

function Get-LiveLocations {
    $state = Join-Path $env:ProgramData 'CPAUsageKeeperCoworker'
    $record = $null
    $recordPath = Join-Path $state 'deployment-locations.json'
    if (Test-Path -LiteralPath $recordPath) { $record = Get-Content -LiteralPath $recordPath -Raw | ConvertFrom-Json }
    $app = if ($record) { [string]$record.AppRoot } else { '' }
    $service = Get-CimInstance Win32_Service -Filter "Name='$($script:LiveServiceName)'" -ErrorAction SilentlyContinue
    if (-not $app -and $service) { $app = Split-Path -Parent ([string]$service.PathName).Trim('"') }
    $userFolder = [Environment]::GetFolderPath('UserProfile')
    $config = if ($record -and $record.ConfigRoot) { [string]$record.ConfigRoot } else { Join-Path $userFolder '.cpa-usage-keeper-coworker' }
    $mainDb = if ($record -and $record.MainSqlitePath) { [string]$record.MainSqlitePath } else { Join-Path $userFolder '.cpa-usage-keeper\app.db' }
    return [pscustomobject]@{
        State = $state; Deployment = (Join-Path $env:ProgramData 'CoworkerKeeperDeployment')
        App = $app; Config = $config; MainDb = $mainDb; Service = $service
    }
}

# Refuses a sandbox that is, contains or lies inside anything the live deployment uses.
function Assert-RehearsalSandboxSafe {
    param([Parameter(Mandatory)] [string] $Sandbox)
    if ($script:RehearsalName -ceq $script:LiveServiceName) { throw 'the rehearsal name is the live name' }
    if (-not $Sandbox.EndsWith('\cpa-coworker-tests\t\rehearsal', [StringComparison]::OrdinalIgnoreCase)) { throw "unexpected sandbox path $Sandbox" }
    $live = Get-LiveLocations
    $folders = @($live.State, $live.Deployment, $live.App, $live.Config, (Split-Path -Parent $live.MainDb), (Join-Path $env:ProgramFiles 'CLIProxyAPI'))
    foreach ($folder in @($folders | Where-Object { $_ })) {
        $full = [IO.Path]::GetFullPath($folder)
        if ($full -ieq $Sandbox -or (Test-RehearsalPathInside $full $Sandbox) -or (Test-RehearsalPathInside $Sandbox $full)) {
            throw "the sandbox overlaps the live folder $full"
        }
    }
    $path = $Sandbox
    while ($path) {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "$path is a link; refusing to use the sandbox" }
        $path = Split-Path -Parent $path
    }
}

function Get-RehearsalFileFact {
    param([Parameter(Mandatory)] [IO.FileInfo] $File, [bool] $Hash)
    $fact = "$($File.Length) $($File.LastWriteTimeUtc.Ticks) $($File.CreationTimeUtc.Ticks)"
    if ($Hash -and $File.Name -notmatch '\.env|\.db|key|secret|password|token|auth|\.pem') {
        $stream = [IO.FileStream]::new($File.FullName, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
        try { $fact += ' ' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
        finally { $stream.Dispose() }
    }
    return $fact
}

function Get-RehearsalFingerprint {
    $facts = [ordered]@{}
    $live = Get-LiveLocations
    $service = $live.Service
    $facts['service'] = if ($service) { "$($service.PathName) $($service.StartName) $($service.StartMode) $($service.State) $($service.ProcessId)" } else { 'absent' }
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($script:LiveServiceName)"
    $facts['service registry'] = if (Test-Path -LiteralPath $key) { Get-ItemProperty -LiteralPath $key | ConvertTo-Json -Compress -Depth 3 -WarningAction SilentlyContinue } else { 'absent' }
    foreach ($port in 8317, 8318, 8319) {
        $facts["listeners on $port"] = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue |
                ForEach-Object { "$($_.LocalAddress)/$($_.OwningProcess)" } | Sort-Object) -join ','
    }
    $rules = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules'
    foreach ($name in @($rules.GetValueNames() | Sort-Object)) {
        if ($name -cmatch "^$($script:RehearsalName)-TCP\d+$") { continue }
        $facts["firewall $name"] = [string]$rules.GetValue($name)
    }
    foreach ($folder in $live.State, $live.Deployment) {
        if (-not (Test-Path -LiteralPath $folder)) { $facts["folder $folder"] = 'absent'; continue }
        foreach ($item in @(Get-ChildItem -LiteralPath $folder -Recurse -Force)) {
            $facts["protected $($item.FullName)"] = if ($item.PSIsContainer) { 'folder' } else { Get-RehearsalFileFact -File $item -Hash $true }
        }
    }
    foreach ($folder in @($live.App, $live.Config | Where-Object { $_ })) {
        if (-not (Test-Path -LiteralPath $folder)) { $facts["folder $folder"] = 'absent'; continue }
        $facts["access $folder"] = (Get-Acl -LiteralPath $folder).Sddl
        # The running keeper creates and rotates these on its own.
        foreach ($item in @(Get-ChildItem -LiteralPath $folder -Recurse -Force)) {
            $relative = $item.FullName.Substring($folder.TrimEnd('\').Length + 1)
            if ($relative -match '^(logs|tmp|backups)\\|-(wal|shm|journal)$|\.log$') { continue }
            $facts["access $($item.FullName)"] = (Get-Acl -LiteralPath $item.FullName).Sddl
        }
    }
    if ($live.MainDb -and (Test-Path -LiteralPath $live.MainDb)) {
        $facts['main database folder access'] = (Get-Acl -LiteralPath (Split-Path -Parent $live.MainDb)).Sddl
        $facts['main database access'] = (Get-Acl -LiteralPath $live.MainDb).Sddl
        $facts['main database created'] = [string](Get-Item -LiteralPath $live.MainDb).CreationTimeUtc.Ticks
        $facts['main database identity'] = [string](& fsutil.exe file queryfileid $live.MainDb)
    }
    return $facts
}

function Compare-RehearsalFingerprint {
    param([Parameter(Mandatory)] $Before, [Parameter(Mandatory)] $After)
    foreach ($name in @(@($Before.Keys) + @($After.Keys) | Sort-Object -Unique)) {
        if ([string]$Before[$name] -cne [string]$After[$name]) { $name }
    }
}

function Get-RehearsalProcesses {
    param([Parameter(Mandatory)] [string] $Sandbox)
    foreach ($process in @(Get-CimInstance Win32_Process)) {
        if ($process.ProcessId -eq $PID) { continue }
        $inside = Test-RehearsalPathInside ([string]$process.ExecutablePath) $Sandbox
        $line = [string]$process.CommandLine
        $child = $line.Contains('Rehearse-CoworkerUpgrade.ps1') -and $line -cmatch '-Mode (Stub|Controller)\b' -and
            $line.IndexOf($Sandbox, [StringComparison]::OrdinalIgnoreCase) -ge 0
        if ($inside -or $child) { $process }
    }
}

function Get-RehearsalService {
    return Get-CimInstance Win32_Service -Filter "Name='$($script:RehearsalName)'" -ErrorAction SilentlyContinue
}

# A deleted service's profile can stay loaded, and neither reg unload nor Remove-CimInstance releases it.
function Invoke-RehearsalHiveUnload {
    param([Parameter(Mandatory)] [string] $Key)
    if (-not ('CoworkerRehearsal.Hive' -as [type])) {
        Add-Type -Namespace CoworkerRehearsal -Name Hive -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
private struct UnicodeString { public ushort Length; public ushort MaximumLength; public IntPtr Buffer; }
[StructLayout(LayoutKind.Sequential)]
private struct ObjectAttributes { public int Length; public IntPtr RootDirectory; public IntPtr ObjectName; public uint Attributes; public IntPtr SecurityDescriptor; public IntPtr SecurityQualityOfService; }
[DllImport("ntdll.dll")]
private static extern int RtlAdjustPrivilege(int privilege, bool enable, bool currentThread, out bool wasEnabled);
[DllImport("ntdll.dll")]
private static extern int NtUnloadKey2(ref ObjectAttributes targetKey, uint flags);

public static int ForceUnload(string key)
{
    // SeBackupPrivilege and SeRestorePrivilege, each put back as it was.
    var previous = new System.Collections.Generic.Dictionary<int, bool>();
    try
    {
        foreach (int privilege in new[] { 17, 18 })
        {
            bool wasEnabled;
            int adjusted = RtlAdjustPrivilege(privilege, true, false, out wasEnabled);
            if (adjusted != 0) return adjusted;
            previous[privilege] = wasEnabled;
        }
        return Unload(key);
    }
    finally
    {
        foreach (var entry in previous)
        {
            bool ignored;
            RtlAdjustPrivilege(entry.Key, entry.Value, false, out ignored);
        }
    }
}

private static int Unload(string key)
{
    var name = new UnicodeString { Length = (ushort)(key.Length * 2), MaximumLength = (ushort)(key.Length * 2), Buffer = Marshal.StringToHGlobalUni(key) };
    IntPtr namePointer = Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeString>());
    try
    {
        Marshal.StructureToPtr(name, namePointer, false);
        // OBJ_CASE_INSENSITIVE; REG_FORCE_UNLOAD.
        var attributes = new ObjectAttributes { Length = Marshal.SizeOf<ObjectAttributes>(), ObjectName = namePointer, Attributes = 0x40 };
        return NtUnloadKey2(ref attributes, 1);
    }
    finally
    {
        Marshal.FreeHGlobal(namePointer);
        Marshal.FreeHGlobal(name.Buffer);
    }
}
'@
    }
    return [CoworkerRehearsal.Hive]::ForceUnload($Key)
}

# Force-unloads only the rehearsal's own virtual service account, and only once nothing of it runs.
function Dismount-RehearsalProfileHive {
    param([Parameter(Mandatory)] [string] $ProfilePath, [Parameter(Mandatory)] [string] $Sandbox)
    if (Get-RehearsalService) { return }
    if (@(Get-RehearsalProcesses $Sandbox).Count -gt 0) { return }
    $owned = @(Get-CimInstance Win32_UserProfile | Where-Object { [string]$_.LocalPath -ieq $ProfilePath })
    if ($owned.Count -ne 1) { return }
    $sid = [string]$owned[0].SID
    if ($sid -cnotmatch '^S-1-5-80(-\d+){5}$') { return }
    $running = @(Get-CimInstance Win32_Process | Where-Object {
            (($_ | Invoke-CimMethod -MethodName GetOwnerSid -ErrorAction SilentlyContinue).Sid) -ceq $sid
        })
    if ($running.Count -gt 0) { return }
    foreach ($key in "\Registry\User\${sid}_Classes", "\Registry\User\$sid") {
        $status = Invoke-RehearsalHiveUnload -Key $key
        if ($status -ne 0) { Write-Host ('cleanup: unloading {0} returned 0x{1:X8}' -f $key, $status) }
    }
}

# Removes only what carries the exact rehearsal name or lies inside the sandbox.
function Remove-RehearsalLeftovers {
    param([Parameter(Mandatory)] [string] $Sandbox)
    Assert-RehearsalSandboxSafe $Sandbox
    $service = Get-RehearsalService
    if ($service) {
        $binary = ([string]$service.PathName).Trim('"')
        if (-not (Test-RehearsalPathInside $binary $Sandbox)) { throw "service $($script:RehearsalName) runs '$binary' outside the sandbox; remove it by hand" }
        & sc.exe config $script:RehearsalName start= disabled | Out-Null
        Stop-Service -Name $script:RehearsalName -Force -ErrorAction SilentlyContinue
    }
    foreach ($process in @(Get-RehearsalProcesses $Sandbox)) {
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
    }
    if ($service) {
        & sc.exe delete $script:RehearsalName | Out-Null
        for ($i = 0; $i -lt 60 -and (Get-RehearsalService); $i++) { Start-Sleep -Milliseconds 500 }
    }
    foreach ($rule in @(Get-NetFirewallRule -Name "$($script:RehearsalName)-TCP*" -ErrorAction SilentlyContinue)) {
        if ($rule.Name -cmatch "^$($script:RehearsalName)-TCP\d+$") { Remove-NetFirewallRule -Name $rule.Name }
    }
    $profilePath = Join-Path $env:SystemRoot "ServiceProfiles\$($script:RehearsalName)"
    # The profile stays loaded for a moment after the service stops.
    $script:RehearsalProfileError = ''
    $unloadTried = $false
    for ($i = 0; $i -lt 20; $i++) {
        $userProfile = Get-CimInstance Win32_UserProfile | Where-Object { [string]$_.LocalPath -ieq $profilePath }
        if (-not $userProfile -and -not (Test-Path -LiteralPath $profilePath)) { break }
        try {
            if ($userProfile) { $userProfile | Remove-CimInstance }
            else { Remove-Item -LiteralPath $profilePath -Recurse -Force }
        }
        catch {
            $script:RehearsalProfileError = $_.Exception.Message
            # A profile Windows still holds after the forced unload is left to a later run; the check warns.
            if ($userProfile -and $userProfile.Loaded) {
                if ($unloadTried) { break }
                $unloadTried = $true
                try { Dismount-RehearsalProfileHive -ProfilePath $profilePath -Sandbox $Sandbox }
                catch {
                    Write-Host "cleanup: forced profile unload failed: $($_.Exception.Message)"
                    break
                }
                continue
            }
            Start-Sleep -Seconds 2
        }
    }
    for ($i = 0; $i -lt 10 -and (Test-Path -LiteralPath $Sandbox); $i++) {
        try { Remove-Item -LiteralPath $Sandbox -Recurse -Force }
        catch { Start-Sleep -Seconds 1 }
    }
}

function Assert-RehearsalGone {
    param([Parameter(Mandatory)] [string] $Sandbox, [int] $Port = 0, [int] $StubPort = 0)
    $left = @()
    if (Get-RehearsalService) { $left += 'service' }
    if (Get-NetFirewallRule -Name "$($script:RehearsalName)-TCP*" -ErrorAction SilentlyContinue) { $left += 'firewall rule' }
    $profilePath = Join-Path $env:SystemRoot "ServiceProfiles\$($script:RehearsalName)"
    if (Test-Path -LiteralPath $profilePath) { $left += 'service profile' }
    if (@(Get-RehearsalProcesses $Sandbox).Count -gt 0) { $left += 'processes' }
    foreach ($used in @($Port, $StubPort | Where-Object { $_ })) {
        if (Get-NetTCPConnection -LocalPort $used -State Listen -ErrorAction SilentlyContinue) { $left += "listener on $used" }
    }
    if (Test-Path -LiteralPath $Sandbox) { $left += 'sandbox folder' }
    if ($left.Count -eq 0) { return }
    $detail = ''
    if ($left -ccontains 'service profile') {
        # Windows may hold a deleted service's profile loaded; the next start removes it once unloaded.
        $loaded = @(Get-CimInstance Win32_UserProfile |
                Where-Object { [string]$_.LocalPath -ieq $profilePath -and $_.Loaded }).Count -gt 0
        if ($loaded -and $left.Count -eq 1) {
            Write-Host "WARN cleanup: $profilePath is still loaded by Windows; a later run removes it once unloaded"
            return
        }
        if ($script:RehearsalProfileError) { $detail = " (profile removal: $($script:RehearsalProfileError))" }
    }
    throw "left behind: $($left -join ', ')$detail"
}

# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

function Expect {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}

function Get-FreeRehearsalPort {
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
        $listener.Stop()
        if ($port -notin 8317, 8318, 8319) { return $port }
    }
    throw 'no free port'
}

# Creates the sandbox, rewrites the two bundles, proves both barriers, then starts the stub.
function New-RehearsalSandbox {
    param([Parameter(Mandatory)] [string] $Sandbox, [Parameter(Mandatory)] [string] $Launcher)
    $port = Get-FreeRehearsalPort
    do { $stubPort = Get-FreeRehearsalPort } while ($stubPort -eq $port)
    foreach ($child in '', 'state', 'programdata', 'packages', 'profile\.cpa-usage-keeper', 'cpa\cpa-usage-keeper', 'plans') {
        New-Item -ItemType Directory -Path (Join-Path $Sandbox $child) -Force | Out-Null
    }
    $identity = @(Get-RehearsalIdentity -Sandbox $Sandbox -Port $port -StubPort $stubPort)

    $releases = @{}
    foreach ($folder in Get-ChildItem -LiteralPath $Payload -Directory) {
        $zips = @(Get-ChildItem -LiteralPath $folder.FullName -Filter '*.zip')
        Expect ($zips.Count -eq 1) "payload $($folder.Name) must hold one ZIP"
        $tag = $zips[0].Name -replace '^cpa-usage-keeper_(.+)_windows_amd64\.zip$', '$1'
        $row = @(Get-Content -LiteralPath (Join-Path $folder.FullName 'checksums.txt') | Where-Object { $_ -cmatch "^[0-9a-f]{64}  $([regex]::Escape($zips[0].Name))$" })
        $actual = (Get-FileHash -LiteralPath $zips[0].FullName).Hash.ToLowerInvariant()
        Expect ($row.Count -eq 1 -and $row[0].StartsWith($actual)) "checksums.txt does not match $($zips[0].Name)"
        $releases[$tag] = $zips[0].FullName
        if ($folder.Name -ceq 'source') { $SourceTag = $tag }
        if ($folder.Name -ceq 'target') { $target = $tag }
    }
    Expect ($releases.Count -eq 2 -and $SourceTag -and $target) 'the payload must hold one source release and one target'

    # The real source ZIP must be exactly what the shipped manager pins.
    $archive = [IO.Compression.ZipFile]::OpenRead($releases[$target])
    try {
        $reader = [IO.StreamReader]::new(($archive.Entries | Where-Object { $_.Name -ceq 'Manage-CoworkerKeeper.ps1' }).Open())
        try { $manager = $reader.ReadToEnd() } finally { $reader.Dispose() }
    }
    finally { $archive.Dispose() }
    Expect ($manager -cmatch "TargetTag\s*=\s*'$([regex]::Escape($target))'") "no tested pair targets $target"

    $packages = @{}
    $pinMap = @{}
    $hashes = Get-RehearsalZipHashes $releases[$SourceTag]
    foreach ($name in @($hashes.Keys | Where-Object { $_ -ceq 'cpa-usage-keeper.exe' -or $_ -cmatch '^coworker-deploy/(?!Manage-).*\.(ps1|exe)$' })) {
        Expect ($manager.Contains("'$($hashes[$name])'")) "the manager does not pin $name of $SourceTag"
    }
    $archive = [IO.Compression.ZipFile]::OpenRead($releases[$SourceTag])
    try {
        $reader = [IO.StreamReader]::new(($archive.Entries | Where-Object { $_.Name -ceq 'CoworkerKeeper.Common.ps1' }).Open())
        try { $sourceCommon = $reader.ReadToEnd() } finally { $reader.Dispose() }
    }
    finally { $archive.Dispose() }
    $sourceIdentity = @($identity)
    if (-not $sourceCommon.Contains('function Get-CoworkerFirewallFilter')) { $sourceIdentity += @(Get-RehearsalFirewallIdentity) }
    $packages[$SourceTag] = Join-Path $Sandbox "packages\$(Split-Path -Leaf $releases[$SourceTag])"
    $changed = Convert-RehearsalZip -Source $releases[$SourceTag] -Destination $packages[$SourceTag] -Identity $sourceIdentity
    foreach ($name in @($changed.Keys | Where-Object { $_ -cne 'coworker-deploy/Manage-CoworkerKeeper.ps1' })) {
        $pinMap[$changed[$name].Old] = $changed[$name].New
    }
    $packages[$target] = Join-Path $Sandbox "packages\$(Split-Path -Leaf $releases[$target])"
    $null = Convert-RehearsalZip -Source $releases[$target] -Destination $packages[$target] -Identity $identity -PinMap $pinMap

    # Negative check: one line left live must stop the run before any bundle script.
    $negative = Join-Path $Sandbox 'packages\negative.zip'
    $null = Convert-RehearsalZip -Source $releases[$SourceTag] -Destination $negative -Identity $identity -SkipKey 'port'
    Expect (@(Get-RehearsalLiveValues $negative).Count -gt 0) 'barrier (a) accepted a bundle with a live port'
    Remove-Item -LiteralPath $negative -Force
    Write-Host 'PASS negative check: an unrewritten identity line stops the rehearsal'

    foreach ($tag in @($packages.Keys)) {
        $live = @(Get-RehearsalLiveValues $packages[$tag])
        Expect ($live.Count -eq 0) "barrier (a): $tag still names live values: $($live -join '; ')"
    }
    foreach ($tag in @($packages.Keys)) {
        Assert-RehearsalVariables -ZipPath $packages[$tag] -Sandbox $Sandbox -Port $port -WorkFolder (Join-Path $Sandbox 'inspect')
    }
    Write-Host "PASS barriers (a) and (b) for $(@($packages.Keys | Sort-Object) -join ', ')"

    foreach ($tag in @($packages.Keys)) {
        $zip = $packages[$tag]
        "$((Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant())  $(Split-Path -Leaf $zip)" | Set-Content -LiteralPath "$zip.checksums.txt"
    }

    $mainHome = Join-Path $Sandbox 'profile\.cpa-usage-keeper'
    Copy-Item -LiteralPath (Join-Path $Payload 'main.db') -Destination (Join-Path $mainHome 'app.db')
    @(
        "APP_PORT=$stubPort"
        "WORK_DIR=$($mainHome.Replace('\', '/'))"
        "CPA_BASE_URL=http://127.0.0.1:$stubPort"
        "CPA_MANAGEMENT_KEY=$($script:RehearsalKey)"
        'AUTH_ENABLED=true'
        "LOGIN_PASSWORD=$($script:RehearsalPassword)"
    ) | Set-Content -LiteralPath (Join-Path $Sandbox 'cpa\cpa-usage-keeper\.env')

    $box = [pscustomobject]@{
        Root = $Sandbox; Port = $port; StubPort = $stubPort; SourceTag = $SourceTag; TargetTag = $target
        Packages = $packages; Launcher = $Launcher; App = (Join-Path $Sandbox 'cpa\cpa-usage-keeper-coworker')
        Config = (Join-Path $Sandbox 'profile\.cpa-usage-keeper-coworker'); MainDb = (Join-Path $mainHome 'app.db')
        FailFlag = (Join-Path $Sandbox 'fail-main-health'); Runs = 0
    }
    $stubPlan = Join-Path $Sandbox 'plans\stub.json'
    @{ StubPort = $stubPort; FailFlag = $box.FailFlag } | ConvertTo-Json | Set-Content -LiteralPath $stubPlan
    $null = Start-Process -FilePath (Get-Process -Id $PID).Path -NoNewWindow `
        -ArgumentList '-NoProfile', '-File', "`"$($script:RehearsalSelf)`"", '-Mode', 'Stub', '-PlanPath', "`"$stubPlan`"" `
        -RedirectStandardOutput (Join-Path $Out "stub-$stubPort.log") -RedirectStandardError (Join-Path $Out "stub-$stubPort.err")
    Wait-Rehearsal -What 'the stub' -Seconds 30 -Until {
        try { (Invoke-WebRequest -Uri "http://127.0.0.1:$stubPort/healthz" -TimeoutSec 2).StatusCode -eq 200 } catch { $false }
    }
    return $box
}

function Wait-Rehearsal {
    param([string] $What, [int] $Seconds, [scriptblock] $Until)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Until)) {
        if ((Get-Date) -ge $deadline) { throw "timed out waiting for $What" }
        Start-Sleep -Milliseconds 500
    }
}

function Start-RehearsalSession {
    param($Box, [string] $Tag, [string] $Action)
    $Box.Runs++
    $name = "$($Box.SourceTag -replace '.*-', '')-$($Box.Runs)-$Action"
    $plan = [ordered]@{
        Action = $Action; Port = $Box.Port; Sandbox = $Box.Root; Launcher = $Box.Launcher
        Zip = $Box.Packages[$Tag]; Checksum = "$($Box.Packages[$Tag]).checksums.txt"
        ProgramData = (Join-Path $Box.Root 'programdata')
        ReplaceableRoots = @((Join-Path $Box.Root 'cpa'), (Join-Path $Box.Root 'state'), $Box.Config)
        PromptLog = (Join-Path $Out "$name.prompts.jsonl")
    }
    $planFile = Join-Path $Box.Root "plans\$name.json"
    $plan | ConvertTo-Json | Set-Content -LiteralPath $planFile
    $log = Join-Path $Out "$name.log"
    $process = Start-Process -FilePath (Get-Process -Id $PID).Path -NoNewWindow -PassThru `
        -ArgumentList '-NoProfile', '-File', "`"$($script:RehearsalSelf)`"", '-Mode', 'Controller', '-PlanPath', "`"$planFile`"" `
        -RedirectStandardOutput $log -RedirectStandardError (Join-Path $Out "$name.err")
    $null = $process.Handle
    return [pscustomobject]@{ Process = $process; Log = $log; PromptLog = $plan.PromptLog; Name = $name }
}

function Invoke-RehearsalSession {
    param($Box, [string] $Tag, [string] $Action, [int] $ExitCode, [string[]] $Prompts)
    $session = Start-RehearsalSession -Box $Box -Tag $Tag -Action $Action
    $script:LastLog = $session.Log
    # The mirror gate may wait up to 600 s after a failed table before it gives its verdict.
    if (-not $session.Process.WaitForExit(780000)) {
        $session.Process.Kill($true)
        throw "$($session.Name) did not finish within 13 minutes"
    }
    $records = @(Get-Content -LiteralPath $session.PromptLog -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json })
    foreach ($record in $records) {
        Expect (-not $record.PSObject.Properties['Error']) "$($session.Name): $($record.Error)"
        Expect (-not $record.PSObject.Properties['Unavailable']) "$($session.Name): $($record.Unavailable)"
    }
    Expect ($session.Process.ExitCode -eq $ExitCode) "$($session.Name) exited $($session.Process.ExitCode), expected $ExitCode"
    $asked = @($records | ForEach-Object { $_.Kind })
    Expect (($asked -join ',') -ceq ($Prompts -join ',')) "$($session.Name) asked '$($asked -join ',')', expected '$($Prompts -join ',')'"
    $menus = @($records | Where-Object { $_.Kind -ceq 'menu' })
    return [pscustomobject]@{ Log = (Get-Content -LiteralPath $session.Log -Raw); First = $menus[0]; Last = $menus[-1] }
}

function Assert-RehearsalInstalled {
    param($Box, [string] $Tag)
    $hashes = Get-RehearsalZipHashes $Box.Packages[$Tag]
    $names = @($hashes.Keys | Where-Object { $_ -ceq 'cpa-usage-keeper.exe' -or $_ -cmatch '^coworker-deploy/(?!Manage-).*\.(ps1|exe)$' })
    Expect ($names.Count -eq 12) "$Tag has $($names.Count) installable files, expected 12"
    foreach ($name in $names) {
        $leaf = Split-Path -Leaf $name
        if ($leaf -ceq 'WinSW-x64.exe') { $leaf = 'winsw.exe' }
        $installed = Join-Path $Box.App $leaf
        Expect (Test-Path -LiteralPath $installed) "installed file $leaf is missing"
        Expect ((Get-FileHash -LiteralPath $installed).Hash.ToLowerInvariant() -ceq $hashes[$name]) "installed $leaf is not the $Tag file"
    }
}

function Test-RehearsalJournal {
    param($Box)
    return Test-Path -LiteralPath (Join-Path $Box.App 'install-journal.txt')
}

function Wait-RehearsalReady {
    param($Box)
    Wait-Rehearsal -What 'the rehearsal keeper to be ready' -Seconds 90 -Until {
        try { (Invoke-WebRequest -Uri "http://127.0.0.1:$($Box.Port)/readyz" -TimeoutSec 5).StatusCode -eq 200 } catch { $false }
    }
}

function Wait-RehearsalMirror {
    param($Box)
    Wait-RehearsalReady $Box
    $api = "http://127.0.0.1:$($Box.Port)/api/v1"
    Invoke-WebRequest -Uri "$api/auth/login" -Method Post -ContentType 'application/json' -Headers @{ 'X-CPA-Usage-Keeper-Request' = 'fetch' } `
        -Body (@{ password = $script:RehearsalPassword } | ConvertTo-Json -Compress) -SessionVariable session -TimeoutSec 15 | Out-Null
    Wait-Rehearsal -What 'every copied table to be fresh' -Seconds 180 -Until {
        $sync = (Invoke-RestMethod -Uri "$api/status" -WebSession $session -TimeoutSec 15).coworker_sync
        $tables = @($sync.tables)
        $tables.Count -gt 0 -and @($tables | Where-Object { $_.state -cne 'fresh' }).Count -eq 0
    }
}

# A consistent copy of the coworker database; Linux counts its events.
function Save-RehearsalDatabase {
    param($Box, [string] $Name)
    $output = & (Join-Path $Box.App 'cpa-usage-keeper.exe') '--backup-database' (Join-Path $Box.Config 'app.db') '--backup-output' (Join-Path $Out "$Name.db") 2>&1
    Expect ($LASTEXITCODE -eq 0) "database copy $Name failed: $output"
}

# The controller's environment file must send the keeper only to the stub.
function Assert-RehearsalEnvLoopback {
    param($Box)
    $text = Get-Content -LiteralPath (Join-Path $Box.App '.env') -Raw
    foreach ($url in [regex]::Matches($text, 'https?://[^\s''"]+')) {
        Expect ($url.Value.TrimEnd('/') -ceq "http://127.0.0.1:$($Box.StubPort)") 'the sandbox .env names an address that is not the stub'
    }
}

function Set-RehearsalMainDatabase {
    param($Box, [string] $Source)
    Stop-Service -Name $script:RehearsalName -Force
    Copy-Item -LiteralPath (Join-Path $Payload $Source) -Destination $Box.MainDb -Force
    Remove-Item -LiteralPath "$($Box.MainDb)-wal", "$($Box.MainDb)-shm" -Force -ErrorAction SilentlyContinue
    Start-Service -Name $script:RehearsalName
    Wait-RehearsalReady $Box
}

$script:InstallPrompts = @('menu', 'locations', 'continue', 'read', 'inherit', 'scope', 'scope-approve', 'window', 'model', 'key', 'password', 'password2', 'INSTALL', 'menu')
$script:UpgradePrompts = @('menu', 'UPGRADE', 'menu')
$script:RecoverPrompts = @('menu', 'RECOVER', 'menu')

function Invoke-RehearsalInstall {
    param($Box)
    $run = Invoke-RehearsalSession -Box $Box -Tag $Box.SourceTag -Action 'install' -ExitCode 0 -Prompts $script:InstallPrompts
    Assert-RehearsalInstalled $Box $Box.SourceTag
    Expect ($run.Last.State -ceq 'Running') "state after install is $($run.Last.State)"
    Assert-RehearsalEnvLoopback $Box
    Wait-RehearsalMirror $Box
    # The installed keeper keeps its interval; the upgraded one starts with this shorter one, so the
    # mirror gate's sync rounds take seconds.
    $envFile = Join-Path $Box.App '.env'
    $text = [IO.File]::ReadAllText($envFile)
    $short = [regex]::Replace($text, '(?m)^(SYNC_INTERVAL=[''"]?)60s', '${1}3s')
    Expect ($short -cne $text) 'SYNC_INTERVAL=60s not found in the installed .env'
    [IO.File]::WriteAllText($envFile, $short, [Text.UTF8Encoding]::new($false))
    Save-RehearsalDatabase $Box "$($Box.SourceTag -replace '.*-', '')-installed"
    Write-Host "PASS $($Box.SourceTag): guided install"
}

function Invoke-RehearsalSuccess {
    param($Box)
    $run = Invoke-RehearsalSession -Box $Box -Tag $Box.TargetTag -Action 'upgrade' -ExitCode 0 -Prompts $script:UpgradePrompts
    Assert-RehearsalInstalled $Box $Box.TargetTag
    Expect ($run.Log.Contains('Upgrade completed and automated checks passed.')) 'the owner is not told that the upgrade passed'
    Expect ($run.Log -cnotmatch 'WARN\s+mirror copies every table') 'the upgrade was kept without a proven mirror'
    Expect ($run.Log -cnotmatch 'WARN\s+coworker (health|readiness)') 'the upgrade reports an unhealthy keeper'
    Expect ($run.Last.State -ceq 'Running') "state after upgrade is $($run.Last.State)"
    Expect (-not (Test-RehearsalJournal $Box)) 'a journal is left after the upgrade'
    Expect ($run.Last.Actions -cnotcontains 'rollback') 'the menu offers a rollback'
    Wait-RehearsalMirror $Box
    Save-RehearsalDatabase $Box "$($Box.SourceTag -replace '.*-', '')-upgraded"
    Write-Host "PASS $($Box.SourceTag): upgrade to $($Box.TargetTag)"
}

function Invoke-RehearsalFailures {
    param($Box)
    $source = $Box.SourceTag
    $target = $Box.TargetTag

    New-Item -ItemType File -Path $Box.FailFlag | Out-Null
    $before = (Get-RehearsalService).ProcessId
    $run = Invoke-RehearsalSession -Box $Box -Tag $target -Action 'upgrade' -ExitCode 1 -Prompts $script:UpgradePrompts
    Remove-Item -LiteralPath $Box.FailFlag -Force
    Expect ((Get-RehearsalService).ProcessId -eq $before) 'a refused upgrade restarted the service'
    Expect (-not (Test-RehearsalJournal $Box)) 'a refused upgrade left a journal'
    Expect ($run.Log -cmatch 'FAIL\s+incumbent keeper health') 'the refusal does not show the Main health gate'
    Assert-RehearsalInstalled $Box $source
    Write-Host 'PASS refusal: Main health 500 changes nothing'

    $session = Start-RehearsalSession -Box $Box -Tag $target -Action 'upgrade'
    $script:LastLog = $session.Log
    $journal = Join-Path $Box.App 'install-journal.txt'
    $deadline = (Get-Date).AddSeconds(300)
    while ($true) {
        $text = ''
        try {
            $stream = [IO.FileStream]::new($journal, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
            try { $text = [IO.StreamReader]::new($stream).ReadToEnd() } finally { $stream.Dispose() }
        }
        catch [IO.IOException] { $text = '' }
        if ($text -cmatch '(?m)^phase=service-started') { break }
        Expect (-not $session.Process.HasExited) 'the upgrade ended before it could be interrupted'
        Expect ((Get-Date) -lt $deadline) 'the upgrade never reached phase=service-started'
        Start-Sleep -Milliseconds 100
    }
    $session.Process.Kill($true)
    $session.Process.WaitForExit()
    Expect (Test-RehearsalJournal $Box) 'the upgrade committed before it was interrupted'
    $run = Invoke-RehearsalSession -Box $Box -Tag $target -Action 'recover' -ExitCode 0 -Prompts $script:RecoverPrompts
    Expect ($run.First.State -ceq 'Interrupted') "state after the interruption is $($run.First.State)"
    Expect ($run.Log.Contains("Installed version: $source")) 'recovery does not name the running version'
    Assert-RehearsalInstalled $Box $source
    Wait-RehearsalReady $Box
    Save-RehearsalDatabase $Box 'recovered-interruption'
    Write-Host 'PASS interruption: Recover returns the previous version'

    Set-RehearsalMainDatabase $Box 'main-noquota.db'
    $run = Invoke-RehearsalSession -Box $Box -Tag $target -Action 'upgrade' -ExitCode 3 -Prompts $script:UpgradePrompts
    Expect ($run.Log -cmatch 'FAIL\s+mirror copies every table[^\r\n]*quota_cycles') 'the mirror gate did not fail naming quota_cycles'
    Expect ($run.Log -cnotmatch 'refused the admin login') 'the mirror gate failed on the login, not on the table'
    Expect ($run.Log.Contains('was undone')) 'the message does not say that the upgrade was undone'
    Expect (-not (Test-RehearsalJournal $Box)) 'the automatic undo left a journal'
    Assert-RehearsalInstalled $Box $source
    Wait-RehearsalReady $Box
    Save-RehearsalDatabase $Box 'undone'
    Set-RehearsalMainDatabase $Box 'main.db'
    Write-Host 'PASS forced failure: the upgrade undoes itself'

    # Readable for the recovery point, not replaceable by the script refresh.
    $held = [IO.File]::Open((Join-Path $Box.App 'Upgrade-CoworkerKeeper.ps1'), 'Open', 'Read', 'Read')
    try {
        $null = Invoke-RehearsalSession -Box $Box -Tag $target -Action 'upgrade' -ExitCode 2 -Prompts $script:UpgradePrompts
        Expect (Test-RehearsalJournal $Box) 'a failed script refresh left no journal'
        $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($script:RehearsalName)'"
        Expect ($service.State -ceq 'Stopped' -and $service.StartMode -ceq 'Disabled') "the recovery hold left the service $($service.State), $($service.StartMode)"
    }
    finally { $held.Dispose() }
    $null = Invoke-RehearsalSession -Box $Box -Tag $target -Action 'recover' -ExitCode 0 -Prompts $script:RecoverPrompts
    Assert-RehearsalInstalled $Box $source
    Wait-RehearsalReady $Box
    Save-RehearsalDatabase $Box 'recovered-refresh'
    Write-Host 'PASS script refresh failure: Recover returns the previous version'
}

# The state an older release's failed plugin hold leaves behind: an open record, the service Disabled
# but still running.
function Invoke-RehearsalCloseOut {
    param($Box)
    $filter = "Name='$($script:RehearsalName)'"
    $before = Get-CimInstance -ClassName Win32_Service -Filter $filter
    $record = Join-Path $Box.App 'plugin-hold-intent.json'
    [ordered]@{
        Schema = 3; Owner = 'plugin-hold'; ServiceName = $script:RehearsalName
        KeeperSha256 = (Get-FileHash -LiteralPath (Join-Path $Box.App 'cpa-usage-keeper.exe')).Hash.ToLowerInvariant()
        PriorStartMode = [string]$before.StartMode; PriorDelayedAutoStart = [bool]$before.DelayedAutoStart
    } | ConvertTo-Json | Set-Content -LiteralPath $record
    Set-Service -Name $script:RehearsalName -StartupType Disabled

    $null = Invoke-RehearsalSession -Box $Box -Tag $Box.TargetTag -Action 'plugin,recover-hold' -ExitCode 0 -Prompts @('menu', 'menu', 'RESUME', 'menu')
    $after = Get-CimInstance -ClassName Win32_Service -Filter $filter
    Expect ($after.State -ceq 'Running' -and $after.StartMode -ceq $before.StartMode -and $after.DelayedAutoStart -eq $before.DelayedAutoStart) "the close-out left the service $($after.State), $($after.StartMode)"
    Expect (-not (Test-Path -LiteralPath $record)) 'the close-out kept the hold record'
    Write-Host 'PASS hold record: the close-out restores the service and deletes the record'
}

function Measure-RehearsalPhase {
    param([string] $Name, [scriptblock] $Body)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try { & $Body }
    finally { Write-Host "TIME $Name $([int]$clock.Elapsed.TotalSeconds)s" }
}

function Invoke-RehearsalMain {
    if (-not $IsWindows) { throw 'the rehearsal runs only on Windows' }
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'the rehearsal needs an elevated session' }
    $sandbox = Get-RehearsalSandbox
    Measure-RehearsalPhase 'leftover check' {
        Remove-RehearsalLeftovers $sandbox
        Assert-RehearsalGone $sandbox
    }
    if ($CleanupOnly) { Write-Host 'PASS cleanup: nothing of a rehearsal is left beyond any warning above'; return 0 }

    Expect ([bool]$Payload -and [bool]$Out) '-Payload and -Out are required'
    Expect (-not (Test-RehearsalPathInside $Out $sandbox)) '-Out must lie outside the sandbox'
    New-Item -ItemType Directory -Path $Out -Force | Out-Null
    $launcher = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\scripts\Start-CoworkerDeployment.ps1'))
    Expect (Test-Path -LiteralPath $launcher) "launcher not found at $launcher"

    $before = Measure-RehearsalPhase 'live fingerprint' { Get-RehearsalFingerprint }
    $failed = $false
    $script:LastLog = ''
    $box = $null
    try {
        $box = Measure-RehearsalPhase 'sandbox and barriers' { New-RehearsalSandbox -Sandbox $sandbox -Launcher $launcher }
        Measure-RehearsalPhase 'install' { Invoke-RehearsalInstall $box }
        Measure-RehearsalPhase 'failure scenarios' { Invoke-RehearsalFailures $box }
        Measure-RehearsalPhase 'upgrade' { Invoke-RehearsalSuccess $box }
        Measure-RehearsalPhase 'hold record close-out' { Invoke-RehearsalCloseOut $box }
    }
    catch {
        $failed = $true
        Write-Host "FAIL $($_.Exception.Message)"
        Write-Host $_.ScriptStackTrace
        if ($script:LastLog -and (Test-Path -LiteralPath $script:LastLog)) {
            Write-Host "--- end of $($script:LastLog)"
            Get-Content -LiteralPath $script:LastLog -Tail 60 | ForEach-Object { Write-Host "  | $_" }
        }
    }
    finally {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try {
            Remove-RehearsalLeftovers $sandbox
            $ports = @{}
            if ($box) { $ports = @{ Port = $box.Port; StubPort = $box.StubPort } }
            Assert-RehearsalGone $sandbox @ports
            Write-Host 'PASS cleanup: service, firewall rule, processes, listeners and folders are gone; service profile gone or warned above'
        }
        catch {
            $failed = $true
            Write-Host "FAIL cleanup: $($_.Exception.Message)"
        }
        $changed = @(Compare-RehearsalFingerprint $before (Get-RehearsalFingerprint))
        if ($changed.Count -eq 0) { Write-Host "PASS live deployment unchanged ($($before.Count) facts)" }
        else {
            $failed = $true
            Write-Host "FAIL live deployment changed: $($changed -join '; ')"
        }
        Write-Host "TIME cleanup and fingerprint $([int]$clock.Elapsed.TotalSeconds)s"
    }
    return [int]$failed
}

# Dot-sourcing only defines the functions.
if ($MyInvocation.InvocationName -ne '.') {
    switch ($Mode) {
        'Inspect' { Invoke-RehearsalInspect; exit 0 }
        'Stub' { Invoke-RehearsalStub; exit 0 }
        'Controller' {
            try { Invoke-RehearsalController }
            catch { Write-Host "REHEARSAL controller stopped: $($_.Exception.Message)"; exit 90 }
        }
        default {
            try { exit (Invoke-RehearsalMain) }
            catch { Write-Host "FAIL $($_.Exception.Message)"; exit 1 }
        }
    }
}
