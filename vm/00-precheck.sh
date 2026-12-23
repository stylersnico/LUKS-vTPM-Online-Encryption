#!/bin/bash
# Runs on the VM (root). Checks that the VM is eligible. Non-zero exit = STOP.
# Prints BOOTMODE=swap (recycle the swap partition as /boot) or BOOTMODE=esp (put /boot in the ESP).
set -uo pipefail
fail() { echo "PRECHECK FAIL: $*"; exit 1; }
ROOTSRC=$(findmnt -no SOURCE /)
[ -d /sys/firmware/efi ] || fail "not booted in UEFI mode (Generation 1 VM?)"
[ -e /dev/tpmrm0 ] || fail "no TPM 2.0 (enable the TPM in Hyper-V)"
[[ "$(mokutil --sb-state 2>/dev/null)" == *"SecureBoot enabled"* ]] || echo "WARN: Secure Boot is off (PCR 7 means little)"
command -v update-initramfs >/dev/null || fail "initramfs-tools required (dracut is not supported)"
[ "$(findmnt -no FSTYPE /)" = ext4 ] || fail "root is not ext4"
case "$ROOTSRC" in /dev/sd*[0-9]|/dev/vd*[0-9]|/dev/nvme*p[0-9]*) ;; *) fail "root '$ROOTSRC' is not a plain partition (LVM/mapper?)";; esac
[ "$(lsblk -no TYPE "$ROOTSRC")" = part ] || fail "root is not a partition"
[ -s /etc/crypttab ] && grep -qv '^\s*#' /etc/crypttab && fail "/etc/crypttab is not empty: already encrypted?"
if [ "$(findmnt -no SOURCE /boot 2>/dev/null)" = "" ] || [ "$(findmnt -no SOURCE /boot)" = "$ROOTSRC" ]; then
  SW=$(swapon --show=NAME,TYPE --noheadings | awk '$2=="partition"{print $1; exit}')
  if [ -n "$SW" ]; then
    [ "$(blockdev --getsize64 "$SW")" -ge 536870912 ] || fail "swap partition $SW < 512M"
    echo "INFO: /boot will move to $SW"; echo "BOOTMODE=swap"
  else
    [ "$(findmnt -no FSTYPE /boot/efi 2>/dev/null)" = vfat ] || fail "/boot on root, no swap partition to recycle, no vfat ESP"
    NEED=$(( $(du -sxm /boot | cut -f1) + 300 )); FREE=$(df -m --output=avail /boot/efi | tail -1)
    [ "$FREE" -ge "$NEED" ] || fail "/boot on root, no swap partition to recycle, ESP too small (${FREE}M < ${NEED}M)"
    echo "INFO: /boot will go into the ESP (${FREE}M free, ${NEED}M needed)"; echo "BOOTMODE=esp"
  fi
fi
FREE=$(df --output=avail -B1 / | tail -1)
[ "$FREE" -ge $((6*1024*1024*1024)) ] || fail "less than 6G free on / (4G swapfile + margin)"
MEM=$(awk '/MemTotal/{print $2}' /proc/meminfo); [ "$MEM" -ge 1900000 ] || fail "RAM < 2G (argon2id)"
echo "PRECHECK OK root=$ROOTSRC"
