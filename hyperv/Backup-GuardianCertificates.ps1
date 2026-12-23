<#
.SYNOPSIS
  Exports the local Hyper-V guardian certificates (UntrustedGuardian) WITH their private keys.
.DESCRIPTION
  The vTPM of a (non-shielded) VM is encrypted in its .vmgs file, protected by the VM key protector,
  which is tied to the host's local guardian: two certificates in
  Cert:\LocalMachine\Shielded VM Local Certificates (valid 10 years).
  Without them (and their private keys) the vTPM can't be read: Hyper-V reinstall, restore of the VM
  on another host, import elsewhere. LUKS then falls back to the recovery passphrase at the console.
  Store the output (and its password) OFF the host and separately from the VM backups.
.EXAMPLE
  .\Backup-GuardianCertificates.ps1 -Destination D:\safe\vtpm-guardian
#>
param([Parameter(Mandatory)] [string] $Destination)
$ErrorActionPreference = 'Stop'
$certs = @(Get-ChildItem 'Cert:\LocalMachine\Shielded VM Local Certificates')
if ($certs.Count -eq 0) { throw 'no guardian certificate (no vTPM enabled yet?)' }
$pw = Read-Host -AsSecureString 'PFX password'
New-Item -ItemType Directory -Force $Destination | Out-Null
foreach ($c in $certs) {
  if (-not $c.HasPrivateKey) { throw "no private key: $($c.Thumbprint)" }
  Export-PfxCertificate -Cert $c -FilePath (Join-Path $Destination "$($c.Thumbprint).pfx") -Password $pw | Out-Null
  "$($c.Thumbprint) | $($c.Subject) | expires $($c.NotAfter.ToString('yyyy-MM-dd'))"
}
Get-HgsGuardian | ForEach-Object { "Guardian: $($_.Name)" }
"Exported to $Destination. Move it off this host."
