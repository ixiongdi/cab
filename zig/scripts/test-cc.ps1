# Real Claude Code headless smoke test for cabz.
#
# Two modes:
#   -MagpieHome <sandbox>  the drop-in Magpie gateway: address from MAGPIE_ADDR
#                          or <sandbox>/settings.json (default 3425), token from
#                          caller-keys.json (an enabled key) or an unmanaged
#                          loopback token; health probe GET / contains "magpie".
#   -Config <file>         the CAB-native mode: address and gateway_key from
#                          the config; health probe GET /health.
#
# Prerequisites: the gateway is already running (one instance only), the
# config points at a real upstream provider, and claude.exe is installed.
# The script overrides ANTHROPIC_BASE_URL / ANTHROPIC_AUTH_TOKEN through a
# temporary --settings file, so ~/.claude/settings.json is untouched.
# On timeout it kills only the claude.exe PID it started.

param(
    [string]$Config,
    [string]$MagpieHome,
    [string]$Claude = (Join-Path $env:USERPROFILE ".local\bin\claude.exe"),
    [int]$TimeoutSec = 120,
    [string]$Model,
    [string]$Prompt = "Reply with exactly: CAB ok"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $Claude)) { throw "claude not found: $Claude" }
if ($Config -and $MagpieHome) { throw "give -Config or -MagpieHome, not both" }

if ($MagpieHome) {
    if (-not (Test-Path $MagpieHome)) { throw "Magpie home not found: $MagpieHome" }

    $settingsPath = Join-Path $MagpieHome "settings.json"
    $port = 3425
    if (Test-Path $settingsPath) {
        $settings = Get-Content -Raw -Encoding UTF8 $settingsPath | ConvertFrom-Json
        if ($settings.port -and [int]$settings.port -ge 1024 -and [int]$settings.port -le 65535) {
            $port = [int]$settings.port
        }
    }
    $addr = if ($env:MAGPIE_ADDR) { $env:MAGPIE_ADDR } else { "127.0.0.1:$port" }
    if ($addr -notmatch '^\[?[^:\]]+\]?:\d+$') { throw "MAGPIE_ADDR is not host:port: $addr" }
    $base = "http://$addr"

    # An enabled gateway key if the sandbox has one; otherwise a token no
    # caller key names, which loopback accepts (the agent's own token).
    $key = "sk-magpie-cc-smoke"
    $keysPath = Join-Path $MagpieHome "caller-keys.json"
    if (Test-Path $keysPath) {
        $keys = Get-Content -Raw -Encoding UTF8 $keysPath | ConvertFrom-Json
        foreach ($k in @($keys)) {
            if ($k -and -not $k.off -and $k.secret) { $key = [string]$k.secret; break }
        }
    }

    if (-not $Model) {
        $providersPath = Join-Path $MagpieHome "providers.json"
        if (-not (Test-Path $providersPath)) { throw "pass -Model: no providers.json in $MagpieHome" }
        $store = Get-Content -Raw -Encoding UTF8 $providersPath | ConvertFrom-Json
        foreach ($p in @($store.providers)) {
            if ($p -and $p.id -and -not $p.off -and ($p.key -or $p.login -or $p.accounts) -and @($p.models).Count -gt 0) {
                $Model = "$($p.id)/$(@($p.models)[0])"
                break
            }
        }
        if (-not $Model) { throw "pass -Model: no ready provider with models in $providersPath" }
    }

    try {
        $probe = Invoke-WebRequest -UseBasicParsing "$base/" -TimeoutSec 5 -UserAgent "curl/8.5.0"
        if ($probe.Content -notmatch '"name"\s*:\s*"magpie"') {
            throw "GET / did not answer the magpie info JSON"
        }
    } catch {
        throw "cabz is not healthy at $base; start it with: zig-out/bin/cabz.exe --data-dir `"$MagpieHome`" serve"
    }
} else {
    if (-not $Config) { $Config = Join-Path $env:USERPROFILE ".cabz\config.json" }
    if (-not (Test-Path $Config)) { throw "config not found: $Config" }

    $cfg = Get-Content -Raw -Encoding UTF8 $Config | ConvertFrom-Json
    $port = if ($cfg.port) { [int]$cfg.port } else { 3125 }
    $key = [string]$cfg.gateway_key
    $base = "http://127.0.0.1:$port"
    if (-not $Model) { $Model = "claude/cab/auto" }

    try {
        Invoke-WebRequest -UseBasicParsing "$base/health" -TimeoutSec 5 | Out-Null
    } catch {
        throw "cabz is not healthy at $base; start it with: zig-out/bin/cabz.exe --cab --config `"$Config`""
    }
}

$tmp = Join-Path $env:TEMP ("cabz-cc-" + [guid]::NewGuid().ToString("N") + ".json")
$outFile = Join-Path $env:TEMP ("cabz-cc-" + [guid]::NewGuid().ToString("N") + ".out")
$errFile = Join-Path $env:TEMP ("cabz-cc-" + [guid]::NewGuid().ToString("N") + ".err")
$settings = @{
    env = @{
        ANTHROPIC_BASE_URL = $base
        ANTHROPIC_AUTH_TOKEN = $key
        CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY = "1"
    }
} | ConvertTo-Json -Depth 4

[System.IO.File]::WriteAllText($tmp, $settings, [System.Text.UTF8Encoding]::new($false))

$proc = $null
try {
    # Start-Process joins the argument list with spaces without quoting, so
    # the prompt (which has spaces) is quoted here.
    $argLine = "-p `"$Prompt`" --model `"$Model`" --max-turns 1 --settings `"$tmp`""
    $proc = Start-Process -FilePath $Claude `
        -ArgumentList $argLine `
        -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile

    $exited = $proc.WaitForExit($TimeoutSec * 1000)
    if (-not $exited) {
        # Only the process this script started; never every claude.exe.
        Stop-Process -Id $proc.Id -Force
        throw "Claude Code timed out after ${TimeoutSec}s"
    }

    $stdout = if (Test-Path $outFile) { Get-Content -Raw $outFile } else { "" }
    $stderr = if (Test-Path $errFile) { Get-Content -Raw $errFile } else { "" }
    $output = "$stdout`n$stderr"
    Write-Output $output
    if ($output -notmatch "CAB ok") {
        throw "Claude Code did not return 'CAB ok'"
    }
    Write-Output "CC-SMOKE-OK"
} finally {
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    Remove-Item $tmp, $outFile, $errFile -Force -ErrorAction SilentlyContinue
}
