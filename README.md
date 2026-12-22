# Contoso iPad EAP-TLS Wi-Fi build

[![Buy Me a Coffee](https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png)](https://buymeacoffee.com/goofoo)

Scripts for standing up certificate-based (EAP-TLS) Wi-Fi on Contoso-managed
iPads against `Contoso-Secure`, alongside (not replacing) the existing
PEAP/MSCHAPv2 policy used by domain-joined Windows machines.

Architecture:

```
Intune --(cert)--> iPad --(Wi-Fi)--> Contoso-Secure AP --(RADIUS)--> NPS --> validates cert, checks AD
  ^
  |
Certificate Connector / NDES --(SCEP)--> Contoso issuing CA
```

## Order of operations

Run these in order, on the servers noted. Each script prints what it's about
to do and, where the change is risky, defaults to a dry run - pass `-Apply`
(or answer the confirmation prompt) once you've reviewed the output.

| # | Script | Run on | What it does |
|---|--------|--------|---------------|
| 1 | [`01-New-ADCSCertificateTemplate.ps1`](01-New-ADCSCertificateTemplate.ps1) | Any machine with RSAT AD PowerShell + Enterprise Admin rights | Clones an existing template into a new one with Client Authentication EKU, grants your NDES service account Enroll, publishes on the CA(s) you list |
| 2 | [`02-Install-NDESPrerequisites.ps1`](02-Install-NDESPrerequisites.ps1) | Dedicated NDES/connector server (**not** the CA) | Installs IIS + the NDES role, runs `Install-AdcsNetworkDeviceEnrollmentService` |
| — | *(manual)* | Same NDES server | Download and run the Intune Certificate Connector installer, sign in as an Intune admin, enable SCEP. Cannot be scripted - it's an interactive OAuth sign-in. |
| 3 | [`03-New-NPSNetworkPolicy.ps1`](03-New-NPSNetworkPolicy.ps1) | NPS/RADIUS server | Backs up NPS config, then builds (and optionally applies) a new EAP-TLS network policy - see note below |
| 4 | [`04-New-IntuneEAPTLSProfiles.ps1`](04-New-IntuneEAPTLSProfiles.ps1) | Any machine, PowerShell 7+ | Creates the Trusted Root Certificate, SCEP, and Enterprise Wi-Fi profiles in Intune via Microsoft Graph, assigned to a pilot group |

Every script supports `-WhatIf` / defaults to a non-destructive dry run; read
the comment-based help in each (`Get-Help .\01-...ps1 -Full`) before running.

## Before you start

- [ ] You have Active Directory Certificate Services (Enterprise CA) already.
- [ ] You know your CA's `HostName\CommonName`.
- [ ] You have (or will create) a domain service account for NDES, e.g. `Contoso\SVC-NDES`.
- [ ] You have a server to dedicate to NDES that is **not** your CA.
- [ ] You have a pilot Azure AD security group with one test iPad's device/user in it.
- [ ] You've exported your Contoso Root CA's **public** certificate (.cer) - no private key.

## Why script 3 (NPS) is "guided" instead of fully automatic

NPS network policies are stored with internal numeric attribute IDs
(`conditionid`, `profileid`) that NPS assigns per install - the ID for
"Microsoft: Smart Card or other certificate" isn't guaranteed to be the same
number on every server. Hardcoding a guessed number into a script that
touches your live production RADIUS server - the same one your Windows
machines authenticate against right now - is exactly the kind of thing that
can silently break Wi-Fi for the whole company. So that script queries your
actual NPS box for the real IDs, prints the candidates, and requires you to
confirm the EAP attribute ID and processing order explicitly before it will
touch anything. Everything else (backup, existing-policy listing, the
NAS-Port-Type/Windows-Groups conditions) is resolved and applied automatically.

## Rollback

- **AD CS template**: `Remove-ADCSTemplate -DisplayName "Contoso Intune iPad WiFi"` (module: ADCSTemplate), and `certutil -config <CA> -SetCATemplates -ContosoIntuneIPadWiFi` to unpublish.
- **NDES**: `Uninstall-AdcsNetworkDeviceEnrollmentService`.
- **NPS**: re-import the timestamped backup from script 3's `-BackupDirectory` (default `C:\ProgramData\Contoso-NPS-Backups`) with `netsh nps import filename="<backup>.xml"`. This **replaces the entire NPS config** with the backed-up state, so use it as a full rollback, not a partial undo.
- **Intune**: delete the three profiles created by script 4 from the Intune admin center (Devices > Configuration), or via Graph `DELETE /deviceManagement/deviceConfigurations/{id}`.

## Testing checklist (pilot iPad)

1. iPad checks in and installs the Root CA, SCEP, and Wi-Fi profiles (Settings > General > VPN & Device Management).
2. iPad joins `Contoso-Secure` automatically with no password prompt.
3. NPS event log (or `nps.msc` accounting) shows the connection authenticated via EAP-TLS, matched by the new policy, not falling through to the PEAP policy.
4. Existing Windows machines still authenticate normally via the untouched PEAP policy.

Only after this passes on one device should you widen the Intune group
assignment and, if used, the NPS `Windows-Groups` condition to the full iPad fleet.
