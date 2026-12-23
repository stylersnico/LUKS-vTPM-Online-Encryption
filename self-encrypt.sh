#!/bin/bash
# Same steps as luks-vtpm-encrypt.sh, but run ON the VM itself, for the one host the orchestrator can't
# drive (e.g. the admin VM that encrypts the others: it can't survive its own reboots).
# A state file + a systemd unit resume the next step at each boot, then the unit disables itself.
#
# Usage (root, on the VM, vTPM already enabled, scripts in ./vm next to this file):
#   ./self-encrypt.sh install     # installs the unit and starts; the VM reboots twice by itself
# Log: /root/luks-self/run.log   Keys: /root/luks-self/keys/ (copy them OFF the VM afterwards)
set -uo pipefail
HERE=$(dirname "$(readlink -f "$0")"); W=/root/luks-self; T=/root/luks-tools; KD=$W/keys
ST=$W/state; LOG=$W/run.log; UNIT=/etc/systemd/system/luks-self.service
if [ "${1:-}" = install ]; then
  install -d -m 700 "$W" "$T"
  for f in 00-precheck.sh 01-boot-split.sh 01b-boot-to-esp.sh 02-luks-prepare.sh 03-luks-finalize.sh; do install -m 700 "$HERE/vm/$f" "$T/$f"; done
  install -m 700 "$0" "$W/self-encrypt.sh"
  cat > "$UNIT" <<U
[Unit]
Description=Self LUKS vTPM encryption (resumes after each reboot)
After=network-online.target luks-reencrypt.service

[Service]
Type=simple
ExecStart=$W/self-encrypt.sh
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
U
  systemctl daemon-reload; systemctl enable luks-self.service; systemctl start --no-block luks-self.service
  echo "started, follow $LOG"; exit 0
fi
exec >>"$LOG" 2>&1
step() { echo; echo "=== $(date +%T) $*"; }
fail() { echo "FAILED: $*"; echo failed > "$ST"; systemctl disable luks-self.service; exit 1; }
state=$(cat "$ST" 2>/dev/null || echo start)
case "$state" in
start)
  step "prechecks"; PRE=$("$T/00-precheck.sh") || fail "precheck: $PRE"; echo "$PRE"
  if echo "$PRE" | grep -q "^BOOTMODE=esp"; then
    step "/boot into the ESP"; "$T/01b-boot-to-esp.sh" 2>&1 | tail -4; [ "${PIPESTATUS[0]}" = 0 ] || fail boot-to-esp
    echo prepare > "$ST"; sync; step "validation reboot for /boot in the ESP"; systemctl reboot; exit 0
  fi
  step "separate /boot"; "$T/01-boot-split.sh" 2>&1 | tail -3; [ "${PIPESTATUS[0]}" = 0 ] || fail boot-split
  ;&
prepare)
  if [ "$state" = prepare ]; then findmnt /boot >/dev/null && findmnt /boot/efi >/dev/null || fail "/boot not mounted"; fi
  step "LUKS preparation"; "$T/02-luks-prepare.sh" 2>&1 | tail -2; [ "${PIPESTATUS[0]}" = 0 ] || fail luks-prepare
  install -d -m 700 "$KD"
  ( umask 077; [ -s "$KD/recovery-passphrase.txt" ] || { x=$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'abcdefghijkmnpqrstuvwx23456789'); echo "${x:0:40}"; } > "$KD/recovery-passphrase.txt" )
  echo reboot1 > "$ST"; sync
  step "reboot 1 (LUKS2 init in the initramfs)"; systemctl reboot ;;
reboot1)
  step "after reboot 1"; grep "luks-init:" /run/luks-init.log
  grep -q "luks-init: opened" /run/luks-init.log || fail "LUKS init failed, root still in clear (/run/luks-init.log)"
  step "online encryption"
  while [ "$(systemctl is-active luks-reencrypt)" = activating ]; do
    journalctl -u luks-reencrypt -b -o cat --no-pager | grep -o "Progress:[^G]*GiB[^,]*" | tail -1; sleep 60; done
  test -f /etc/luks-init/reencrypt.done || fail "luks-reencrypt failed"
  step "finalisation"; tr -d '\n' < "$KD/recovery-passphrase.txt" | "$T/03-luks-finalize.sh" || fail finalize
  install -m 400 /root/luks-header.img "$KD/luks-header.img" && shred -u /root/luks-header.img
  ( umask 077; cryptsetup luksDump "$(cryptsetup status root_crypt | awk '/device:/{print $2}')" > "$KD/luksDump.txt" ); chmod 400 "$KD"/*
  echo reboot2 > "$ST"; sync
  step "reboot 2 (TPM unlock without any input)"; systemctl reboot ;;
reboot2)
  step "after reboot 2"; lsblk -o NAME,FSTYPE,MOUNTPOINTS; swapon --show --noheadings
  [ "$(findmnt -no SOURCE /)" = /dev/mapper/root_crypt ] || fail "root is not on root_crypt"
  systemctl --failed --no-legend
  rm -rf "$T"; systemctl disable luks-self.service; rm -f "$UNIT"; systemctl daemon-reload; echo done > "$ST"
  step "DONE: copy $KD off this VM now" ;;
*) echo "state $state: nothing to do" ;;
esac
