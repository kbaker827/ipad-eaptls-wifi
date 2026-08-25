<#
.SYNOPSIS
    Installs IIS + the NDES role and configures the Network Device Enrollment
    Service on a dedicated connector server (stage 2 of the Contoso iPad EAP-TLS build).

.DESCRIPTION
    Run this ON the server that will host NDES and, afterwards, the Intune
    Certificate Connector. Per Microsoft guidance this must be a DIFFERENT
    server than the issuing CA - do not run this on your CA box.

    What this script does:
      1. Installs the IIS (Web-Server) and ADCS-Device-Enrollment Windows
         features.
      2. Runs Install-AdcsNetworkDeviceEnrollmentService to configure NDES
         against your issuing CA, using a domain service account.

    What it deliberately does NOT do:
      - Install the Intune Certificate Connector app itself. That installer
        (NDESConnectorSetup.exe, from the Intune admin center under
        Tenant administration > Connectors and tokens > Certificate connectors)
        requires an interactive sign-in to Azure AD/Intune and cannot be
        scripted headlessly. Run it by hand after this script finishes.

    Prerequisites (do these before running):
      - This server is domain-joined and is NOT the CA.
      - You have a domain service account for NDES (gMSA or standard user),
        member of the local IIS_IUSRS group on this server.
      - That account has been granted "Request certificates" on the CA
        (Certification Authority console > Security tab) and Enroll on the
        template created by 01-New-ADCSCertificateTemplate.ps1 (the script
        already grants Enroll if you passed -EnrollIdentity as this account).

.PARAMETER CAConfig
    "<CAHostName>\<CACommonName>" of the issuing CA NDES will submit requests to.

.PARAMETER ServiceAccountName
    Domain service account for NDES, e.g. 'Contoso\SVC-NDES'.

.PARAMETER RAName
    Registration Authority name embedded in the NDES enrollment agent certs.

.PARAMETER SkipFeatureInstall
    Skip the Install-WindowsFeature step (use if IIS/NDES role bits are already present).

.EXAMPLE
    .\02-Install-NDESPrerequisites.ps1 -CAConfig 'CA01.contoso.local\Contoso-Issuing-CA' -ServiceAccountName 'Contoso\SVC-NDES' -WhatIf

.EXAMPLE
    .\02-Install-NDESPrerequisites.ps1 -CAConfig 'CA01.contoso.local\Contoso-Issuing-CA' -ServiceAccountName 'Contoso\SVC-NDES'
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [string]$CAConfig,

    [Parameter(Mandatory)]
    [string]$ServiceAccountName,

    [string]$RAName = 'Contoso-NDES-RA',
    [string]$RACompany = 'Contoso',
    [string]$RACountry = 'US',

    [int]$SigningKeyLength = 2048,
    [int]$EncryptionKeyLength = 2048,

    [switch]$SkipFeatureInstall
)

$ErrorActionPreference = 'Stop'

Write-Host "== Step 2: NDES/IIS prerequisites ==" -ForegroundColor Cyan

$computerName = $env:COMPUTERNAME
$caHost = ($CAConfig -split '\\')[0]
if ($caHost -and ($caHost -eq $computerName)) {
    throw "This server ($computerName) appears to be the CA itself ('$caHost'). NDES must be installed on a separate server. Aborting."
}

if (-not $SkipFeatureInstall) {
    if ($PSCmdlet.ShouldProcess($computerName, "Install Web-Server and ADCS-Device-Enrollment features")) {
        Write-Host "Installing IIS (Web-Server)..."
        Install-WindowsFeature -Name Web-Server -IncludeManagementTools | Out-Null

        Write-Host "Installing NDES role (ADCS-Device-Enrollment)..."
        $result = Install-WindowsFeature -Name ADCS-Device-Enrollment -IncludeManagementTools
        if (-not $result.Success) {
            throw "Install-WindowsFeature ADCS-Device-Enrollment did not report success. Check the output above and Windows Update / DISM logs."
        }
        if ($result.RestartNeeded -eq 'Yes') {
            Write-Warning "A restart is required before continuing. Reboot this server, then re-run this script with -SkipFeatureInstall."
            return
        }
    }
} else {
    Write-Host "Skipping feature install (per -SkipFeatureInstall)."
}

Write-Host ""
Write-Host "About to configure NDES:" -ForegroundColor Cyan
Write-Host "  CA               : $CAConfig"
Write-Host "  Service account  : $ServiceAccountName"
Write-Host "  RA name          : $RAName"
Write-Host "  Signing key len  : $SigningKeyLength"
Write-Host "  Encryption keylen: $EncryptionKeyLength"
Write-Host ""

if (-not $PSCmdlet.ShouldProcess($computerName, "Install-AdcsNetworkDeviceEnrollmentService against $CAConfig")) {
    return
}

Import-Module ADCSDeployment -ErrorAction Stop

$svcPassword = Read-Host -Prompt "Password for $ServiceAccountName" -AsSecureString

$ndesParams = @{
    ServiceAccountName     = $ServiceAccountName
    ServiceAccountPassword = $svcPassword
    CAConfig                = $CAConfig
    RAName                  = $RAName
    RACompany               = $RACompany
    RACountry               = $RACountry
    SigningProviderName     = 'Microsoft Strong Cryptographic Provider'
    SigningKeyLength        = $SigningKeyLength
    EncryptionProviderName  = 'Microsoft Strong Cryptographic Provider'
    EncryptionKeyLength     = $EncryptionKeyLength
    Force                   = $true
}

Install-AdcsNetworkDeviceEnrollmentService @ndesParams
Write-Host "NDES configured." -ForegroundColor Green

Write-Host ""
Write-Host "Manual step (cannot be scripted - needs interactive Azure AD sign-in):" -ForegroundColor Yellow
Write-Host "  1. Download the Intune Certificate Connector from the Intune admin center:"
Write-Host "     Tenant administration > Connectors and tokens > Certificate connectors > Add."
Write-Host "  2. Run NDESConnectorSetup.exe ON THIS SERVER, sign in with an Intune admin, and enable SCEP."
Write-Host "  3. Confirm the connector shows 'Active' in the Intune admin center before moving on."
Write-Host ""
Write-Host "Next: 03-New-NPSNetworkPolicy.ps1 on your NPS/RADIUS server."
