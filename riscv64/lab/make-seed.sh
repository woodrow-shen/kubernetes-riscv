#!/usr/bin/env bash
# Generate the SSH key and cloud-init seed ISOs (runbook steps 4c-4d).
#
# Usage: ./make-seed.sh [cp|worker|all]     (default: cp)
#
# Creates lab_ed25519 (if missing), user-data/meta-data, and seed.iso for
# the control plane; worker-* equivalents for the worker. Safe to re-run:
# the key is kept, seeds are rebuilt. A rebuilt seed only takes effect on
# a FRESH disk (cloud-init runs once per instance-id).
set -euo pipefail
cd "$(dirname "$0")"

# genisoimage / mkisofs / xorrisofs share the CLI we use (incl. -graft-points)
for t in genisoimage mkisofs xorrisofs; do
  command -v "$t" >/dev/null && MKISO="$t" && break
done
[ -n "${MKISO:-}" ] || { echo "ERROR: need genisoimage, mkisofs or xorrisofs" >&2; exit 1; }

[ -f lab_ed25519 ] || ssh-keygen -t ed25519 -f lab_ed25519 -N "" -C riscv64-qemu-lab
PUBKEY=$(cat lab_ed25519.pub)

write_user_data() { # $1 = output file
  cat > "$1" <<EOF
#cloud-config
users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - ${PUBKEY}
package_update: true
packages:
  - containerd
  - socat
  - conntrack
  - ebtables
  - ethtool
  - iptables
runcmd:
  - printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf
  - modprobe overlay
  - modprobe br_netfilter
  - printf 'net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\nnet.ipv4.ip_forward = 1\n' > /etc/sysctl.d/k8s.conf
  - sysctl --system
  # keep apt quiet: background upgrades fight provisioning for the dpkg lock
  - systemctl disable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer || true
EOF
}

make_cp() {
  printf 'instance-id: riscv64-k8s-lab\nlocal-hostname: riscv64-k8s\n' > meta-data
  write_user_data user-data
  "$MKISO" -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data
  echo "seed.iso ready (CP: riscv64-k8s)"
}

make_worker() {
  printf 'instance-id: riscv64-k8s-worker\nlocal-hostname: riscv64-worker\n' > worker-meta-data
  write_user_data worker-user-data
  # cloud-init requires the files to be NAMED user-data/meta-data inside
  # the ISO; -graft-points maps our worker-* files onto those names.
  "$MKISO" -quiet -output worker-seed.iso -volid cidata -joliet -rock \
    -graft-points user-data=worker-user-data meta-data=worker-meta-data
  echo "worker-seed.iso ready (worker: riscv64-worker)"
}

case "${1:-cp}" in
  cp)     make_cp ;;
  worker) make_worker ;;
  all)    make_cp; make_worker ;;
  *) echo "Usage: $0 [cp|worker|all]" >&2; exit 1 ;;
esac
