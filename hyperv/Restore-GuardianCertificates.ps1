<#
.SYNOPSIS
  Imports the guardian certificates exported by Backup-GuardianCertificates.ps1 on a new or reinstalled host.
.DESCRIPTION
  Do it BEFORE starting (or restoring/importing) the VMs that have a vTPM. If the host already created its
  own guardian, both coexist: Hyper-V uses the one that matches each VM's key protector.
.EXAMPLE
  .\Restore-GuardianCertificates.ps1 -Source D:\safe\vtpm-guardian
#>
param([Parameter(Mandatory)] [string] $Source)
$ErrorActionPreference = 'Stop'
$pw = Read-Host -AsSecureString 'PFX password'
Get-ChildItem (Join-Path $Source '*.pfx') | ForEach-Object {
  Import-PfxCertificate -FilePath $_.FullName -CertStoreLocation 'Cert:\LocalMachine\Shielded VM Local Certificates' -Password $pw -Exportable | Out-Null
}
Get-ChildItem 'Cert:\LocalMachine\Shielded VM Local Certificates' | Select-Object Thumbprint, Subject, HasPrivateKey, NotAfter
