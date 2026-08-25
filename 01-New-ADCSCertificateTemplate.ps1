<#
.SYNOPSIS
    Clones an existing AD CS certificate template to create the template Intune/NDES
    will use to issue EAP-TLS client authentication certificates to iPads.

.DESCRIPTION
    Run this on a machine that has:
      - The Active Directory PowerShell module (RSAT: AD DS Tools)
      - Enterprise Admin rights (template objects live in the AD configuration
        partition, under CN=Certificate Templates,CN=Public Key Services,...)
      - Internet access to the PowerShell Gallery, to install the community
        "ADCSTemplate" module (Ashley McGlone / GoateePFE):
        https://github.com/GoateePFE/ADCSTemplate

    It does NOT modify the source template - it only reads it, then creates a new
    template object with a new name/display name. Publishing to specific CAs is
    done separately via certutil so you control exactly which CA(s) get it,
    instead of the module's -Publish switch (which applies to every CA at once).

    This is stage 1 of the Contoso iPad EAP-TLS build:
      1. AD CS certificate template            <- this script
      2. NDES/IIS prerequisites + role install  (02-Install-NDESPrerequisites.ps1)
      3. NPS network policy for EAP-TLS         (03-New-NPSNetworkPolicy.ps1)
      4. Intune profiles (Trusted Cert/SCEP/Wi-Fi) (04-New-IntuneEAPTLSProfiles.ps1)

.PARAMETER SourceTemplateDisplayName
    Existing template to clone. "Workstation Authentication" already carries the
    Client Authentication EKU (1.3.6.1.5.5.7.3.2), which is what NPS needs to see
    on the certificate the iPad presents.

.PARAMETER NewTemplateDisplayName
    Friendly name shown in the CA/certtmpl.msc console.

.PARAMETER NewTemplateName
    Internal name (cn) for the new template - no spaces or special characters.

.PARAMETER PublishToCA
    One or more "CAHostName\CACommonName" strings. The new template is published
    (SetCATemplates +Name) on each of these. Leave empty to skip and publish by
    hand later in the Certification Authority console.

.PARAMETER EnrollIdentity
    The account that will be requesting certificates on behalf of iPads - i.e.
    your NDES service account. Granted Enroll (not Autoenroll) on the new
    template. Replace the placeholder before running.

.EXAMPLE
    .\01-New-ADCSCertificateTemplate.ps1 `
        -PublishToCA 'CA01.contoso.local\Contoso-Issuing-CA' `
        -EnrollIdentity 'Contoso\SVC-NDES' `
        -WhatIf

    Dry run: shows what would be created/published without making changes.

.EXAMPLE
    .\01-New-ADCSCertificateTemplate.ps1 `
        -PublishToCA 'CA01.contoso.local\Contoso-Issuing-CA' `
        -EnrollIdentity 'Contoso\SVC-NDES'

    Creates the template, grants Enroll to the NDES service account, and
    publishes it on the named CA.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [string]$SourceTemplateDisplayName = 'Workstation Authentication',

    [string]$NewTemplateDisplayName = 'Contoso Intune iPad WiFi',

    [ValidatePattern('^[A-Za-z0-9]+$')]
    [string]$NewTemplateName = 'ContosoIntuneIPadWiFi',

    [string[]]$PublishToCA = @(),

    [Parameter(Mandatory)]
    [string]$EnrollIdentity,

    [string]$ADServer
)

$ErrorActionPreference = 'Stop'

function Assert-Module {
    param([string]$Name)
    if (-not (Get-Module -ListAvailable -Name $Name)) {
        Write-Host "Module '$Name' not found locally - installing from PSGallery..." -ForegroundColor Yellow
        Install-Module -Name $Name -Scope CurrentUser -Force -AllowClobber
    }
    Import-Module -Name $Name -ErrorAction Stop
}

Write-Host "== Step 1: AD CS certificate template ==" -ForegroundColor Cyan

Assert-Module -Name ActiveDirectory
Assert-Module -Name ADCSTemplate

$adcsParams = @{}
if ($ADServer) { $adcsParams['Server'] = $ADServer }

Write-Host "Reading source template '$SourceTemplateDisplayName'..."
$existing = Get-ADCSTemplate @adcsParams -DisplayName $NewTemplateDisplayName -ErrorAction SilentlyContinue
if ($existing) {
    throw "A template named '$NewTemplateDisplayName' already exists. Pick a different -NewTemplateDisplayName or remove the existing one first with Remove-ADCSTemplate."
}

$sourceJson = Export-ADCSTemplate @adcsParams -DisplayName $SourceTemplateDisplayName
if (-not $sourceJson) {
    throw "Could not export source template '$SourceTemplateDisplayName'. Check the name and your AD connectivity/permissions."
}

$template = $sourceJson | ConvertFrom-Json

# Rename in place - everything else (validity, EKU, key size, subject rules)
# is inherited from the source template on purpose, so we're not hand-encoding
# the binary pKIExpirationPeriod/pKIOverlapPeriod fields ourselves.
$template.displayName = $NewTemplateDisplayName
if ($template.PSObject.Properties.Name -contains 'name') { $template.name = $NewTemplateName }
if ($template.PSObject.Properties.Name -contains 'cn')   { $template.cn   = $NewTemplateName }

$ekuList = @($template.pKIExtendedKeyUsage)
$clientAuthOid = '1.3.6.1.5.5.7.3.2'
if ($ekuList -notcontains $clientAuthOid) {
    Write-Warning "Source template '$SourceTemplateDisplayName' does not list Client Authentication ($clientAuthOid) in pKIExtendedKeyUsage. NPS EAP-TLS will reject certificates from this template. Pick a different -SourceTemplateDisplayName or edit the template in certtmpl.msc after creation."
}

$newJson = $template | ConvertTo-Json -Depth 10

Write-Host ""
Write-Host "About to create template:" -ForegroundColor Cyan
Write-Host "  DisplayName : $NewTemplateDisplayName"
Write-Host "  Name (cn)   : $NewTemplateName"
Write-Host "  Cloned from : $SourceTemplateDisplayName"
Write-Host "  Enroll grant: $EnrollIdentity"
if ($PublishToCA.Count -gt 0) {
    Write-Host "  Publish on  : $($PublishToCA -join ', ')"
} else {
    Write-Host "  Publish on  : (none - publish manually later)"
}
Write-Host ""

if (-not $PSCmdlet.ShouldProcess("AD CS template store", "Create '$NewTemplateDisplayName'")) {
    return
}

New-ADCSTemplate @adcsParams -DisplayName $NewTemplateDisplayName -JSON $newJson
Write-Host "Template object created." -ForegroundColor Green

Set-ADCSTemplateACL @adcsParams -DisplayName $NewTemplateDisplayName -Type Allow -Identity $EnrollIdentity -Enroll
Write-Host "Granted Enroll to '$EnrollIdentity'." -ForegroundColor Green

foreach ($ca in $PublishToCA) {
    Write-Host "Publishing on CA '$ca'..."
    $out = certutil -config $ca -SetCATemplates "+$NewTemplateName" 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "certutil failed against '$ca' (exit $LASTEXITCODE):`n$out"
    } else {
        Write-Host "Published on '$ca'." -ForegroundColor Green
    }
}

Write-Host ""
Write-Host "Verify before moving on:" -ForegroundColor Cyan
Write-Host "  - Open certtmpl.msc, confirm '$NewTemplateDisplayName' shows Client Authentication under the Extensions tab."
Write-Host "  - Confirm '$EnrollIdentity' has Enroll (not Autoenroll) under the Security tab."
Write-Host "  - In the Certification Authority console (certsrv.msc) on each published CA, confirm the template appears under Certificate Templates."
Write-Host ""
Write-Host "Next: 02-Install-NDESPrerequisites.ps1 on your dedicated NDES/connector server."
