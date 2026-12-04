#Requires -Version 7
<#
.SYNOPSIS
Builds the pinned Magpie oracle used by the differential parity harness.

.DESCRIPTION
Verifies the Magpie checkout is at the agreed commit, builds the terminal
(nogui) binary with the pinned Go toolchain, and writes build evidence to
zig/.oracle/manifest.txt. The oracle is test-only: it never serves production
traffic and never reads the user's ~/.config/magpie.

The Go toolchain is resolved in this order:
  1. -Go <path>
  2. $env:CAB_GO
  3. go on PATH (must be >= 1.26.8)
  4. $env:LOCALAPPDATA\cab-tools\go1.26.8\go\bin\go.exe

.PARAMETER MagpieDir
Magpie checkout. Default: $env:CAB_MAGPIE_SRC, else the `magpie` sibling of
this repository (..\..\..\magpie from zig/scripts).

.PARAMETER Pin
Required git commit. Default: fd47b45cd1ed5a404c950ac84e6608194a7e1083.

.PARAMETER OutDir
Where magpie-oracle.exe and manifest.txt go. Default: zig/.oracle.
#>
[CmdletBinding()]
param(
    [string]$MagpieDir = "",
    [string]$Go = "",
    [string]$Pin = "fd47b45cd1ed5a404c950ac84e6608194a7e1083",
    [string]$OutDir = "",
    [switch]$AllowDirty
)

$ErrorActionPreference = "Stop"

function Resolve-MagpieDir {
    param([string]$Value)
    if ($Value) { return (Resolve-Path -LiteralPath $Value).Path }
    if ($env:CAB_MAGPIE_SRC) { return (Resolve-Path -LiteralPath $env:CAB_MAGPIE_SRC).Path }
    $sibling = Join-Path (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..\..\..")).Path "magpie"
    if (Test-Path -LiteralPath $sibling) { return (Resolve-Path -LiteralPath $sibling).Path }
    throw "Magpie checkout not found; pass -MagpieDir or set CAB_MAGPIE_SRC"
}

function Get-GoVersion {
    param([string]$GoExe)
    $line = (& $GoExe version 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "cannot run Go at $GoExe : $line" }
    if ($line -notmatch 'go version go(\d+\.\d+\.\d+)') {
        throw "unexpected go version output: $line"
    }
    return @{ Text = $line; Version = [version]$Matches[1] }
}

function Resolve-Go {
    param([string]$Value)
    $candidates = @()
    if ($Value) { $candidates += $Value }
    elseif ($env:CAB_GO) { $candidates += $env:CAB_GO }
    $onPath = Get-Command go -ErrorAction SilentlyContinue
    if ($onPath) { $candidates += $onPath.Source }
    $candidates += (Join-Path $env:LOCALAPPDATA "cab-tools\go1.26.8\go\bin\go.exe")

    $minimum = [version]"1.26.8"
    foreach ($candidate in $candidates) {
        if (-not $candidate -or -not (Test-Path -LiteralPath $candidate)) { continue }
        $info = Get-GoVersion -GoExe $candidate
        if ($info.Version -lt $minimum) { continue }
        return @{ Path = (Resolve-Path -LiteralPath $candidate).Path; Text = $info.Text }
    }
    throw "Go >= 1.26.8 not found. Download go1.26.8.windows-amd64.zip from https://go.dev/dl/ and extract it to $env:LOCALAPPDATA\cab-tools\go1.26.8, or pass -Go <path>."
}

$magpie = Resolve-MagpieDir -Value $MagpieDir
$goInfo = Resolve-Go -Value $Go
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot "..\.oracle" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$exe = Join-Path $OutDir "magpie-oracle.exe"

# Pin and tree state: the oracle must be the exact commit the plan names.
$head = (& git -C $magpie rev-parse HEAD | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { throw "git rev-parse failed in $magpie" }
if ($head -ne $Pin) {
    throw "Magpie checkout is at $head, expected pin $Pin. Check out the pin before building the oracle."
}
$dirty = (& git -C $magpie status --porcelain --untracked-files=no | Out-String).Trim()
if ($dirty -and -not $AllowDirty) {
    throw "Magpie checkout has tracked changes; the oracle would not be the pin. Commit/stash them or pass -AllowDirty.`n$dirty"
}

$shortPin = $Pin.Substring(0, 8)
$version = "oracle-$shortPin"

$oldCgo = $env:CGO_ENABLED
$oldToolchain = $env:GOTOOLCHAIN
$oldGoFlags = $env:GOFLAGS
try {
    $env:GOTOOLCHAIN = "local"
    $env:CGO_ENABLED = "0"
    $env:GOFLAGS = ""
    Push-Location -LiteralPath $magpie
    try {
        Write-Host "go: $($goInfo.Text)"
        Write-Host "magpie: $magpie @ $shortPin"
        & $goInfo.Path mod download
        if ($LASTEXITCODE -ne 0) { throw "go mod download failed with exit $LASTEXITCODE" }
        & $goInfo.Path build -tags "nogui grpcnotrace" -trimpath -buildvcs=false `
            -ldflags "-s -w -X main.version=$version" -o $exe .
        if ($LASTEXITCODE -ne 0) { throw "go build failed with exit $LASTEXITCODE" }
    }
    finally {
        Pop-Location
    }
}
finally {
    $env:CGO_ENABLED = $oldCgo
    $env:GOTOOLCHAIN = $oldToolchain
    $env:GOFLAGS = $oldGoFlags
}

$reported = (& $exe --version | Out-String).Trim()
$moduleInfo = (& $goInfo.Path version -m $exe | Out-String).Trim()
$hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()

$manifest = @(
    "magpie-oracle",
    "pin=$Pin",
    "built=$(Get-Date -Format o)",
    "go=$($goInfo.Text)",
    "version=$reported",
    "sha256=$hash",
    "",
    "go version -m:",
    $moduleInfo,
    ""
) -join "`n"
Set-Content -LiteralPath (Join-Path $OutDir "manifest.txt") -Value $manifest -Encoding utf8

Write-Host "oracle: $exe"
Write-Host "version: $reported"
Write-Host "sha256: $hash"
Write-Host "manifest: $(Join-Path $OutDir 'manifest.txt')"
