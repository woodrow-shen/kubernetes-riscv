#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
SSHOPT=(-i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
run() { ssh "${SSHOPT[@]}" ubuntu@localhost "$@"; }

echo "=== [1/4] wait for SSH ==="
until run true 2>/dev/null; do sleep 15; done
echo "=== [2/4] wait for cloud-init ==="
run 'cloud-init status --wait'
echo "=== [3/4] transfer artifacts ==="
run 'mkdir -p debs'
scp "${SSHOPT[@]/-p/-P}" packaging/out/*.deb ubuntu@localhost:debs/
scp "${SSHOPT[@]/-p/-P}" images/k8s-riscv64-images.tar images/flannel-riscv64.tar \
  kube-flannel.yml provision-deb.sh ubuntu@localhost:
echo "=== [4/4] provision from debs ==="
run 'chmod +x provision-deb.sh && sudo ./provision-deb.sh'
echo "DEB_PROVISION_DONE"
