# LUKS2 online encryption for Linux VMs on Hyper-V, unlocked by the vTPM

Encrypt the root filesystem of **running** Debian/Ubuntu VMs on Hyper-V with LUKS2, without reinstalling,
and have it unlocked at boot by the VM's virtual TPM (like BitLocker on Windows guests).

Field-tested in December 2026 on five production VMs (Debian 13 and Ubuntu 26.04, Hyper-V Generation 2,
Secure Boot with the "Microsoft UEFI Certificate Authority" template). Downtime per VM: one shutdown of about
a minute to enable the vTPM, then two reboots of about a minute. The encryption itself runs with the VM online.

## What you get

- Root on LUKS2 (aes-xts-plain64), unlocked at boot by **clevis tpm2** bound to **PCR 7** (Secure Boot state).
- A recovery passphrase (argon2id) in a second keyslot, for the Hyper-V console if the TPM refuses.
- A LUKS header backup and the recovery passphrase on the admin host.
- Left in clear: the ESP (required by UEFI) and `/boot` (GRUB can't open LUKS2/argon2 through the TPM).
  The swap becomes a `/swapfile` inside the encrypted root.

**Tested on Hyper-V only, but not tied to it.** The scripts that run inside the VM (`vm/`, `luks-vtpm-encrypt.sh`,
`self-encrypt.sh`) only need UEFI, Secure Boot and a TPM 2.0 seen by Linux (`/dev/tpmrm0`). They should work the same
with any virtual TPM (Proxmox/KVM with swtpm, VMware vTPM, …) or a physical one; the precheck already accepts virtio
disks (`/dev/vdX`). Only the `hyperv/` PowerShell scripts are Hyper-V specific: on another platform, enable the vTPM,
take your snapshot and protect the vTPM state with that platform's own tools. Feedback from other hypervisors welcome.

What it protects against: a copied virtual disk, backup or VM export leaving the host. What it doesn't:
someone who controls the hypervisor (the vTPM unlocks the VM for whoever runs it there).

## Requirements

Checked by `vm/00-precheck.sh`:

| Requirement | Why |
|---|---|
| UEFI (Generation 2), Secure Boot on | vTPM, meaningful PCR 7 |
| `/dev/tpmrm0` present | vTPM enabled in Hyper-V |
| Debian/Ubuntu with **initramfs-tools** (not dracut) | the scripts use initramfs-tools hooks |
| Root on **ext4**, on a **plain partition** (no LVM) | in-place shrink + LUKS |
| Empty `/etc/crypttab` | not already encrypted |
| A swap partition ≥ 512 MiB, **or** enough free space in the ESP | room for a clear `/boot` |
| ≥ 6 GiB free on `/`, ≥ 2 GiB RAM | 4 GiB swapfile, argon2id |

## Quick start

1. **On the Hyper-V host** (elevated PowerShell): `hyperv\Enable-VMvTPM.ps1 -VMName <vm>`.
   It shuts the VM down, enables the TPM and the state encryption, takes a checkpoint and starts the VM.
   On the first vTPM of the host, run `hyperv\Backup-GuardianCertificates.ps1` (see below).
2. **From an admin host** with root SSH access to the VM:
   ```bash
   KEYS_DIR=/root/luks-keys ./luks-vtpm-encrypt.sh <vm-address> <name>
   ```
   It stops at the first error. Keys end up in `$KEYS_DIR/<name>/` (mode 400).
3. Store the recovery passphrase and the header backup off that host (password manager, offline copy).
4. Delete the checkpoint once the VM is validated: `Get-VMSnapshot -VMName <vm> | Remove-VMSnapshot`.

The admin host itself can't be driven by the orchestrator (it can't survive its own reboots): see
[Encrypting the admin host](#encrypting-the-admin-host).

## How it works

1. **Room for /boot** (two variants, picked by the precheck):
   - `vm/01-boot-split.sh`: the swap partition is reformatted as ext4 and becomes `/boot`, a 4 GiB
     `/swapfile` replaces it (`RESUME=none`, otherwise the initramfs waits for the old swap). GRUB is reinstalled.
   - `vm/01b-boot-to-esp.sh`, when there is no swap partition (Ubuntu with `/swap.img`): the ESP is mounted
     on `/efi` (umask 0077), `/boot` becomes a bind of `/efi/boot` and `/boot/efi` a bind of `/efi`,
     `do_symlinks = no` (vfat), GRUB is reinstalled. The orchestrator reboots once to validate `/boot`.
2. **Preparation** (`vm/02-luks-prepare.sh`): packages (cryptsetup, clevis-tpm2, clevis-initramfs…),
   a random temporary key, a crypttab line with a **pre-generated** LUKS UUID and the `initramfs` option
   (without it the cryptroot hook ignores the entry), a **one-shot initramfs script** (`init-premount`)
   and a `luks-reencrypt` systemd service.
3. **Reboot 1**: in the initramfs, root not mounted yet, the one-shot script runs `e2fsck`, shrinks ext4
   by 32 MiB, runs `cryptsetup reencrypt --encrypt --type luks2 --init-only --reduce-device-size 32M`
   and opens the volume. The system boots on `/dev/mapper/root_crypt`.
4. **Online encryption**: the service runs `cryptsetup reencrypt --resume-only` (`Nice=10`, idle I/O class)
   while the VM keeps working.
5. **Finalisation** (`vm/03-luks-finalize.sh`, passphrase sent on stdin, never written on the VM):
   recovery keyslot, `clevis luks bind tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'`, temporary key and
   one-shot bits removed (shred), initramfs rebuilt and checked, old `/boot` content under root removed,
   `cryptsetup luksHeaderBackup`.
6. **Reboot 2** must need **no input at all**; then `findmnt -no SOURCE /` must say `/dev/mapper/root_crypt`.

Safety net: any failure **before** the LUKS header is written leaves a plain, bootable ext4 root.
It happened twice during testing, with no damage.

## Real numbers

About 120 MiB/s over the **whole partition** (not just the used space):

| VM | Size | Whole run | Note |
|---|---|---|---|
| monitoring | 46 GiB | ~17 min | encryption itself: 6 min |
| password manager | 28 GB | ~14 min | |
| web host | 349 GB | ~59 min | encryption: ~46 min, online; Export-VM instead of a checkpoint |
| SIEM (Ubuntu) | ~100 GB | ~30 min | `/boot` in the ESP, one extra reboot |
| admin host | 39 GB | ~15 min | `self-encrypt.sh` |

## Rollback: checkpoint or export

- The checkpoint grows by the **full size** of the partition (every block is rewritten) and contains the data
  **in clear**. Make sure the host has the space, and delete it as soon as the VM is validated.
- Not enough space: `Enable-VMvTPM.ps1 -NoCheckpoint`, and `Export-VM` the running VM to another disk
  as the rollback. Delete that export too once validated.

## Back up the guardian certificates

The vTPM of a non-shielded VM is encrypted in its `.vmgs` file, protected by the VM key protector, which is tied
to the host's local guardian (UntrustedGuardian): two certificates in
`Cert:\LocalMachine\Shielded VM Local Certificates`. **Without them and their private keys, the vTPM can't be
read**: Hyper-V reinstall, VM restored on another host, import elsewhere. The VM then waits for the recovery
passphrase at the console.

- `hyperv\Backup-GuardianCertificates.ps1 -Destination <folder>`: exports both as password-protected PFX.
  Keep them off the host and apart from the VM backups.
- `hyperv\Restore-GuardianCertificates.ps1 -Source <folder>`: on a new host, **before** starting the VMs.
  (Not tested end to end: no host was rebuilt.)

## Encrypting the admin host

`self-encrypt.sh install`, run as root on the VM itself (vTPM already enabled by hand, since it can't shut itself
down and start again). A state file and a `luks-self` unit replay the same steps across the reboots, then the unit
removes itself. Keys go to `/root/luks-self/keys/`: copy them off the VM. (The swap-partition path was used for
real; the ESP path follows the orchestrator's logic but was not run on this script.)

## Day-to-day and recovery

- **Kernel updates**: nothing to do. initramfs-tools includes clevis again, and PCR 7 doesn't depend on the kernel.
- **The TPM refuses** (Secure Boot template change, dbx update, VM moved without the guardian certificates):
  the initramfs asks for the passphrase on the Hyper-V console. The passphrase only uses `a-x` (no `l`/`o`) and
  `2-9`, so it types the same on QWERTY and QWERTZ; otherwise use Clipboard → Type clipboard text. Then bind the
  TPM again: `clevis luks regen -d /dev/sdX -s <slot>`.
- **New key protector** (`Set-VMKeyProtector -NewLocalKeyProtector`): the vTPM is reset, same `clevis luks regen`.
- **Damaged header**: `cryptsetup luksHeaderRestore /dev/sdX --header-backup-file luks-header.img`.

## Pitfalls met (already handled in the scripts)

- **"Device … contains broken LUKS metadata. Aborting operation."** Misleading: `--debug` shows a leftover
  `dos` partition signature at 0x1fe, in the unused ext4 boot area. Fix: `--disable-blkid` (the script checks
  itself that it really is ext4).
- `mkdir -p /run/cryptsetup` in the initramfs, otherwise no lock directory.
- `set -o pipefail` and SIGPIPE: `tr < /dev/urandom | head` and `lsinitramfs | grep -q` exit with 141.
  Generate secrets with `head -c 4096 /dev/urandom | tr -dc …`, count with `grep -c`.
- "Couldn't resolve device" while preparing is expected: the header doesn't exist yet.
- `systemd-cryptsetup` isn't always installed: the initramfs opens the root. Validate with `findmnt`, not the journal.
- `Set-VMSecurity -EncryptStateAndVmMigrationTraffic` is not switched on with the TPM and needs the VM off.
- Bash reads a script as it runs: don't edit the orchestrator while it's running, install a new version with a
  temporary file and `mv`.
- Debian and Ubuntu kernels have the TPM drivers built in: no module to add.

## Not covered

Not tested outside Hyper-V (see above). LVM or btrfs roots, dracut-based distributions, Generation 1 VMs, very large disks you can't afford to rewrite,
appliances (e.g. Home Assistant OS) and non-Linux guests.

## License

GPL-3.0, see [LICENSE](LICENSE).
