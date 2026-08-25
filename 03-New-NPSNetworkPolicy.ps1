<#
.SYNOPSIS
    Backs up NPS, then builds (and optionally applies) a new EAP-TLS network
    policy for the iPads, alongside your existing PEAP/MSCHAPv2 policy for
    Windows machine auth (stage 3 of the Contoso iPad EAP-TLS build).

.DESCRIPTION
    Run this ON the NPS/RADIUS server.

    Why this script is more "guided" than the others: NPS network policies are
    stored with internal numeric condition/profile attribute IDs that are only
    reliable when read from netsh on the actual box - the same attribute can
    have a different ID on a different NPS install/OS build. Rather than
    hardcode IDs that could silently misconfigure your production RADIUS
    server (the one your Windows machines authenticate against right now),
    this script:

      1. ALWAYS takes a timestamped backup first (netsh nps export).
      2. Lists your current network policies and their processing order, so
         you can see where the new policy will sit relative to your existing
         PEAP policy.
      3. Queries npconditionattributes/npprofileattributes on THIS server and
         resolves the IDs for NAS-Port-Type and Windows-Groups automatically
         (these are standard/stable across installs).
      4. Prints every EAP-related profile attribute it finds so you can
         confirm/select the right one for "Microsoft: Smart card or other
         certificate (EAP-TLS)" via -EapProfileId - NPS numbers this
         per-install, so auto-picking it silently would be guessing.
      5. Builds the exact `netsh nps add np` command and PRINTS it by default.
         Nothing is changed on the server unless you pass -Apply.

    This only ever ADDS a new policy (netsh ... add np). It does not touch or
    re-import your existing policies - that's a deliberate choice, since
    `netsh nps import` replaces the entire configuration wholesale.

.PARAMETER PolicyName
    Name for the new network policy.

.PARAMETER WindowsGroupCondition
    AD security group gating which devices/users this policy applies to, e.g.
    'Contoso\Contoso-iPad-WiFi-Devices'. Create this group ahead of time and add
    a placeholder/test entry, or gate on device certificate issuance instead if
    you'd rather not maintain group membership.

.PARAMETER ProcessingOrder
    Order value for the new policy. Must be lower than your existing PEAP
    policy's order if EAP-TLS should be evaluated first (NPS evaluates in
    ascending order = top of the list in the GUI). The script shows current
    orders before you pick this.

.PARAMETER EapProfileId
    The profileid (from `show npprofileattributes`) representing the EAP
    method / authentication type. Leave unset on the first run - the script
    will list candidates and stop so you can confirm, then re-run with it set.

.PARAMETER Apply
    Actually execute the `netsh nps add np` command. Without this switch the
    script only prints what it WOULD run.

.EXAMPLE
    .\03-New-NPSNetworkPolicy.ps1 -WindowsGroupCondition 'Contoso\Contoso-iPad-WiFi-Devices'

    Backup + discovery + prints the candidate EAP profile attributes and the
    planned command, without changing anything.

.EXAMPLE
    .\03-New-NPSNetworkPolicy.ps1 -WindowsGroupCondition 'Contoso\Contoso-iPad-WiFi-Devices' -EapProfileId 4009 -ProcessingOrder 1 -Apply

    Actually creates the policy once you've confirmed the EAP profile ID.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string]$PolicyName = 'Contoso Secure - Intune iPads',

    [Parameter(Mandatory)]
    [string]$WindowsGroupCondition,

    [int]$ProcessingOrder,

    [int]$EapProfileId,

    [string]$BackupDirectory = "$env:ProgramData\Contoso-NPS-Backups",

    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

Write-Host "== Step 3: NPS network policy for EAP-TLS ==" -ForegroundColor Cyan

if (-not (Get-Service -Name IAS -ErrorAction SilentlyContinue)) {
    throw "The NPS service (IAS) was not found on this machine. Run this on your NPS/RADIUS server."
}

New-Item -ItemType Directory -Path $BackupDirectory -Force | Out-Null
$backupFile = Join-Path $BackupDirectory ("nps-backup-{0}.xml" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

Write-Host "Backing up current NPS configuration to $backupFile ..."
netsh nps export filename="$backupFile" exportPSK=YES | Out-Null
if (-not (Test-Path $backupFile)) {
    throw "Backup did not produce a file - aborting before touching anything. Check that this script is running elevated."
}
Write-Host "Backup confirmed. (Contains cleartext RADIUS shared secrets - protect this file.)" -ForegroundColor Green

Write-Host ""
Write-Host "Current network policies:" -ForegroundColor Cyan
netsh nps show np | Out-Host

# --- Resolve condition IDs dynamically instead of hardcoding them ---
$conditionAttrs = netsh nps show npconditionattributes
$nasPortTypeLine = $conditionAttrs | Where-Object { $_ -match 'NAS-Port-Type' }
$windowsGroupsLine = $conditionAttrs | Where-Object { $_ -match 'Windows-Groups' }

function Get-AttributeId {
    param([string]$Line)
    if ($Line -match '(?<id>\d+)\s') { return [int]$Matches.id }
    return $null
}

$nasPortTypeId = Get-AttributeId $nasPortTypeLine
$windowsGroupsId = Get-AttributeId $windowsGroupsLine

Write-Host ""
Write-Host "Resolved condition attribute IDs on this server:" -ForegroundColor Cyan
Write-Host "  NAS-Port-Type   : $nasPortTypeId  ($nasPortTypeLine)"
Write-Host "  Windows-Groups  : $windowsGroupsId  ($windowsGroupsLine)"

if (-not $nasPortTypeId -or -not $windowsGroupsId) {
    Write-Warning "Could not auto-resolve one or both condition IDs by parsing 'netsh nps show npconditionattributes'. Run that command yourself and pass the values in manually by editing this script - do not guess."
}

# --- EAP / authentication-method profile attribute needs a human to confirm ---
$profileAttrs = netsh nps show npprofileattributes
$eapCandidates = $profileAttrs | Where-Object { $_ -match 'EAP|Authentication-Type|Smart[- ]?[Cc]ard' }

Write-Host ""
Write-Host "Candidate EAP/authentication-type profile attributes on this server:" -ForegroundColor Cyan
if ($eapCandidates) {
    $eapCandidates | ForEach-Object { Write-Host "  $_" }
} else {
    Write-Host "  (none matched - run 'netsh nps show npprofileattributes' manually and look for the EAP-TLS / Smart Card entry)"
}

if (-not $EapProfileId) {
    Write-Host ""
    Write-Warning "‑EapProfileId not supplied. Review the candidates above, confirm which one is 'Microsoft: Smart Card or other certificate (EAP-TLS)', then re-run with -EapProfileId <id>. Stopping here - nothing has been changed."
    return
}

if (-not $ProcessingOrder) {
    Write-Host ""
    Write-Warning "-ProcessingOrder not supplied. Review 'netsh nps show np' output above and choose an order lower than your existing PEAP policy if EAP-TLS should be tried first. Stopping here - nothing has been changed."
    return
}

$conditionId = "$nasPortTypeId $windowsGroupsId"
$conditionData = "19 $WindowsGroupCondition"  # 19 = Wireless - IEEE 802.11 (standard NAS-Port-Type value)

$cmd = @(
    'nps'
    'add np'
    "name=`"$PolicyName`""
    'state=Enable'
    "processingorder=$ProcessingOrder"
    'policysource=0'
    "conditionid=$nasPortTypeId"
    'conditiondata=19'
    "profileid=$EapProfileId"
    'profiledata=1'
) -join ' '

Write-Host ""
Write-Host "Planned command:" -ForegroundColor Cyan
Write-Host "  netsh $cmd"
Write-Host ""
Write-Host "Note: netsh nps add np only accepts ONE condition per invocation in most builds." -ForegroundColor Yellow
Write-Host "If you need both NAS-Port-Type AND Windows-Groups as conditions, create the policy" -ForegroundColor Yellow
Write-Host "with this command for the primary condition, then add the second condition and the" -ForegroundColor Yellow
Write-Host "EAP-TLS authentication method in the NPS console (nps.msc) - verify the result there" -ForegroundColor Yellow
Write-Host "either way before relying on it, since this command path is thin on official docs." -ForegroundColor Yellow

if (-not $Apply) {
    Write-Host ""
    Write-Host "Dry run only - re-run with -Apply to execute. Backup is at $backupFile." -ForegroundColor Yellow
    return
}

if (-not $PSCmdlet.ShouldProcess("NPS on $env:COMPUTERNAME", "netsh $cmd")) {
    return
}

Write-Host "Applying..."
netsh $cmd
Write-Host ""
Write-Host "Open nps.msc now and manually verify:" -ForegroundColor Cyan
Write-Host "  - '$PolicyName' exists, is Enabled, and sits above/below your PEAP policy as intended."
Write-Host "  - Constraints > Authentication Methods shows EAP-TLS (Smart Card or other certificate) selected."
Write-Host "  - Conditions include NAS-Port-Type = Wireless and the '$WindowsGroupCondition' group."
Write-Host "  - Your existing PEAP policy for Windows machines is untouched."
Write-Host ""
Write-Host "Backup for rollback: $backupFile"
Write-Host "Next: 04-New-IntuneEAPTLSProfiles.ps1."
