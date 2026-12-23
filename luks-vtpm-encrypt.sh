#!/bin/bash
# Orchestrator, run from an admin host: online LUKS2 encryption of the root filesystem of a Debian/Ubuntu
# Hyper-V Generation 2 VM, unlocked at boot by the vTPM (clevis, PCR 7).
# One "technical" reboot + one validation reboot (+ one more for the ESP variant).
# Keys are written to $KEYS_DIR/<NAME>/ on the admin host: recovery passphrase, LUKS header backup, luksDump.
#
# Usage: luks-vtpm-encrypt.sh <host> <name>
#   SSH_OPTS  extra ssh options (default: -o BatchMode=yes -o ConnectTimeout=5); the VM is reached as root
#   KEYS_DIR  where to store the keys (default: ./luks-keys)
# The vTPM must already be enabled (see hyperv/Enable-VMvTPM.ps1) and a checkpoint/export taken.
set -euo pipefail
HOST=$1; NAME=$2; HERE=$(dirname "$(readlink -f "$0")")
read -r -a OPTS <<< "${SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=5}"
SSH=(ssh "${OPTS[@]}" "root@$HOST")
KD=${KEYS_DIR:-./luks-keys}/$NAME
step() { echo; echo "=== $(date +%T) $*"; }
reboot_wait() {
  "${SSH[@]}" 'sync; systemd-run --on-active=3 systemctl reboot' >/dev/null
  sleep 25
  for i in $(seq 1 60); do "${SSH[@]}" true 2>/dev/null && { echo "VM up (~$((25+i*5))s)"; return 0; }; sleep 5; done
  echo "VM unreachable after 5 min: check the Hyper-V console (recovery passphrase in $KD)"; exit 1
}

step "copying the scripts"
"${SSH[@]}" 'install -d -m 700 /root/luks-tools'
for f in 00-precheck.sh 01-boot-split.sh 01b-boot-to-esp.sh 02-luks-prepare.sh 03-luks-finalize.sh; do
  "${SSH[@]}" "cat > /root/luks-tools/$f && chmod 700 /root/luks-tools/$f" < "$HERE/vm/$f"; done

step "prechecks"; PRE=$("${SSH[@]}" /root/luks-tools/00-precheck.sh); echo "$PRE"
if echo "$PRE" | grep -q "^BOOTMODE=esp"; then
  step "/boot into the ESP (no swap partition)"; "${SSH[@]}" /root/luks-tools/01b-boot-to-esp.sh 2>&1 | tail -4
  step "validation reboot for /boot in the ESP"; reboot_wait
  "${SSH[@]}" 'findmnt -no SOURCE /boot; findmnt -no SOURCE /boot/efi' || { echo "/boot not mounted after reboot"; exit 1; }
else
  step "separate /boot"; "${SSH[@]}" /root/luks-tools/01-boot-split.sh 2>&1 | tail -3
fi
step "LUKS preparation"; "${SSH[@]}" /root/luks-tools/02-luks-prepare.sh 2>&1 | tail -2

step "recovery passphrase -> $KD"
install -d -m 700 "$(dirname "$KD")" "$KD"
# a-x without l/o and 2-9: same keys on QWERTY and QWERTZ, easy to type in the Hyper-V console
( umask 077; [ -s "$KD/recovery-passphrase.txt" ] || { x=$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'abcdefghijkmnpqrstuvwx23456789'); echo "${x:0:40}"; } > "$KD/recovery-passphrase.txt" )

step "reboot 1 (LUKS2 init in the initramfs)"; reboot_wait
"${SSH[@]}" 'grep "luks-init:" /run/luks-init.log'
"${SSH[@]}" 'grep -q "luks-init: opened" /run/luks-init.log' || { echo "LUKS init failed, root still in clear (see /run/luks-init.log)"; exit 1; }

step "online encryption (luks-reencrypt service)"
while [ "$("${SSH[@]}" 'systemctl is-active luks-reencrypt' || true)" = activating ]; do
  "${SSH[@]}" 'journalctl -u luks-reencrypt -b -o cat --no-pager | grep -o "Progress:[^G]*GiB[^,]*" | tail -1' || true; sleep 60; done
"${SSH[@]}" 'test -f /etc/luks-init/reencrypt.done' || { echo "luks-reencrypt failed: journalctl -u luks-reencrypt"; exit 1; }
"${SSH[@]}" 'journalctl -u luks-reencrypt -b -o cat --no-pager | grep Finished | tail -1'

step "finalisation (recovery passphrase + TPM2 + cleanup)"
tr -d '\n' < "$KD/recovery-passphrase.txt" | "${SSH[@]}" /root/luks-tools/03-luks-finalize.sh

step "LUKS header backup"
( umask 077; "${SSH[@]}" 'cat /root/luks-header.img' > "$KD/luks-header.img" )
[ "$(sha256sum < "$KD/luks-header.img")" = "$("${SSH[@]}" 'sha256sum < /root/luks-header.img')" ] || { echo "header copy mismatch"; exit 1; }
"${SSH[@]}" 'shred -u /root/luks-header.img; cryptsetup luksDump $(cryptsetup status root_crypt | awk "/device:/{print \$2}")' > "$KD/luksDump.txt"
chmod 400 "$KD"/*

step "reboot 2 (TPM unlock without any input)"; reboot_wait
"${SSH[@]}" 'lsblk -o NAME,FSTYPE,MOUNTPOINTS; swapon --show --noheadings; systemctl --failed --no-legend; cryptsetup status root_crypt | head -1'
[ "$("${SSH[@]}" 'findmnt -no SOURCE /')" = /dev/mapper/root_crypt ] || { echo "root is not on root_crypt"; exit 1; }
[ -z "$("${SSH[@]}" 'systemctl --failed --no-legend')" ] || echo "WARNING: failed units (see above)"
"${SSH[@]}" 'rm -rf /root/luks-tools'
step "DONE: $NAME encrypted. Keys: $KD (store them off this host, e.g. in your password manager)."
