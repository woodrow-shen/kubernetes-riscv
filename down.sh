#!/usr/bin/env bash
# Gracefully shut down all lab VMs (worker first, then CP).
set -uo pipefail
cd "$(dirname "$0")"
SSHOPT=(-i lab_ed25519 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
for port in 2223 2222; do
  ssh "${SSHOPT[@]}" -p $port ubuntu@localhost 'sudo poweroff' 2>/dev/null && echo "poweroff sent to :$port" || true
done
SECONDS=0
# match on the disk file, not the cpu model: KVM runs -cpu host
until ! pgrep -f "qemu-system-riscv64.*disk.qcow2" >/dev/null; do
  if [ $SECONDS -gt 420 ]; then
    echo "forcing remaining VMs"
    kill $(pgrep -f "qemu-system-riscv64.*disk.qcow2") 2>/dev/null
    sleep 5; break
  fi
  sleep 15
done
echo "all VMs down"
