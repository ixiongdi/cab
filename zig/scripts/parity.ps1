#Requires -Version 7
<#
.SYNOPSIS
Runs the differential parity suite: pinned Magpie oracle vs cabz vs a
deterministic upstream stub, in an isolated sandbox.

.DESCRIPTION
Starts three processes, each on a free 13000+ port:
  - zig/tools/upstream_stub.py (upstream fixture server)
  - zig/.oracle/magpie-oracle.exe in a portable sandbox (data/ beside the exe)
  - cabz in drop-in Magpie mode against a copy of the same data files
    (`-CabzMode legacy` switches to the old --config mode)

Then runs zig/tools/parity_driver.py, which normalizes responses and the
upstream requests each gateway made, and reports the first difference per
case. Never touches ~/.config/magpie, ~/.cabz, or the live Magpie on 3425.

.PARAMETER Suite
Case file under zig/parity/cases (default: core).

.PARAMETER Filter
Only run cases whose name contains this text.

.PARAMETER CabzMode
magpie (default, --data-dir) or legacy (--config).

.PARAMETER CabzExe
cabz binary. Default: zig/zig-out/bin/cabz.exe (built with `zig build`).

.PARAMETER CaptureOnly
Record both sides' responses without failing on differences.

.PARAMETER CaptureFiles
Copy each gateway's data directory into the report directory after the run.

.PARAMETER KeepSandbox
Keep the temporary sandbox even when the suite passes.
#>
[CmdletBinding()]
param(
    [string]$Suite = "core",
    [string]$Filter = "",
    [ValidateSet("magpie", "legacy")]
    [string]$CabzMode = "magpie",
    [string]$CabzExe = "",
    [switch]$CaptureOnly,
    [switch]$CaptureFiles,
    [switch]$KeepSandbox
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..\..")).Path
$zigDir = Join-Path $repoRoot "zig"
$oracleExe = Join-Path $zigDir ".oracle\magpie-oracle.exe"
$stubPy = Join-Path $zigDir "tools\upstream_stub.py"
$driverPy = Join-Path $zigDir "tools\parity_driver.py"
$fixturesDir = Join-Path $zigDir "parity\fixtures"
$casesFile = Join-Path $zigDir "parity\cases\$Suite.json"
$python = (Get-Command python -ErrorAction SilentlyContinue).Source

if (-not $python) { throw "python not found on PATH" }
if (-not (Test-Path -LiteralPath $oracleExe)) {
    throw "oracle not built; run zig/scripts/go-oracle.ps1 first"
}
if (-not (Test-Path -LiteralPath $casesFile)) {
    throw "case file not found: $casesFile"
}
if (-not $CabzExe) {
    $CabzExe = Join-Path $zigDir "zig-out\bin\cabz.exe"
    Push-Location -LiteralPath $zigDir
    try {
        & zig build
        if ($LASTEXITCODE -ne 0) { throw "zig build failed with exit $LASTEXITCODE" }
    }
    finally {
        Pop-Location
    }
}
$CabzExe = (Resolve-Path -LiteralPath $CabzExe).Path

function Get-FreePort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port }
    finally { $listener.Stop() }
}

function Wait-Http {
    param([string]$Url, [string]$Needle, [int]$Seconds = 30)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2
            if ($response.StatusCode -eq 200 -and $response.Content.Contains($Needle)) { return $true }
        }
        catch { }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Quote-Arg {
    param([string]$Value)
    return '"' + $Value.Replace('"', '\"') + '"'
}

$sandboxName = "cabz-parity-" + (Get-Date -Format "yyyyMMdd-HHmmss") + "-" + $PID
$sandbox = Join-Path $env:TEMP $sandboxName
$dataDir = Join-Path $sandbox "data"
$reportDir = Join-Path $zigDir "parity\out\$sandboxName"
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
New-Item -ItemType Directory -Force -Path $reportDir | Out-Null

$stub = $null
$oracle = $null
$cabz = $null
$savedEnv = @{
    MAGPIE_ADDR = $env:MAGPIE_ADDR
    MAGPIE_NO_ACCOUNTS = $env:MAGPIE_NO_ACCOUNTS
    MAGPIE_PARTNERS = $env:MAGPIE_PARTNERS
    XDG_CONFIG_HOME = $env:XDG_CONFIG_HOME
    XDG_CACHE_HOME = $env:XDG_CACHE_HOME
}
$failed = $true

try {
    Copy-Item -LiteralPath $oracleExe -Destination (Join-Path $sandbox "magpie.exe")
    Set-Content -LiteralPath (Join-Path $sandbox ".portable") -Value "portable" -NoNewline
    Copy-Item -LiteralPath (Join-Path $fixturesDir "sandbox\caller-keys.json") -Destination (Join-Path $dataDir "caller-keys.json")

    # 1. Upstream stub.
    $stubPortFile = Join-Path $sandbox "stub.port"
    $stubArgs = @(
        (Quote-Arg $stubPy)
        "--fixtures", (Quote-Arg (Join-Path $fixturesDir "upstream"))
        "--log", (Quote-Arg (Join-Path $sandbox "stub.log"))
        "--ready-file", (Quote-Arg $stubPortFile)
    ) -join " "
    $stub = Start-Process -FilePath $python -ArgumentList $stubArgs -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $sandbox "stub.out") `
        -RedirectStandardError (Join-Path $sandbox "stub.err")
    $deadline = (Get-Date).AddSeconds(20)
    while (-not (Test-Path -LiteralPath $stubPortFile)) {
        if ((Get-Date) -gt $deadline) { throw "stub did not become ready; see $sandbox\stub.err" }
        if ($stub.HasExited) { throw "stub exited; see $sandbox\stub.err" }
        Start-Sleep -Milliseconds 100
    }
    $stubPort = [int]((Get-Content -LiteralPath $stubPortFile -Raw).Trim() -replace "STUB_PORT=", "")
    $stubUrl = "http://127.0.0.1:$stubPort"

    # 2. Seed both gateways against the same stub.
    $providers = (Get-Content -LiteralPath (Join-Path $fixturesDir "sandbox\providers.json.tmpl") -Raw).Replace("{{STUB_URL}}", $stubUrl)
    Set-Content -LiteralPath (Join-Path $dataDir "providers.json") -Value $providers -Encoding utf8

    # cabz gets a copy, so the oracle's admin writes (which the core suite
    # exercises) never leak into cabz's reads.
    $cabzDataDir = Join-Path $sandbox "data-cabz"
    New-Item -ItemType Directory -Force -Path $cabzDataDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $dataDir "providers.json") -Destination (Join-Path $cabzDataDir "providers.json")
    Copy-Item -LiteralPath (Join-Path $dataDir "caller-keys.json") -Destination (Join-Path $cabzDataDir "caller-keys.json")

    $sandboxJson = $sandbox.Replace('\', '/')
    $cabzConfig = (Get-Content -LiteralPath (Join-Path $fixturesDir "sandbox\cabz-config.json.tmpl") -Raw)
    $cabzConfig = $cabzConfig.Replace("{{STUB_URL}}", $stubUrl).Replace("{{SANDBOX}}", $sandboxJson)
    $cabzConfigPath = Join-Path $sandbox "cabz-config.json"
    Set-Content -LiteralPath $cabzConfigPath -Value $cabzConfig -Encoding utf8

    $oraclePort = Get-FreePort
    $cabzPort = Get-FreePort
    while ($cabzPort -eq $oraclePort) { $cabzPort = Get-FreePort }

    # 3. Oracle (portable sandbox, loopback only, no account discovery).
    $env:MAGPIE_ADDR = "127.0.0.1:$oraclePort"
    $env:MAGPIE_NO_ACCOUNTS = "1"
    # The partner list is fetched from usemagpie.ai. It is not part of the
    # port (partners are plugin-market data, `parity/matrix.md`), and the
    # async fetch makes the oracle's preset list change mid-run (71 rows
    # before it lands, 77 after), so parity runs keep it off.
    $env:MAGPIE_PARTNERS = "off"
    Remove-Item Env:XDG_CONFIG_HOME -ErrorAction SilentlyContinue
    Remove-Item Env:XDG_CACHE_HOME -ErrorAction SilentlyContinue
    $oracle = Start-Process -FilePath (Join-Path $sandbox "magpie.exe") -ArgumentList "serve" `
        -WorkingDirectory $sandbox -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $sandbox "oracle.out") `
        -RedirectStandardError (Join-Path $sandbox "oracle.err")

    # 4. cabz: drop-in Magpie mode against the copied data files, or the
    # legacy --config mode on request.
    if ($CabzMode -eq "magpie") {
        $env:MAGPIE_ADDR = "127.0.0.1:$cabzPort"
        $cabz = Start-Process -FilePath $CabzExe -ArgumentList @("--data-dir", (Quote-Arg $cabzDataDir), "serve") `
            -WorkingDirectory $sandbox -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $sandbox "cabz.out") `
            -RedirectStandardError (Join-Path $sandbox "cabz.err")
    }
    else {
        $cabz = Start-Process -FilePath $CabzExe -ArgumentList @("--config", (Quote-Arg $cabzConfigPath), "--port", $cabzPort) `
            -WorkingDirectory $sandbox -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $sandbox "cabz.out") `
            -RedirectStandardError (Join-Path $sandbox "cabz.err")
    }

    if (-not (Wait-Http -Url "http://127.0.0.1:$oraclePort/" -Needle '"magpie"' -Seconds 45)) {
        throw "oracle did not answer GET /; see $sandbox\oracle.err"
    }
    $cabzProbe = if ($CabzMode -eq "magpie") { "http://127.0.0.1:$cabzPort/" } else { "http://127.0.0.1:$cabzPort/health" }
    $cabzNeedle = if ($CabzMode -eq "magpie") { '"magpie"' } else { 'ok' }
    if (-not (Wait-Http -Url $cabzProbe -Needle $cabzNeedle -Seconds 45)) {
        throw "cabz did not answer $cabzProbe; see $sandbox\cabz.err"
    }

    # 5. Differential run.
    $driverArgs = @(
        $driverPy,
        "--cases", $casesFile,
        "--oracle", "http://127.0.0.1:$oraclePort",
        "--cabz", "http://127.0.0.1:$cabzPort",
        "--stub-log", (Join-Path $sandbox "stub.log"),
        "--out", $reportDir,
        "--gateway-key", "sk-magpie-parity-admin"
    )
    if ($Filter) { $driverArgs += @("--filter", $Filter) }
    if ($CaptureOnly) { $driverArgs += "--capture-only" }
    & $python @driverArgs
    $driverExit = $LASTEXITCODE

    if ($CaptureFiles) {
        Copy-Item -LiteralPath $dataDir -Destination (Join-Path $reportDir "oracle-data") -Recurse -Force
        Copy-Item -LiteralPath (Join-Path $sandbox "cabz-logs") -Destination (Join-Path $reportDir "cabz-logs") -Recurse -Force -ErrorAction SilentlyContinue
        Copy-Item -LiteralPath (Join-Path $sandbox "cabz-affinity.json") -Destination $reportDir -Force -ErrorAction SilentlyContinue
    }

    $failed = $driverExit -ne 0
}
finally {
    foreach ($process in @($cabz, $oracle, $stub)) {
        if ($null -ne $process) {
            try {
                if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force }
            }
            catch { }
        }
    }
    $env:MAGPIE_ADDR = $savedEnv.MAGPIE_ADDR
    $env:MAGPIE_NO_ACCOUNTS = $savedEnv.MAGPIE_NO_ACCOUNTS
    if ($null -eq $savedEnv.MAGPIE_PARTNERS) { Remove-Item Env:MAGPIE_PARTNERS -ErrorAction SilentlyContinue }
    else { $env:MAGPIE_PARTNERS = $savedEnv.MAGPIE_PARTNERS }
    if ($null -eq $savedEnv.XDG_CONFIG_HOME) { Remove-Item Env:XDG_CONFIG_HOME -ErrorAction SilentlyContinue }
    else { $env:XDG_CONFIG_HOME = $savedEnv.XDG_CONFIG_HOME }
    if ($null -eq $savedEnv.XDG_CACHE_HOME) { Remove-Item Env:XDG_CACHE_HOME -ErrorAction SilentlyContinue }
    else { $env:XDG_CACHE_HOME = $savedEnv.XDG_CACHE_HOME }

    Write-Host "sandbox: $sandbox"
    if (-not $failed -and -not $KeepSandbox) {
        Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
    }
    else {
        Write-Host "evidence kept: $sandbox"
    }
}

if ($failed) { exit 1 }
exit 0
