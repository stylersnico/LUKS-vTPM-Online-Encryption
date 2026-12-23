#!/bin/bash
# Variant of 01-boot-split.sh when there is NO swap partition to recycle (e.g. Ubuntu with /swap.img):
# /boot goes into a folder of the ESP (vfat), without touching the partition table.
#   ESP mounted on /efi; /boot = bind of /efi/boot; /boot/efi = bind of /efi (paths grub-install/shim expect).
# Reboot once afterwards and check that /boot and /boot/efi are mounted before going on.
set -euo pipefail
ROOTSRC=$(findmnt -no SOURCE /)
ESPDEV=$(findmnt -no SOURCE /boot/efi)
[ "$(findmnt -no FSTYPE /boot/efi)" = vfat ] || { echo "ESP is not vfat"; exit 1; }
[ -z "$(findmnt -no SOURCE /boot 2>/dev/null)" ] || [ "$(findmnt -no SOURCE /boot)" = "$ROOTSRC" ] || { echo "/boot already separate, nothing to do"; exit 0; }
NEED=$(( $(du -sxm /boot | cut -f1) + 300 )); FREE=$(df -m --output=avail /boot/efi | tail -1)
[ "$FREE" -ge "$NEED" ] || { echo "ESP too small: ${FREE}M free, ${NEED}M needed"; exit 1; }
ESPUUID=$(blkid -s UUID -o value "$ESPDEV")
BLID=$(ls /boot/efi/EFI | grep -v -i '^boot$' | head -1)
B=/root/bak-luks-$(date +%Y%m%d); mkdir -p "$B"; cp -a /etc/fstab /etc/default/grub /etc/initramfs-tools "$B/"; cp -a /etc/kernel-img.conf "$B/" 2>/dev/null || true
echo "RESUME=none" > /etc/initramfs-tools/conf.d/resume
# vfat: no vmlinuz/initrd.img symlinks
if [ -f /etc/kernel-img.conf ]; then sed -i '/^do_symlinks/d' /etc/kernel-img.conf; fi
echo "do_symlinks = no" >> /etc/kernel-img.conf
mkdir -p /boot/efi/boot
( cd /boot && find . -xdev -mindepth 1 -maxdepth 1 ! -name efi ! -type l -exec cp -a --no-preserve=ownership,mode {} /boot/efi/boot/ \; ) 2>&1 | grep -v "preserving" || true
mkdir -p /boot/efi/boot/efi
# fstab: ESP on /efi (0077), then the two binds
sed -i -E '\#[[:space:]]/boot/efi[[:space:]]#d' /etc/fstab
cat >> /etc/fstab <<F
UUID=$ESPUUID /efi vfat umask=0077,shortname=mixed,errors=remount-ro 0 1
/efi/boot /boot none bind,x-systemd.requires-mounts-for=/efi 0 0
/efi /boot/efi none bind,x-systemd.requires-mounts-for=/boot 0 0
F
mkdir -p /efi
systemctl daemon-reload
umount /boot/efi
mount /efi && mount /boot && mount /boot/efi
for m in /efi /boot /boot/efi; do findmnt "$m" >/dev/null || { echo "$m not mounted"; exit 1; }; done
[ -d /boot/efi/EFI/$BLID ] && [ -d /boot/grub ] || { echo "unexpected layout"; exit 1; }
grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="$BLID"
update-grub
grep -q "$ESPUUID" /boot/efi/EFI/$BLID/grub.cfg || { echo "the GRUB stub does not point to the ESP"; cat /boot/efi/EFI/$BLID/grub.cfg; exit 1; }
grep -q "prefix=(\$root)'/boot/grub'" /boot/efi/EFI/$BLID/grub.cfg || { echo "unexpected GRUB prefix"; cat /boot/efi/EFI/$BLID/grub.cfg; exit 1; }
grep -m2 -E "^\s+linux\s" /boot/grub/grub.cfg
echo "BOOT-TO-ESP OK ESP=$ESPDEV ($ESPUUID) bootloader-id=$BLID"
