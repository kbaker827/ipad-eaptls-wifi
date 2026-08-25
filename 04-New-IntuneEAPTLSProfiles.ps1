<#
.SYNOPSIS
    Creates the three Intune iOS/iPadOS profiles for EAP-TLS Wi-Fi (Trusted
    Root Certificate, SCEP client certificate, Enterprise Wi-Fi) via Microsoft
    Graph and assigns them to a test group (stage 4 of the Contoso iPad EAP-TLS build).

.DESCRIPTION
    Run this from any machine with PowerShell 7+ and the Microsoft.Graph.Authentication
    module. You'll interactively sign in as an Intune administrator.

    Creates, in order:
      1. iosTrustedRootCertificate   - your Contoso Root CA public cert
      2. iosScepCertificateProfile   - references #1, points at your NDES SCEP URL,
                                        sets Client Authentication EKU
      3. iosEnterpriseWiFiConfiguration - SSID Contoso-Secure, EAP-TLS, references
                                        #1 (server validation) and #2 (client identity)

    All three are assigned to a single Azure AD group (-AssignToGroupId) - use a
    small test group with one enrolled iPad in it first.

    Resource schemas were verified against Microsoft's beta Graph docs:
      https://learn.microsoft.com/graph/api/resources/intune-deviceconfig-iostrustedrootcertificate
      https://learn.microsoft.com/graph/api/resources/intune-deviceconfig-iosscepcertificateprofile
      https://learn.microsoft.com/graph/api/resources/intune-deviceconfig-iosenterprisewificonfiguration
    These are /beta endpoints - Microsoft can change beta schemas without notice,
    so re-check those pages if this script starts failing.

.PARAMETER RootCACertPath
    Path to your Contoso Root CA's PUBLIC certificate (.cer, DER or Base64). Do
    NOT point this at a file containing a private key.

.PARAMETER ScepServerUrl
    Your NDES SCEP endpoint, e.g. https://ndes.contoso.local/certsrv/mscep/mscep.dll

.PARAMETER NpsServerFqdn
    FQDN of your NPS/RADIUS server(s), used as the trusted server certificate
    name(s) on the Wi-Fi profile so iPads don't prompt users to trust the server cert.

.PARAMETER Ssid
    Wireless network name. Defaults to 'Contoso-Secure' per the existing Windows profile.

.PARAMETER SubjectNameFormatString
    Custom subject template for the SCEP-issued certificate. Default uses the
    Intune device ID so certs are unique per device.

.PARAMETER AssignToGroupId
    Azure AD group object ID (guid) to assign all three profiles to. Use a
    small pilot group first.

.PARAMETER Apply
    Actually create the objects in Intune. Without this switch, the script
    only prints the JSON bodies it WOULD send.

.EXAMPLE
    .\04-New-IntuneEAPTLSProfiles.ps1 -RootCACertPath .\Contoso-Root-CA.cer `
        -ScepServerUrl 'https://ndes.contoso.local/certsrv/mscep/mscep.dll' `
        -NpsServerFqdn 'Contoso-NPS01.contoso.local' `
        -AssignToGroupId '11111111-2222-3333-4444-555555555555'

    Dry run - prints the request bodies without creating anything.

.EXAMPLE
    .\04-New-IntuneEAPTLSProfiles.ps1 -RootCACertPath .\Contoso-Root-CA.cer `
        -ScepServerUrl 'https://ndes.contoso.local/certsrv/mscep/mscep.dll' `
        -NpsServerFqdn 'Contoso-NPS01.contoso.local' `
        -AssignToGroupId '11111111-2222-3333-4444-555555555555' -Apply
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path $_ })]
    [string]$RootCACertPath,

    [Parameter(Mandatory)]
    [string]$ScepServerUrl,

    [Parameter(Mandatory)]
    [string]$NpsServerFqdn,

    [string]$Ssid = 'Contoso-Secure',

    [string]$SubjectNameFormatString = 'CN={{DeviceId}}',

    [Parameter(Mandatory)]
    [string]$AssignToGroupId,

    [string]$DisplayNamePrefix = 'Contoso -',

    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

Write-Host "== Step 4: Intune EAP-TLS profiles (Trusted Cert / SCEP / Wi-Fi) ==" -ForegroundColor Cyan

if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    Write-Host "Installing Microsoft.Graph.Authentication module..." -ForegroundColor Yellow
    Install-Module Microsoft.Graph.Authentication -Scope CurrentUser -Force
}
Import-Module Microsoft.Graph.Authentication -ErrorAction Stop

Connect-MgGraph -Scopes 'DeviceManagementConfiguration.ReadWrite.All' -NoWelcome
$graphBase = 'https://graph.microsoft.com/beta/deviceManagement/deviceConfigurations'

function New-Assignment {
    param([string]$ConfigId, [string]$DisplayName)
    $body = @{
        assignments = @(
            @{
                target = @{
                    '@odata.type' = '#microsoft.graph.groupAssignmentTarget'
                    groupId       = $AssignToGroupId
                }
            }
        )
    } | ConvertTo-Json -Depth 5

    if (-not $PSCmdlet.ShouldProcess($DisplayName, "Assign to group $AssignToGroupId")) { return }
    Invoke-MgGraphRequest -Method POST -Uri "$graphBase/$ConfigId/assign" -Body $body -ContentType 'application/json' | Out-Null
    Write-Host "  Assigned '$DisplayName' to group $AssignToGroupId." -ForegroundColor Green
}

# --- 1. Trusted Root Certificate ---
$certBytes = [System.IO.File]::ReadAllBytes((Resolve-Path $RootCACertPath))
$certBase64 = [Convert]::ToBase64String($certBytes)
$rootDisplayName = "$DisplayNamePrefix Root CA - iOS"

$rootBody = @{
    '@odata.type'           = '#microsoft.graph.iosTrustedRootCertificate'
    displayName             = $rootDisplayName
    description             = 'Contoso Root CA, deployed for iPad EAP-TLS Wi-Fi.'
    trustedRootCertificate  = $certBase64
    certFileName            = Split-Path $RootCACertPath -Leaf
} | ConvertTo-Json -Depth 5

Write-Host ""
Write-Host "1) Trusted Root Certificate profile:" -ForegroundColor Cyan
Write-Host $rootBody

$rootId = $null
if ($Apply) {
    if ($PSCmdlet.ShouldProcess($rootDisplayName, 'Create iosTrustedRootCertificate')) {
        $resp = Invoke-MgGraphRequest -Method POST -Uri $graphBase -Body $rootBody -ContentType 'application/json'
        $rootId = $resp.id
        Write-Host "  Created: $rootId" -ForegroundColor Green
    }
} else {
    Write-Host "  (dry run - not created)" -ForegroundColor Yellow
}

# --- 2. SCEP certificate profile ---
$scepDisplayName = "$DisplayNamePrefix iPad WiFi SCEP"

$scepBody = @{
    '@odata.type'                        = '#microsoft.graph.iosScepCertificateProfile'
    displayName                          = $scepDisplayName
    description                          = 'Client authentication certificate for iPad EAP-TLS Wi-Fi.'
    renewalThresholdPercentage           = 20
    subjectNameFormat                    = 'custom'
    subjectNameFormatString              = $SubjectNameFormatString
    subjectAlternativeNameType           = 'none'
    certificateValidityPeriodValue       = 1
    certificateValidityPeriodScale       = 'years'
    keyUsage                             = 'digitalSignature,keyEncipherment'
    keySize                              = 'size2048'
    scepServerUrls                       = @($ScepServerUrl)
    extendedKeyUsages                    = @(
        @{ name = 'Client Authentication'; objectIdentifier = '1.3.6.1.5.5.7.3.2' }
    )
    certificateStore                     = 'device'
    'rootCertificate@odata.bind'         = if ($rootId) { "$graphBase/$rootId" } else { "$graphBase/<ROOT_CERT_ID>" }
} | ConvertTo-Json -Depth 5

Write-Host ""
Write-Host "2) SCEP certificate profile:" -ForegroundColor Cyan
Write-Host $scepBody

$scepId = $null
if ($Apply) {
    if (-not $rootId) { throw "Cannot create the SCEP profile without the root certificate profile's id. Re-run with -Apply so step 1 actually creates it first." }
    if ($PSCmdlet.ShouldProcess($scepDisplayName, 'Create iosScepCertificateProfile')) {
        $resp = Invoke-MgGraphRequest -Method POST -Uri $graphBase -Body $scepBody -ContentType 'application/json'
        $scepId = $resp.id
        Write-Host "  Created: $scepId" -ForegroundColor Green
    }
} else {
    Write-Host "  (dry run - not created)" -ForegroundColor Yellow
}

# --- 3. Enterprise Wi-Fi profile ---
$wifiDisplayName = "$DisplayNamePrefix $Ssid (EAP-TLS)"

$wifiBody = @{
    '@odata.type'                                    = '#microsoft.graph.iosEnterpriseWiFiConfiguration'
    displayName                                      = $wifiDisplayName
    description                                      = 'EAP-TLS certificate-based Wi-Fi for Contoso-managed iPads.'
    networkName                                      = $Ssid
    ssid                                              = $Ssid
    connectAutomatically                              = $true
    connectWhenNetworkNameIsHidden                    = $false
    wiFiSecurityType                                  = 'wpa2Enterprise'
    eapType                                           = 'eapTls'
    trustedServerCertificateNames                     = @($NpsServerFqdn)
    'rootCertificatesForServerValidation@odata.bind'  = @( if ($rootId) { "$graphBase/$rootId" } else { "$graphBase/<ROOT_CERT_ID>" } )
    'identityCertificateForClientAuthentication@odata.bind' = if ($scepId) { "$graphBase/$scepId" } else { "$graphBase/<SCEP_PROFILE_ID>" }
} | ConvertTo-Json -Depth 5

Write-Host ""
Write-Host "3) Enterprise Wi-Fi profile:" -ForegroundColor Cyan
Write-Host $wifiBody

$wifiId = $null
if ($Apply) {
    if (-not $scepId) { throw "Cannot create the Wi-Fi profile without the SCEP profile's id." }
    if ($PSCmdlet.ShouldProcess($wifiDisplayName, 'Create iosEnterpriseWiFiConfiguration')) {
        $resp = Invoke-MgGraphRequest -Method POST -Uri $graphBase -Body $wifiBody -ContentType 'application/json'
        $wifiId = $resp.id
        Write-Host "  Created: $wifiId" -ForegroundColor Green
    }
}

# --- Assignments ---
if ($Apply -and $rootId -and $scepId -and $wifiId) {
    Write-Host ""
    Write-Host "Assigning all three profiles to group $AssignToGroupId ..." -ForegroundColor Cyan
    New-Assignment -ConfigId $rootId -DisplayName $rootDisplayName
    New-Assignment -ConfigId $scepId -DisplayName $scepDisplayName
    New-Assignment -ConfigId $wifiId -DisplayName $wifiDisplayName
}

Write-Host ""
if (-not $Apply) {
    Write-Host "Dry run only - review the JSON bodies above, then re-run with -Apply." -ForegroundColor Yellow
} else {
    Write-Host "Done. On your pilot iPad: sync policy (or wait for the next check-in), then confirm:" -ForegroundColor Green
    Write-Host "  - Settings > General > VPN & Device Management shows the Contoso Root CA and SCEP profiles installed."
    Write-Host "  - The device joins '$Ssid' automatically without a password prompt."
    Write-Host "  - On the NPS server, the connection shows up as EAP-TLS in the Windows Security event log / NPS accounting."
}
