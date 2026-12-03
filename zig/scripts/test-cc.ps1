# Real Claude Code headless smoke test for cabz.
#
# Prerequisites:
#   - cabz is already running (one instance only, default 127.0.0.1:3125)
#   - the config has a real upstream provider and gateway_key
#   - claude.exe is installed
#
# The script overrides ANTHROPIC_BASE_URL / ANTHROPIC_AUTH_TOKEN through a
# temporary --settings file, so the user's ~/.claude/settings.json is untouched.

param(
    [string]$Config = (Join-Path $env:USERPROFILE ".cabz\config.json"),
    [string]$Claude = (Join-Path $env:USERPROFILE ".local\bin\claude.exe"),
    [int]$TimeoutSec = 120,
    [string]$Model = "claude/cab/auto",
    [string]$Prompt = "Reply with exactly: CAB ok"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $Config)) { throw "config not found: $Config" }
if (-not (Test-Path $Claude)) { throw "claude not found: $Claude" }

$cfg = Get-Content -Raw -Encoding UTF8 $Config | ConvertFrom-Json
$port = if ($cfg.port) { [int]$cfg.port } else { 3125 }
$key = [string]$cfg.gateway_key
$base = "http://127.0.0.1:$port"

try {
    Invoke-WebRequest -UseBasicParsing "$base/health" -TimeoutSec 5 | Out-Null
} catch {
    throw "cabz is not healthy at $base; start it with: zig-out/bin/cabz.exe --config `"$Config`""
}

$tmp = Join-Path $env:TEMP ("cabz-cc-" + [guid]::NewGuid().ToString("N") + ".json")
$settings = @{
    env = @{
        ANTHROPIC_BASE_URL = $base
        ANTHROPIC_AUTH_TOKEN = $key
        CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY = "1"
    }
} | ConvertTo-Json -Depth 4

[System.IO.File]::WriteAllText($tmp, $settings, [System.Text.UTF8Encoding]::new($false))

$job = $null
try {
    $job = Start-Job -ScriptBlock {
        param($claude, $settingsPath, $model, $prompt)
        & $claude -p $prompt --model $model --max-turns 1 --settings $settingsPath 2>&1 | Out-String
    } -ArgumentList $Claude, $tmp, $Model, $Prompt

    Wait-Job $job -Timeout $TimeoutSec | Out-Null
    if ((Get-Job $job.Id).State -eq "Running") {
        Stop-Job $job
        Get-Process claude -ErrorAction SilentlyContinue | Stop-Process -Force
        throw "Claude Code timed out after ${TimeoutSec}s"
    }

    $output = Receive-Job $job
    Write-Output $output
    if ($output -notmatch "CAB ok") {
        throw "Claude Code did not return 'CAB ok'"
    }
    Write-Output "CC-SMOKE-OK"
} finally {
    if ($job) { Remove-Job $job -Force -ErrorAction SilentlyContinue }
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}
