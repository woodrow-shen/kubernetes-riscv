#!/usr/bin/env bash
# Step 6-7 of the runbook: transfer artifacts to the running VM, provision
# it, and initialize the cluster with Flannel. Run on the HOST after the
# VM is booted (run-vm.sh) and SSH is up.
set -euo pipefail
cd "$(dirname "$0")"

SSHOPT=(-i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
run() { ssh "${SSHOPT[@]}" ubuntu@localhost "$@"; }

echo "=== Wait for VM SSH + cloud-init ==="
until run true 2>/dev/null; do sleep 10; done
run 'cloud-init status --wait'

echo "=== Transfer artifacts ==="
scp "${SSHOPT[@]/-p/-P}" -r bin images/k8s-riscv64-images.tar \
  images/flannel-riscv64.tar cni-plugins-linux-riscv64-v1.9.1.tgz \
  kube-flannel.yml provision.sh ubuntu@localhost:

echo "=== Provision node ==="
run 'chmod +x provision.sh && sudo ./provision.sh'
run 'sudo ctr -n k8s.io images import flannel-riscv64.tar >/dev/null'

echo "=== kubeadm init (can take several minutes under TCG) ==="
run 'sudo kubeadm init --config /home/ubuntu/kubeadm-config.yaml'
run 'mkdir -p $HOME/.kube && sudo cp /etc/kubernetes/admin.conf $HOME/.kube/config \
  && sudo chown $(id -u):$(id -g) $HOME/.kube/config \
  && kubectl taint nodes --all node-role.kubernetes.io/control-plane-'

echo "=== Deploy Flannel (community image on all three containers) ==="
run 'kubectl apply -f kube-flannel.yml
F=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64
kubectl -n kube-flannel set image daemonset/kube-flannel-ds \
  kube-flannel=$F install-cni-plugin=$F install-cni=$F'

echo "=== Done. Watch convergence with: ==="
echo "  ssh ${SSHOPT[*]} ubuntu@localhost kubectl get pods -A -w"
