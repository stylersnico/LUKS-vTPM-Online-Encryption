#!/bin/bash
# Runs on the VM. If /boot lives on the root filesystem: recycles the swap partition as an ext4 /boot,
# replaces the swap with /swapfile (inside root, so encrypted) and reinstalls GRUB.
set -euo pipefail
ROOTSRC=$(findmnt -no SOURCE /)
B=/root/bak-luks-$(date +%Y%m%d); mkdir -p "$B"
cp -a /etc/fstab /etc/default/grub /etc/initramfs-tools "$B/"; cp -a /etc/crypttab "$B/" 2>/dev/null || true
if [ -n "$(findmnt -no SOURCE /boot 2>/dev/null)" ] && [ "$(findmnt -no SOURCE /boot)" != "$ROOTSRC" ]; then
  echo "/boot already separate, nothing to do"; exit 0; fi
BLID=$(ls /boot/efi/EFI | grep -v -i '^boot$' | head -1)     # debian, ubuntu...
SW=$(swapon --show=NAME,TYPE --noheadings | awk '$2=="partition"{print $1; exit}')
SWUUID=$(blkid -s UUID -o value "$SW")
DISK=/dev/$(lsblk -no PKNAME "$SW"); PNUM=$(cat /sys/class/block/$(basename "$SW")/partition)
[ -e /swapfile ] || { fallocate -l 4G /swapfile; chmod 600 /swapfile; mkswap /swapfile >/dev/null; }
swapon /swapfile 2>/dev/null || true
swapoff "$SW"
echo "RESUME=none" > /etc/initramfs-tools/conf.d/resume       # otherwise the initramfs waits for the old swap
sfdisk --part-type "$DISK" "$PNUM" linux || true              # "re-read failed: busy" is expected
wipefs -a "$SW"; mkfs.ext4 -q -L boot "$SW"
BOOTUUID=$(blkid -s UUID -o value "$SW")
mkdir -p /mnt/newboot; mount "$SW" /mnt/newboot
cp -ax /boot/. /mnt/newboot/; mkdir -p /mnt/newboot/efi; umount /mnt/newboot
sed -i "/$SWUUID/d" /etc/fstab
awk -v u="$BOOTUUID" '/[[:space:]]\/boot\/efi[[:space:]]/ && !d {print "UUID=" u " /boot ext4 defaults 0 2"; d=1} {print}' /etc/fstab > /etc/fstab.new
grep -q "UUID=$BOOTUUID" /etc/fstab.new || echo "UUID=$BOOTUUID /boot ext4 defaults 0 2" >> /etc/fstab.new
mv /etc/fstab.new /etc/fstab
grep -q '^/swapfile ' /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
systemctl daemon-reload                                        # otherwise systemd unmounts the new /boot right away
umount /boot/efi; mount /boot; mount /boot/efi
findmnt /boot >/dev/null && findmnt /boot/efi >/dev/null
grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="$BLID"
update-grub
grep -q "$BOOTUUID" /boot/efi/EFI/$BLID/grub.cfg || { echo "the GRUB stub on the ESP does not point to the new /boot"; exit 1; }
echo "BOOT-SPLIT OK /boot=$SW ($BOOTUUID)"
