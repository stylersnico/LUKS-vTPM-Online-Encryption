#!/bin/bash
# Runs on the VM once the online encryption is done. Reads the recovery passphrase on stdin (no newline).
# Adds the passphrase (argon2id), binds the TPM2 (PCR 7), removes the temporary key and the one-shot bits,
# rebuilds the initramfs and writes /root/luks-header.img (to copy off the VM, then shred).
set -euo pipefail
DEV=$(cryptsetup status root_crypt | awk '/device:/{print $2}')
K=/etc/luks-init/tmp.key
[ -f /etc/luks-init/reencrypt.done ] || { echo "encryption not finished"; exit 1; }
[ "$(cryptsetup luksDump "$DEV" | grep -c online-reencrypt)" -eq 0 ] || { echo "reencryption still running"; exit 1; }
PASS=$(cat)
[ ${#PASS} -ge 20 ] || { echo "passphrase too short"; exit 1; }
printf '%s' "$PASS" | cryptsetup luksAddKey --key-file "$K" "$DEV" /dev/stdin
printf '%s' "$PASS" | cryptsetup open --test-passphrase --key-file /dev/stdin "$DEV"
clevis luks bind -y -d "$DEV" -k "$K" tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
SLOT=$(clevis luks list -d "$DEV" | awk -F: '/tpm2/{print $1; exit}')
clevis luks pass -d "$DEV" -s "$SLOT" | cryptsetup open --test-passphrase --key-slot "$SLOT" --key-file - "$DEV"
cryptsetup luksRemoveKey "$DEV" "$K"
systemctl disable luks-reencrypt.service 2>/dev/null || true
rm -f /etc/systemd/system/luks-reencrypt.service; systemctl daemon-reload
rm -f /etc/initramfs-tools/hooks/luks-init /etc/initramfs-tools/scripts/init-premount/luks-init
shred -u "$K"; rm -rf /etc/luks-init
update-initramfs -u -k all 2>&1 | grep -E "Generating|ERROR" || true
for f in /boot/initrd.img-*; do
  [ "$(lsinitramfs "$f" | grep -c -E "luks-init|tmp.key")" -eq 0 ] || { echo "$f still contains the key"; exit 1; }
  [ "$(lsinitramfs "$f" | grep -c clevis-decrypt-tpm2)" -gt 0 ] || { echo "$f has no clevis-tpm2"; exit 1; }
done
# old /boot content hidden under the root filesystem
mkdir -p /mnt/rootbind; mount --bind / /mnt/rootbind
find /mnt/rootbind/boot -mindepth 1 -maxdepth 1 ! -name efi -exec rm -rf {} +
umount /mnt/rootbind; rmdir /mnt/rootbind
rm -f /root/luks-header.img
cryptsetup luksHeaderBackup "$DEV" --header-backup-file /root/luks-header.img; chmod 400 /root/luks-header.img
cryptsetup luksDump "$DEV" | sed -n '/^Keyslots:/,$p' | grep -E "^\s+[0-9]+: |PBKDF:|clevis|Keyslot:"
echo "FINALIZE OK dev=$DEV tpm2-slot=$SLOT"
