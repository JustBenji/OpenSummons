# OpenSummon deploy script: mirrors OpenSummon\ (or -Packaged / -SourceDir) to WoW Forever AddOns\OpenSummon\.
param(
    [string]$TargetDir = "",
    [switch]$Packaged,
    [string]$SourceDir = ""
)

$ErrorActionPreference = "Stop"

function Normalize-PathText([string]$PathValue) {
    if ($null -eq $PathValue) {
        return ""
    }
    $p = $PathValue.Trim().Replace('/', '\')
    if ($p -match '^[A-Za-z]:\\+$') {
        return $p.Substring(0, 2) + "\"
    }
    return $p.TrimEnd('\')
}

function Expand-Win32LongPath([string]$ExistingPath) {
    if (-not ("OpenSummonDeployNativePath" -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class OpenSummonDeployNativePath {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetLongPathName(string lpszShortPath, StringBuilder lpszLongPath, uint cchBuffer);

    public static string GetLongPath(string path) {
        if (string.IsNullOrEmpty(path)) {
            return path;
        }
        uint required = GetLongPathName(path, null, 0);
        if (required == 0) {
            return path;
        }
        StringBuilder sb = new StringBuilder((int)required);
        uint written = GetLongPathName(path, sb, required);
        if (written == 0 || written >= required) {
            return path;
        }
        return sb.ToString();
    }
}
"@ -ErrorAction Stop
    }
    return [OpenSummonDeployNativePath]::GetLongPath($ExistingPath)
}

function Resolve-CanonicalPath([string]$PathValue) {
    $clean = Normalize-PathText $PathValue
    if ([string]::IsNullOrWhiteSpace($clean)) {
        return ""
    }
    $unresolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($clean)
    $full = Normalize-PathText ([System.IO.Path]::GetFullPath($unresolved))

    # Walk up to the deepest existing ancestor so 8.3 short segments (e.g. FERNAN~1, PROGRA~2)
    # are expanded even when the target leaf or intermediate folders do not exist yet.
    $tail = New-Object System.Collections.Generic.Stack[string]
    $cursor = $full
    while (-not [string]::IsNullOrWhiteSpace($cursor) -and -not (Test-Path -LiteralPath $cursor)) {
        $parent = [System.IO.Path]::GetDirectoryName($cursor)
        if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $cursor, [System.StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $tail.Push([System.IO.Path]::GetFileName($cursor))
        $cursor = Normalize-PathText $parent
    }

    $expanded = $cursor
    if (-not [string]::IsNullOrWhiteSpace($cursor) -and (Test-Path -LiteralPath $cursor)) {
        $expanded = [System.IO.Path]::GetFullPath($cursor)
        if ($expanded.IndexOf('~') -ge 0) {
            try {
                $expanded = Expand-Win32LongPath $expanded
            } catch {
                # Fall back to .NET GetFullPath if P/Invoke compilation is restricted.
            }
        }
    }

    while ($tail.Count -gt 0) {
        $expanded = [System.IO.Path]::Combine($expanded, $tail.Pop())
    }
    return Normalize-PathText $expanded
}

function Test-IsSameOrChildPath([string]$Candidate, [string]$Base) {
    $c = Normalize-PathText $Candidate
    $b = Normalize-PathText $Base
    if ([string]::IsNullOrWhiteSpace($c) -or [string]::IsNullOrWhiteSpace($b)) {
        return $false
    }
    if ([string]::Equals($c, $b, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    $prefix = if ($b.EndsWith("\")) { $b } else { $b + "\" }
    return $c.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-NoReparsePointInPath([string]$PathToCheck, [string]$Label) {
    $current = Normalize-PathText $PathToCheck
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($null -ne $item) {
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to wipe $Label because path component is a symlink or directory junction (ReparsePoint): $current"
            }
        }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrWhiteSpace($parent) -or [string]::Equals($parent, $current, [System.StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $current = Normalize-PathText $parent
    }
}

$SourceDir = if ($null -eq $SourceDir) { "" } else { $SourceDir.Trim() }
$TargetDir = if ($null -eq $TargetDir) { "" } else { $TargetDir.Trim() }

$HasExplicitSourceDir = -not [string]::IsNullOrWhiteSpace($SourceDir)
if ($Packaged -and $HasExplicitSourceDir) {
    throw "Cannot combine -Packaged and -SourceDir. Pass either -Packaged (uses dist\OpenSummon) or -SourceDir <path>."
}

$RepoRoot = Resolve-CanonicalPath (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).ProviderPath
$DefaultPackagedDir = Normalize-PathText (Join-Path $RepoRoot "dist\OpenSummon")
if ($HasExplicitSourceDir) {
    $SourceDir = Normalize-PathText $SourceDir
} elseif ($Packaged) {
    $SourceDir = $DefaultPackagedDir
} else {
    $SourceDir = Normalize-PathText (Join-Path $RepoRoot "OpenSummon")
}

if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
    if ($Packaged -and [string]::Equals($SourceDir, $DefaultPackagedDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Packaged source folder missing: $SourceDir. Run 'python scripts/package_addon.py' first."
    }
    throw "Source folder missing: $SourceDir"
}
$SourceDir = Resolve-CanonicalPath (Resolve-Path -LiteralPath $SourceDir).ProviderPath

$TocPath = Join-Path $SourceDir "OpenSummon.toc"
$BindingsSrc = Join-Path $SourceDir "Bindings.xml"
$MediaSrc = Join-Path $SourceDir "Media"

if ([string]::IsNullOrWhiteSpace($TargetDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:WOW_FOREVER_ADDONS)) {
        $addonsRoot = Normalize-PathText $env:WOW_FOREVER_ADDONS
        $TargetDir = Join-Path $addonsRoot "OpenSummon"
    } else {
        $TargetDir = "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\OpenSummon"
    }
}
$CanonicalTarget = Resolve-CanonicalPath $TargetDir

# Hard containment guards: reject TargetDir equal to, ancestor of, or descendant of RepoRoot or SourceDir
if ((Test-IsSameOrChildPath $CanonicalTarget $RepoRoot) -or (Test-IsSameOrChildPath $RepoRoot $CanonicalTarget)) {
    throw "TargetDir cannot equal, be an ancestor of, or be a descendant of the OpenSummon repository root ($RepoRoot): $CanonicalTarget"
}
if ((Test-IsSameOrChildPath $CanonicalTarget $SourceDir) -or (Test-IsSameOrChildPath $SourceDir $CanonicalTarget)) {
    throw "SourceDir ($SourceDir) and TargetDir ($CanonicalTarget) must not be identical or nested."
}

$AddOnsParent = Split-Path -Parent $CanonicalTarget
if ([string]::IsNullOrWhiteSpace($AddOnsParent) -or -not (Test-Path -LiteralPath $AddOnsParent -PathType Container)) {
    throw "WoW Forever AddOns folder not found: $AddOnsParent. Pass -TargetDir `"<WoW>\_forever_\Interface\AddOns\OpenSummon`" or set `$env:WOW_FOREVER_ADDONS."
}
$TargetLeaf = Split-Path -Leaf $CanonicalTarget
if ($TargetLeaf -ne "OpenSummon") {
    throw "TargetDir must end with \OpenSummon to avoid deleting unrelated files: $CanonicalTarget"
}

$ResolvedParent = Resolve-CanonicalPath (Resolve-Path -LiteralPath $AddOnsParent).ProviderPath
$TargetDir = Resolve-CanonicalPath (Join-Path $ResolvedParent $TargetLeaf)

if ((Test-IsSameOrChildPath $TargetDir $RepoRoot) -or (Test-IsSameOrChildPath $RepoRoot $TargetDir)) {
    throw "TargetDir cannot equal, be an ancestor of, or be a descendant of the OpenSummon repository root ($RepoRoot): $TargetDir"
}
if ((Test-IsSameOrChildPath $TargetDir $SourceDir) -or (Test-IsSameOrChildPath $SourceDir $TargetDir)) {
    throw "SourceDir ($SourceDir) and TargetDir ($TargetDir) must not be identical or nested."
}
if (Test-Path -LiteralPath (Join-Path $TargetDir ".git")) {
    throw "Refusing to wipe a Git repository: $TargetDir"
}

# Reject junctions/symlinks on TargetDir or any parent, regular files at TargetDir, or nested reparse points
Assert-NoReparsePointInPath -PathToCheck $TargetDir -Label "TargetDir"
if (Test-Path -LiteralPath $TargetDir) {
    if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) {
        throw "TargetDir exists and is not a directory: $TargetDir"
    }
    $scanQueue = New-Object System.Collections.Generic.Queue[string]
    $scanQueue.Enqueue($TargetDir)
    while ($scanQueue.Count -gt 0) {
        $dir = $scanQueue.Dequeue()
        foreach ($child in @(Get-ChildItem -LiteralPath $dir -Force)) {
            if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to wipe TargetDir because it contains a symlink or directory junction (ReparsePoint): $($child.FullName)"
            }
            if ($child.PSIsContainer) {
                $scanQueue.Enqueue($child.FullName)
            }
        }
    }
}

# Verify OpenSummon.toc, Bindings.xml, 20 unique .lua files, and Media\*.tga before deleting target
if (-not (Test-Path -LiteralPath $TocPath -PathType Leaf)) {
    throw "TOC file missing: $TocPath"
}
if (-not (Test-Path -LiteralPath $BindingsSrc -PathType Leaf)) {
    throw "Bindings.xml missing: $BindingsSrc"
}
$TocItem = Get-Item -LiteralPath $TocPath
if ($TocItem.Length -le 0) {
    throw "Empty TOC file in source: $TocPath"
}
$BindingsItem = Get-Item -LiteralPath $BindingsSrc
if ($BindingsItem.Length -le 0) {
    throw "Empty Bindings.xml in source: $BindingsSrc"
}

$TocEntries = @(Get-Content -LiteralPath $TocPath | Where-Object {
    -not [string]::IsNullOrWhiteSpace($_) -and -not $_.TrimStart().StartsWith("#")
} | ForEach-Object { $_.Trim() })

$SeenToc = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
$TocLuaFiles = New-Object System.Collections.Generic.List[string]
foreach ($entry in $TocEntries) {
    if ($entry -cnotmatch '\.lua$') {
        throw "Non-.lua entry found in $TocPath (only lowercase .lua files are allowed): $entry"
    }
    $normRel = $entry.Replace('/', '\')
    if (-not $SeenToc.Add($normRel)) {
        throw "Duplicate TOC entry found in $TocPath`: $entry"
    }
    $TocLuaFiles.Add($normRel)
}
if ($TocLuaFiles.Count -ne 20) {
    throw "Expected 20 unique TOC-listed .lua files in $TocPath, found $($TocLuaFiles.Count)"
}

$ExpectedLuaSizes = @{}
foreach ($rel in $TocLuaFiles) {
    $srcFile = Join-Path $SourceDir $rel
    if (-not (Test-Path -LiteralPath $srcFile -PathType Leaf)) {
        throw "Missing TOC-listed source file: $srcFile"
    }
    $resolvedSrcFile = Resolve-CanonicalPath (Resolve-Path -LiteralPath $srcFile).ProviderPath
    if (-not (Test-IsSameOrChildPath $resolvedSrcFile $SourceDir)) {
        throw "TOC entry resolves outside SourceDir: $rel"
    }
    $srcLen = (Get-Item -LiteralPath $srcFile).Length
    if ($srcLen -le 0) {
        throw "Empty Lua file in source: $srcFile"
    }
    $ExpectedLuaSizes[$rel] = $srcLen
}

$SourceLuaFiles = @(Get-ChildItem -LiteralPath $SourceDir -Filter "*.lua" -Recurse -File)
if ($SourceLuaFiles.Count -ne 20) {
    throw "Expected 20 .lua files under $SourceDir, found $($SourceLuaFiles.Count)"
}

if (-not (Test-Path -LiteralPath $MediaSrc -PathType Container)) {
    throw "Media folder missing: $MediaSrc"
}
$MediaFiles = @(Get-ChildItem -LiteralPath $MediaSrc -Filter "*.tga" -File | Sort-Object Name)
if ($MediaFiles.Count -eq 0) {
    throw "No Media\*.tga textures found in: $MediaSrc"
}
foreach ($mf in $MediaFiles) {
    if ($mf.Length -le 0) {
        throw "Empty Media texture in source: $($mf.FullName)"
    }
}

# Ensure clean target mirror (strictly inside AddOns\OpenSummon)
if (Test-Path -LiteralPath $TargetDir -PathType Container) {
    foreach ($entry in @(Get-ChildItem -LiteralPath $TargetDir -Force)) {
        Remove-Item -LiteralPath $entry.FullName -Recurse -Force
    }
} else {
    [System.IO.Directory]::CreateDirectory($TargetDir) | Out-Null
}

foreach ($entry in @(Get-ChildItem -LiteralPath $SourceDir)) {
    Copy-Item -LiteralPath $entry.FullName -Destination $TargetDir -Recurse -Force
}

# Verify OpenSummon.toc, all TOC-listed .lua files, Bindings.xml, and Media\*.tga
$CodeBytes = 0
$VerifiedLua = 0
foreach ($rel in $TocLuaFiles) {
    $dstFile = Join-Path $TargetDir $rel
    if (-not (Test-Path -LiteralPath $dstFile -PathType Leaf)) {
        throw "Deploy verification failed, missing Lua file: $dstFile"
    }
    $dstLen = (Get-Item -LiteralPath $dstFile).Length
    $expectedLen = $ExpectedLuaSizes[$rel]
    if ($dstLen -ne $expectedLen -or $dstLen -le 0) {
        throw "Deploy verification failed, size mismatch for ${rel}: expected $expectedLen, got $dstLen"
    }
    $CodeBytes += $dstLen
    $VerifiedLua++
}

$DstToc = Join-Path $TargetDir "OpenSummon.toc"
$DstBindings = Join-Path $TargetDir "Bindings.xml"
if (-not (Test-Path -LiteralPath $DstToc -PathType Leaf)) {
    throw "Deploy verification failed, missing: $DstToc"
}
if (-not (Test-Path -LiteralPath $DstBindings -PathType Leaf)) {
    throw "Deploy verification failed, missing: $DstBindings"
}
$dstTocLen = (Get-Item -LiteralPath $DstToc).Length
if ($dstTocLen -ne $TocItem.Length -or $dstTocLen -le 0) {
    throw "Deploy verification failed, size mismatch for OpenSummon.toc: expected $($TocItem.Length), got $dstTocLen"
}
$dstBindingsLen = (Get-Item -LiteralPath $DstBindings).Length
if ($dstBindingsLen -ne $BindingsItem.Length -or $dstBindingsLen -le 0) {
    throw "Deploy verification failed, size mismatch for Bindings.xml: expected $($BindingsItem.Length), got $dstBindingsLen"
}
$CodeBytes += $dstTocLen + $dstBindingsLen

$MediaBytes = 0
$VerifiedMedia = 0
foreach ($mf in $MediaFiles) {
    $dstMedia = Join-Path (Join-Path $TargetDir "Media") $mf.Name
    if (-not (Test-Path -LiteralPath $dstMedia -PathType Leaf)) {
        throw "Deploy verification failed, missing Media asset: $dstMedia"
    }
    $dstLen = (Get-Item -LiteralPath $dstMedia).Length
    if ($dstLen -ne $mf.Length -or $dstLen -le 0) {
        throw "Deploy verification failed, size mismatch for Media\$($mf.Name): expected $($mf.Length), got $dstLen"
    }
    $MediaBytes += $dstLen
    $VerifiedMedia++
}

Write-Host "Deployed OpenSummon cleanly to: $TargetDir"
Write-Host "Source: $SourceDir"
Write-Host "Verified Lua+TOC+Bindings: $VerifiedLua Lua files | $CodeBytes bytes ($([Math]::Round($CodeBytes / 1024, 1)) KB)"
Write-Host "Verified Media\*.tga: $VerifiedMedia textures | $MediaBytes bytes ($([Math]::Round($MediaBytes / 1024, 1)) KB)"
