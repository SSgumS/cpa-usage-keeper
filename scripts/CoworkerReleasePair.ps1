#Requires -Version 7.0
<#
.SYNOPSIS
    Picks the releases of an upgrade and writes the manager's tested pair. Dot-sourced by
    scripts/release-coworker.sh and the maintenance tests; not bundled in the release ZIP.
#>

# Sortable key of a coworker beta tag, or $null for any other tag.
function Get-CoworkerBetaKey {
    param([AllowEmptyString()] [string] $Tag)
    if ($Tag -cnotmatch '^v2\.(0|[1-9]\d*)\.(0|[1-9]\d*)-coworker-beta(\d\d)$') { return $null }
    return '{0:d9}.{1:d9}.{2}' -f [int]$Matches[1], [int]$Matches[2], $Matches[3]
}

# Target is -Tag, or the beta after the newest published one. Source is the newest published coworker
# beta below the target.
function Get-CoworkerReleaseSelection {
    param(
        [Parameter(Mandatory)] [string[]] $PublishedTags,
        [string] $Tag = ''
    )
    $betas = @($PublishedTags | Where-Object { Get-CoworkerBetaKey $_ } | Sort-Object { Get-CoworkerBetaKey $_ })
    if (-not $Tag) {
        if ($betas.Count -eq 0) { throw 'there is no published coworker beta' }
        $base, $number = $betas[-1] -split '-coworker-beta'
        if ([int]$number -ge 99) { throw "$($betas[-1]) has no next beta number" }
        $Tag = '{0}-coworker-beta{1:d2}' -f $base, ([int]$number + 1)
    }
    $key = Get-CoworkerBetaKey $Tag
    if (-not $key) { throw "$Tag is not a coworker beta tag" }
    $older = @($betas | Where-Object { [string]::CompareOrdinal((Get-CoworkerBetaKey $_), $key) -lt 0 })
    if ($older.Count -eq 0) { throw "there is no published coworker beta below $Tag" }
    return [pscustomobject]@{ Source = $older[-1]; Target = $Tag }
}

# Rewrites the manager's one tested pair: both tags, and each listed file's hash as the source ZIP
# holds it. The ZIP must hold exactly the listed installable files.
function Set-CoworkerTestedReleasePair {
    param(
        [Parameter(Mandatory)] [string] $ManagerPath,
        [Parameter(Mandatory)] [string] $SourceZip,
        [Parameter(Mandatory)] [string] $SourceTag,
        [Parameter(Mandatory)] [string] $TargetTag
    )
    $hashes = @{}
    $archive = [IO.Compression.ZipFile]::OpenRead($SourceZip)
    try {
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            $name = $name.Substring($name.IndexOf('/') + 1)
            if ($name -cne 'cpa-usage-keeper.exe' -and $name -cnotmatch '^coworker-deploy/(?!Manage-)[^/]+\.(ps1|exe)$') { continue }
            $stream = $entry.Open()
            try { $hashes[$name] = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant() }
            finally { $stream.Dispose() }
        }
    }
    finally { $archive.Dispose() }

    $bytes = [IO.File]::ReadAllBytes($ManagerPath)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [IO.File]::ReadAllText($ManagerPath)
    $blocks = [regex]::Matches($text, '(?ms)^\$script:ManagerTestedReleasePairs = @\(.*?^\)')
    if ($blocks.Count -ne 1) { throw "expected one tested pair list in $ManagerPath" }
    $block = $blocks[0].Value
    $filePattern = "(?m)^(?<lead>\s*'(?<name>[^']+)'\s*=\s*')[0-9a-f]{64}'"
    $listed = @([regex]::Matches($block, $filePattern) | ForEach-Object { $_.Groups['name'].Value })
    if ([regex]::Matches($block, 'SourceInventory\s*=').Count -ne 1) { throw "expected one tested pair in $ManagerPath" }
    if ((($listed | Sort-Object) -join ',') -cne ((@($hashes.Keys) | Sort-Object) -join ',')) {
        throw "the installable files of $SourceZip differ from the ones the tested pair lists"
    }
    $block = [regex]::Replace($block, $filePattern, { param($m) $m.Groups['lead'].Value + $hashes[$m.Groups['name'].Value] + "'" })
    foreach ($field in @{ SourceTag = $SourceTag; TargetTag = $TargetTag }.GetEnumerator()) {
        $block = [regex]::Replace($block, "(?m)^(\s*$($field.Key)\s*=\s*')[^']*'", { param($m) $m.Groups[1].Value + $field.Value + "'" })
    }
    $text = $text.Remove($blocks[0].Index, $blocks[0].Length).Insert($blocks[0].Index, $block)
    [IO.File]::WriteAllText($ManagerPath, $text, [Text.UTF8Encoding]::new($bom))
}
