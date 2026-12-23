#!/bin/bash
# Runs on the VM. Installs the packages, a temporary key, a one-shot initramfs script
# (in-place LUKS2 init at the next boot) and the service that then encrypts online.
set -euo pipefail
NAME=root_crypt
ROOTPART=$(findmnt -no SOURCE /)
[ "$(findmnt -no SOURCE /boot)" != "$ROOTPART" ] || { echo "/boot must be separate"; exit 1; }
[ "$(blkid -s TYPE -o value "$ROOTPART")" = ext4 ] || { echo "root is not ext4"; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq cryptsetup cryptsetup-initramfs clevis clevis-luks clevis-tpm2 clevis-initramfs tpm2-tools uuid-runtime >/dev/null
PARTUUID=$(blkid -s PARTUUID -o value "$ROOTPART")
LUKS_UUID=$(uuidgen)
install -d -m 700 /etc/luks-init
head -c 64 /dev/urandom > /etc/luks-init/tmp.key; chmod 400 /etc/luks-init/tmp.key
printf 'DEV=/dev/disk/by-partuuid/%s\nLUKS_UUID=%s\nNAME=%s\n' "$PARTUUID" "$LUKS_UUID" "$NAME" > /etc/luks-init/luks-init.conf
echo "UMASK=0077" > /etc/initramfs-tools/conf.d/umask
grep -qx dm_crypt /etc/initramfs-tools/modules || echo dm_crypt >> /etc/initramfs-tools/modules
echo "$NAME UUID=$LUKS_UUID none luks,discard,initramfs" >> /etc/crypttab

cat > /etc/initramfs-tools/hooks/luks-init <<'H'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac
. /usr/share/initramfs-tools/hook-functions
[ -f /etc/luks-init/tmp.key ] || exit 0
mkdir -p "$DESTDIR/luks-init"
cp /etc/luks-init/tmp.key /etc/luks-init/luks-init.conf "$DESTDIR/luks-init/"
for b in /usr/sbin/e2fsck /usr/sbin/resize2fs /usr/sbin/dumpe2fs /usr/sbin/blkid /usr/sbin/cryptsetup; do copy_exec "$b"; done
H
chmod 755 /etc/initramfs-tools/hooks/luks-init

mkdir -p /etc/initramfs-tools/scripts/init-premount
cat > /etc/initramfs-tools/scripts/init-premount/luks-init <<'S'
#!/bin/sh
# One-shot: in-place LUKS2 init of the (not yet mounted) root, then open it.
# Any failure before the header is written leaves a plain, bootable ext4 root.
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0;; esac
CONF=/luks-init/luks-init.conf
[ -f "$CONF" ] || exit 0
. "$CONF"
KEY=/luks-init/tmp.key
mkdir -p /run/cryptsetup
log() { echo "luks-init: $*" >> /run/luks-init.log; echo "luks-init: $*" > /dev/kmsg 2>/dev/null || true; }
i=0; while [ ! -b "$DEV" ] && [ $i -lt 120 ]; do sleep 1; i=$((i+1)); done
[ -b "$DEV" ] || { log "device $DEV not found, skipping"; exit 0; }
if cryptsetup isLuks "$DEV"; then
  log "$DEV already LUKS"
else
  TYPE=$(blkid -s TYPE -o value "$DEV")
  [ "$TYPE" = ext4 ] || { log "unexpected fs type '$TYPE', skipping"; exit 0; }
  e2fsck -f -p "$DEV" >> /run/luks-init.log 2>&1; rc=$?
  [ $rc -le 1 ] || { log "e2fsck rc=$rc, skipping"; exit 0; }
  BS=$(dumpe2fs -h "$DEV" 2>/dev/null | sed -n 's/^Block size: *//p')
  KDEV=$(basename "$(readlink -f "$DEV")")
  SZ=$(( $(cat /sys/class/block/$KDEV/size) * 512 ))
  NB=$(( (SZ - 33554432) / BS ))
  log "shrinking ext4 on $DEV to $NB x $BS"
  resize2fs "$DEV" "$NB" >> /run/luks-init.log 2>&1 || { log "resize2fs failed, skipping"; exit 0; }
  log "initialising LUKS2 (uuid $LUKS_UUID)"
  # --disable-blkid: a leftover 'dos' signature at 0x1fe (unused ext4 boot area) makes the
  # init fail with the misleading "contains broken LUKS metadata".
  cryptsetup reencrypt --encrypt --type luks2 --init-only --reduce-device-size 32M \
    --uuid "$LUKS_UUID" --key-file "$KEY" --batch-mode --disable-blkid "$DEV" >> /run/luks-init.log 2>&1 \
    || { log "cryptsetup init failed"; exit 0; }
fi
cryptsetup open --allow-discards --key-file "$KEY" "$DEV" "$NAME" >> /run/luks-init.log 2>&1 \
  && log "opened /dev/mapper/$NAME" || log "open failed"
exit 0
S
chmod 755 /etc/initramfs-tools/scripts/init-premount/luks-init

cat > /etc/systemd/system/luks-reencrypt.service <<U
[Unit]
Description=Resume online LUKS2 encryption of the root partition
ConditionPathExists=/etc/luks-init/tmp.key
ConditionPathExists=!/etc/luks-init/reencrypt.done
After=local-fs.target

[Service]
Type=oneshot
Nice=10
IOSchedulingClass=idle
ExecStart=/usr/sbin/cryptsetup reencrypt --resume-only --progress-frequency 60 --key-file /etc/luks-init/tmp.key /dev/disk/by-uuid/$LUKS_UUID
ExecStartPost=/usr/bin/touch /etc/luks-init/reencrypt.done

[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable luks-reencrypt.service 2>/dev/null
# "ERROR: Couldn't resolve device UUID=..." is expected: the header does not exist yet.
update-initramfs -u -k all 2>&1 | grep Generating || true
[ "$(lsinitramfs "/boot/initrd.img-$(uname -r)" | grep -c luks-init/tmp.key)" -gt 0 ] || { echo "key missing from the initramfs"; exit 1; }
echo "PREPARE OK LUKS_UUID=$LUKS_UUID"
