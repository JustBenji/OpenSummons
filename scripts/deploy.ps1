# OpenSummon deploy script: mirrors OpenSummon\ (or -Packaged / -SourceDir) to WoW Forever AddOns\OpenSummon\.
param(
    [string]$TargetDir = "",
    [switch]$Packaged,
    [string]$SourceDir = ""
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$DefaultPackagedDir = Join-Path $RepoRoot "dist\OpenSummon"
if (-not [string]::IsNullOrWhiteSpace($SourceDir)) {
    $SourceDir = $SourceDir.TrimEnd('\', '/')
} elseif ($Packaged) {
    $SourceDir = $DefaultPackagedDir
} else {
    $SourceDir = Join-Path $RepoRoot "OpenSummon"
}

if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
    if ($Packaged -and $SourceDir -eq $DefaultPackagedDir) {
        throw "Packaged source folder missing: $SourceDir. Run 'python scripts/package_addon.py' first."
    }
    throw "Source folder missing: $SourceDir"
}
$SourceDir = (Resolve-Path -LiteralPath $SourceDir).Path.TrimEnd('\', '/')

$TocPath = Join-Path $SourceDir "OpenSummon.toc"
$BindingsSrc = Join-Path $SourceDir "Bindings.xml"
$MediaSrc = Join-Path $SourceDir "Media"

if ([string]::IsNullOrWhiteSpace($TargetDir)) {
    if (-not [string]::IsNullOrWhiteSpace($env:WOW_FOREVER_ADDONS)) {
        $TargetDir = Join-Path $env:WOW_FOREVER_ADDONS "OpenSummon"
    } else {
        $TargetDir = "C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\OpenSummon"
    }
}
$TargetDir = $TargetDir.TrimEnd('\', '/')

if (-not (Test-Path -LiteralPath $TocPath -PathType Leaf)) {
    throw "TOC file missing: $TocPath"
}
if (-not (Test-Path -LiteralPath $BindingsSrc -PathType Leaf)) {
    throw "Bindings.xml missing: $BindingsSrc"
}

$AddOnsParent = Split-Path -Parent $TargetDir
if ([string]::IsNullOrWhiteSpace($AddOnsParent) -or -not (Test-Path -LiteralPath $AddOnsParent -PathType Container)) {
    throw "WoW Forever AddOns folder not found: $AddOnsParent. Pass -TargetDir `"<WoW>\_forever_\Interface\AddOns\OpenSummon`" or set `$env:WOW_FOREVER_ADDONS."
}
if ((Split-Path -Leaf $TargetDir) -ne "OpenSummon") {
    throw "TargetDir must end with \OpenSummon to avoid deleting unrelated files: $TargetDir"
}
if ((Test-Path -LiteralPath $TargetDir) -and [string]::Equals((Resolve-Path -LiteralPath $TargetDir).Path.TrimEnd('\', '/'), $SourceDir, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "SourceDir and TargetDir resolve to the same folder: $SourceDir"
}

# Parse Lua file list from .toc and verify OpenSummon.toc, 20 .lua files, Bindings.xml, and Media\*.tga before deleting target
$TocFiles = @(Get-Content -LiteralPath $TocPath | Where-Object {
    -not [string]::IsNullOrWhiteSpace($_) -and -not $_.TrimStart().StartsWith("#")
} | ForEach-Object { $_.Trim() })

$TocLuaFiles = @($TocFiles | Where-Object { $_ -match '\.lua$' })
if ($TocLuaFiles.Count -ne 20) {
    throw "Expected 20 TOC-listed .lua files in $TocPath, found $($TocLuaFiles.Count)"
}

foreach ($rel in $TocFiles) {
    $srcFile = Join-Path $SourceDir $rel
    if (-not (Test-Path -LiteralPath $srcFile -PathType Leaf)) {
        throw "Missing TOC-listed source file: $srcFile"
    }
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
if (Test-Path -LiteralPath $TargetDir) {
    Get-ChildItem -LiteralPath $TargetDir -Force | Remove-Item -Recurse -Force
} else {
    New-Item -ItemType Directory -Path $TargetDir | Out-Null
}

Copy-Item -Path (Join-Path $SourceDir "*") -Destination $TargetDir -Recurse -Force

# Verify OpenSummon.toc, all TOC-listed .lua files, Bindings.xml, and Media\*.tga
$CodeBytes = 0
$VerifiedLua = 0
foreach ($rel in $TocFiles) {
    $dstFile = Join-Path $TargetDir $rel
    if (-not (Test-Path $dstFile)) {
        throw "Deploy verification failed, missing Lua file: $dstFile"
    }
    $CodeBytes += (Get-Item $dstFile).Length
    $VerifiedLua++
}

$DstToc = Join-Path $TargetDir "OpenSummon.toc"
$DstBindings = Join-Path $TargetDir "Bindings.xml"
if (-not (Test-Path $DstToc)) { throw "Deploy verification failed, missing: $DstToc" }
if (-not (Test-Path $DstBindings)) { throw "Deploy verification failed, missing: $DstBindings" }
$CodeBytes += (Get-Item $DstToc).Length + (Get-Item $DstBindings).Length

$MediaBytes = 0
$VerifiedMedia = 0
foreach ($mf in $MediaFiles) {
    $dstMedia = Join-Path (Join-Path $TargetDir "Media") $mf.Name
    if (-not (Test-Path $dstMedia)) {
        throw "Deploy verification failed, missing Media asset: $dstMedia"
    }
    $dstLen = (Get-Item $dstMedia).Length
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
