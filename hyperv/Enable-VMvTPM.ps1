<#
.SYNOPSIS
  Enables the vTPM of a Hyper-V Generation 2 VM (local key protector), turns on "Encrypt state and VM
  migration traffic", optionally takes a checkpoint, and starts the VM again.
.DESCRIPTION
  Run in an elevated PowerShell on the Hyper-V host. The VM is shut down (ACPI) if it is running:
  the TPM and the state encryption can only be changed while it is off.
  The checkpoint is the rollback for the encryption. It grows by the FULL size of the encrypted partition
  (every block is rewritten) and holds the data IN CLEAR: delete it as soon as the VM is validated.
  Use -NoCheckpoint when the host lacks space for it, and take an Export-VM to another disk instead.
.EXAMPLE
  .\Enable-VMvTPM.ps1 -VMName 'web01'
  .\Enable-VMvTPM.ps1 -VMName 'web01' -NoCheckpoint
#>
param(
  [Parameter(Mandatory)] [string] $VMName,
  [switch] $NoCheckpoint
)
$ErrorActionPreference = 'Stop'
$vm = Get-VM -Name $VMName
if ($vm.Generation -ne 2) { throw 'Generation 1 VM: no vTPM possible' }
$fw = Get-VMFirmware -VM $vm
"SecureBoot=$($fw.SecureBoot) Template=$($fw.SecureBootTemplate)"
$disk = (Get-VMHardDiskDrive -VM $vm | Select-Object -First 1).Path
$drv = (Split-Path -Qualifier $disk).TrimEnd(':')
"Disk=$disk  Free on ${drv}: $([math]::Round((Get-PSDrive $drv).Free/1GB)) GB"
if ($vm.State -ne 'Off') {
  Stop-VM -VM $vm -Force
  $i = 0; while ((Get-VM -Name $VMName).State -ne 'Off') { Start-Sleep 5; $i++; if ($i -gt 60) { throw 'shutdown took more than 5 min' } }
  'VM stopped'
}
if ((Get-VMSecurity -VM $vm).TpmEnabled) { 'TPM already enabled' } else {
  Set-VMKeyProtector -VM $vm -NewLocalKeyProtector
  Enable-VMTPM -VM $vm
  'TPM enabled'
}
# Not switched on by Enable-VMTPM, and only possible while the VM is off.
Set-VMSecurity -VM $vm -EncryptStateAndVmMigrationTraffic $true
if (-not $NoCheckpoint) {
  Checkpoint-VM -VM $vm -SnapshotName "before-LUKS-$(Get-Date -Format yyyyMMdd-HHmm)"
}
Start-VM -VM $vm
$s = Get-VMSecurity -VM $vm
"TpmEnabled=$($s.TpmEnabled) EncryptStateAndVmMigrationTraffic=$($s.EncryptStateAndVmMigrationTraffic)"
Get-VMSnapshot -VM $vm | ForEach-Object { "Checkpoint: $($_.Name) ($($_.CreationTime))" }
"State: $((Get-VM -Name $VMName).State)"
''
'First vTPM on this host? Back up the guardian certificates now: .\Backup-GuardianCertificates.ps1'
