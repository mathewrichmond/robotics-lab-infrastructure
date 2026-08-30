# =============================================================================
# Oppy First-Boot Setup — Simulation & Physics Workstation (Windows 11 Pro)
# -----------------------------------------------------------------------------
# Idempotent platform bringup mirroring the Linux nodes' break-glass parity:
#   1. Install + enable OpenSSH Server (sshd on :22, public-key auth only)
#   2. Create local break-glass admin user 'labadmin' (Administrators) — SAME
#      account name used on fermi/spark/shannon so operator muscle memory carries over;
#      SSH key access is the ONLY entry path — same security model as fermi/spark
#      (see provisioning/ansible/BREAKGLASS.md).
#   3. Install the maintenance public key into authorized_keys WITH strict ACLs
#      (Windows OpenSSH silently ignores keys if .ssh permissions are loose!)
#   4. Verify Docker Desktop and start the Portainer Edge agent stack.
#
# Usage (PowerShell AS ADMINISTRATOR):
#   powershell -ExecutionPolicy Bypass -File setup.ps1 `
#       -MaintenancePubKeyPath C:\Users\labadmin\.ssh\maint.pub
# Then from any Mac/Linux node:
#   ssh -i ~/.ssh/labadmin-maintenance labadmin@oppy.local 'whoami'
# =============================================================================

[CmdletBinding()]
param(
    [string]$BreakGlassUser = "labadmin",
    # Public half of the SAME keypair whose private side lives at
    # ~/.ssh/labadmin-maintenance on operator machines and is registered in
    # provisioning/ansible vars/vault.yml as maintenance_pub_key.
    [string]$MaintenancePubKeyPath = "$env:USERPROFILE\.ssh\maint.pub",
    [switch]$SkipDocker,
    [switch]$ForceRecreate   # force-recreate edge agent container even if healthy
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Write-Step  { param([string]$m) Write-Host "`n==> $m" -ForegroundColor Cyan }
function Write-Ok     { param([string]$m) Write-Host "    [OK]   $m" -ForegroundColor Green }
function Write-Warn2  { param([string]$m) Write-Warning "    $m" }

# -----------------------------------------------------------------------------
Write-Step "0/4 — Environment preflight"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw "Run this script in an ELEVATED PowerShell window." }
if (-not (Test-Path $MaintenancePubKeyPath)) {
    throw "Maintenance public key not found at '$MaintenancePubKeyPath'. Copy the PUBLIC half of ~/.ssh/labadmin-maintenance from your Mac to that path first (it is a public key — safe to copy)."
}
Write-Ok "Elevated session confirmed; maintenance pub key present"

# -----------------------------------------------------------------------------
Write-Step "1/4 — OpenSSH Server install + enablement"
$cap = Get-WindowsCapability -Online | Where-Object Name -eq "OpenSSH.Server~~~~0.0.1.0"
if ($null -ne $cap -and $cap.State -ne 'Installed') {
    Add-WindowsCapability -Online -Name "OpenSSH.Server~~~~0.0.1.0" | Out-Null  # needs internet; see SETUP.md troubleshooting for offline fallbacks
}
# Ensure host keys exist (fresh installs sometimes lack them until first start attempt)
$sshDir = "$env:ProgramFiles\OpenSSH"
if (-not (Test-Path "$sshDir\ssh-host_key")) { & "$sshDir\ssh-keygen.exe" -A | Out-Null }

# Harden sshd_config: public-key auth ONLY, no password/interactive logins over SSH
$configLines = @(
    'PasswordAuthentication no',
    'KbdInteractiveAuthentication no',
    'PermitRootLogin no'
)
$sshdConfig = Join-Path $sshDir "sshd_config"
foreach ($line in $configLines) {
    $directive = $line.Split(' ')[0]
    if ((Get-Content $sshdConfig) -notmatch ("^\s*" + [regex]::Escape($directive))) {
        Add-Content -Path $sshdConfig -Value $line
        Write-Ok "Added '$line' to sshd_config"
    } else {
        # Ensure any commented-out default is replaced by our explicit value
        (Get-Content $sshdConfig) | ForEach-Object { $_ -replace ('^\s*#\s*' + [regex]::Escape($line)), $line } | Set-Content $sshdConfig
    }
}

$svc = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $svc) { throw "OpenSSH.Server service 'sshd' not found after install — see SETUP.md troubleshooting." }
Set-Service -Name sshd -StartupType Automatic
Start-Service -Name sshd -ErrorAction SilentlyContinue || Restart-Service -Name sshd
Start-Sleep -Seconds 2
$listening = (Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue)
if ($listening) { Write-Ok "sshd running, listening on :22" } else { throw "sshd did not start / port 22 not listening. Check: Get-WinEvent -LogName Application | Select-String sshd" }

# -----------------------------------------------------------------------------
Write-Step "2/4 — Break-glass local admin user '$BreakGlassUser'"
$user = Get-LocalUser -Name $BreakGlassUser -ErrorAction SilentlyContinue
if (-not $user) {
    # Strong random password (never shown again); irrelevant for login since
    # PasswordAuthentication=no above, but Windows requires a settable credential.
    $randPass = -join ((65..90) + (97..122) + (48..57) | Get-Random -Count 24 | ForEach-Object {[char]$_})
    New-LocalUser -Name $BreakGlassUser -Password ($randPass | ConvertTo-SecureString -AsPlainText -Force) `
        -Description "Lab break-glass admin (SSH key only — see BREAKGLASS.md)" | Out-Null
    Write-Ok "Created local user '$BreakGlassUser' (random throwaway password; SSH is public-key-only)"
} else {
    Set-LocalUser -Name $BreakGlassUser -Enabled $true
    Write-Ok "Existing user '$BreakGlassUser' ensured enabled"
}
if (-not ((Get-LocalGroupMember -Group Administrators).Name -contains $BreakGlassUser)) {
    Add-LocalMember -Group Administrators -Member $BreakGlassUser
    Write-Ok "'$BreakGlassUser' added to Administrators group"
}

# -----------------------------------------------------------------------------
Write-Step "3/4 — Install maintenance public key with strict ACLs"
$sshHome = "C:\Users\$BreakGlassUser\.ssh"
New-Item -ItemType Directory -Force -Path $sshHome | Out-Null
$authKeys = Join-Path $sshHome "authorized_keys"
if (-not (Test-Path $authKeys)) { New-Item -ItemType File -Path $authKeys | Out-Null }
$pubKey   = (Get-Content $MaintenancePubKeyPath -Raw).Trim()
$existing = @(Get-Content $authKeys -ErrorAction SilentlyContinue)
if ($null -eq $existing) { $existing = @() }
if ($existing -notcontains $pubKey) { Add-Content -Path $authKeys -Value $pubKey; Write-Ok "Appended maintenance public key to authorized_keys" }
else { Write-Ok "Maintenance public key already present — no change" }

# CRITICAL on Windows: OpenSSH ignores .ssh/authorized_keys unless ownership + ACLs are strict.
icacls "$env:SystemDrive\Users\$BreakGlassUser" /deny "*S-1-5-32-545:(OI)(CI)RX" | Out-Null  # deny Users group traversal (best-effort)
icacls "$sshHome"   /inheritance:r /grant:r "${BreakGlassUser}:(OI)(CI)F" "SYSTEM:(OI)(CI)F" | Out-Null
icacls $authKeys    /inheritance:r /grant:r "${BreakGlassUser}:F"         "SYSTEM:F"          | Out-Null
Write-Ok "ACLs locked down on .ssh dir + authorized_keys (required by Windows OpenSSH)"

# -----------------------------------------------------------------------------
if ($SkipDocker) { Write-Warn2 "-SkipDocker set — skipping Portainer Edge agent step." }
else {
    Write-Step "4/4 — Docker Desktop + Portainer Edge agent"
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { throw "docker CLI not found. Install/start Docker Desktop first, then re-run this script." }
    $repoHostDir = Split-Path -Parent $MyInvocation.MyCommand.Path   # hosts/oppy in the repo checkout
    Push-Location $repoHostDir
    try {
        if (-not (Test-Path ".env")) { Copy-Item ".env.template" ".env"; Write-Warn2 "Created .env from template — fill PORTAINER_EDGE_KEY before the agent can register." }
        & docker compose up -d --force-recreate 2>&1 | ForEach-Object { Write-Host "       $_" }
        Start-Sleep -Seconds 3
        & docker ps --filter name=oppy_portainer_edge_agent --format "{{.Names}}: {{.Status}}" | ForEach-Object { Write-Ok $_ }
    } finally { Pop-Location }
}

Write-Step "Verification (run FROM your Mac/Linux operator machine)"
Write-Host @"
  ssh -i ~/.ssh/labadmin-maintenance $BreakGlassUser@oppy.local 'whoami && netstat -an | findstr :22'
  # Expected: '$BreakGlassUser' + a LISTENING line on 0.0.0.0:22
"@