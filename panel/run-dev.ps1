# phantom/panel/run-dev.ps1 - dev launcher with a persisted master secret.
#
# PHANTOM_MASTER must stay stable: it signs ff_sess cookies and derives per-session
# HMAC secrets, so a fresh random master on every restart invalidates every live client.
# data/dev-secrets.json is created once and reused. Never ship these values.
#
#   .\run-dev.ps1              start on :8098
#   .\run-dev.ps1 -Port 9000   other port
#   .\run-dev.ps1 -Show        print the secrets and the mint command, do not start

param(
    [int]$Port = 8098,
    [switch]$Show
)

$ErrorActionPreference = 'Stop'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $Here 'data'
$SecretsPath = Join-Path $DataDir 'dev-secrets.json'

if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }

function New-Hex([int]$Bytes) {
    $buf = New-Object byte[] $Bytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf)
    $rng.Dispose()
    return (-join ($buf | ForEach-Object { $_.ToString('x2') }))
}

if (Test-Path -LiteralPath $SecretsPath) {
    $secrets = Get-Content -LiteralPath $SecretsPath -Raw | ConvertFrom-Json
} else {
    $secrets = [pscustomobject]@{
        admin_token = (New-Hex 16)
        master      = (New-Hex 32)
        created     = (Get-Date).ToString('o')
    }
    $secrets | ConvertTo-Json | Set-Content -LiteralPath $SecretsPath -Encoding utf8
    Write-Host "created $SecretsPath - keep it, changing master kills every session"
}

$env:ADMIN_TOKEN = $secrets.admin_token
$env:PHANTOM_MASTER = $secrets.master
$env:PORT = [string]$Port

$mintUrl = "http://127.0.0.1:$Port/admin/mint?n=1&days=30"

if ($Show) {
    Write-Host "ADMIN_TOKEN=$($secrets.admin_token)"
    Write-Host "PHANTOM_MASTER=$($secrets.master)"
    Write-Host "mint: curl -H 'x-admin-token: $($secrets.admin_token)' '$mintUrl'"
    return
}

$busy = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
if ($busy) { throw "port $Port already listening, pid $($busy.OwningProcess). stop it first." }

Push-Location $Here
try {
    Start-Process -FilePath 'node' -ArgumentList 'server.js' -WorkingDirectory $Here -WindowStyle Hidden
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
        try {
            $r = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/x/status" -UseBasicParsing -TimeoutSec 2
            if ($r.StatusCode -eq 200) {
                $holder = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
                Write-Host "panel up on http://127.0.0.1:$Port  pid=$($holder.OwningProcess)"
                return
            }
        } catch { }
    }
    throw "server did not answer on port $Port"
} finally { Pop-Location }
