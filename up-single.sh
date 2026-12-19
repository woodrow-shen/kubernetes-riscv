#!/usr/bin/env bash
# Bring up a single-CP riscv64 Kubernetes cluster to fully green.
#
# Usage:
#   ./up-single.sh            existing disk: boot + recover to green
#   ./up-single.sh --fresh    rebuild disk, provision, kubeadm init, flannel
#
# Encodes all hard-won lessons: thermal-throttle warning, livez-race
# completion, stale-pod purge, dual-node-ready networking (eth1).
set -euo pipefail
cd "$(dirname "$0")"
SSHOPT=(-i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
run() { ssh "${SSHOPT[@]}" ubuntu@localhost "$@"; }

# Lesson: sustained TCG load power-throttles laptop hosts; everything
# then looks broken. Warn before wasting an hour.
# Only relevant on ACPI laptop hosts; servers have no platform_profile.
if [ -f /sys/firmware/acpi/platform_profile ]; then
  mhz=$(grep MHz /proc/cpuinfo | awk '{s+=$4;n++} END {printf "%d", s/n}')
  if [ "${mhz:-0}" -lt 1500 ]; then
    echo "WARNING: host CPU averaging ${mhz} MHz — likely power-throttled."
    echo "  Fix: echo performance | sudo tee /sys/firmware/acpi/platform_profile"
  fi
fi

FRESH=0
[ "${1:-}" = "--fresh" ] && FRESH=1
[ -f disk.qcow2 ] || FRESH=1
if [ "$FRESH" = 1 ]; then
  # a running VM holds the disk write-lock; shut everything down first
  pgrep -f "qemu-system-riscv64.*disk.qcow2" >/dev/null && ./down.sh
  ./prepare-disk.sh
fi

if ! pgrep -f "qemu.*file=disk.qcow2" >/dev/null; then
  VM_CPUS="${VM_CPUS:-8}" nohup ./run-cp.sh > cp-console.log 2>&1 &
  disown || true
  echo "[boot] CP VM starting (${VM_CPUS:-8} vCPU)..."
fi

echo "[1/4] waiting for SSH..."
until run true 2>/dev/null; do sleep 15; done

if [ "$FRESH" = 1 ]; then
  echo "[2/4] cloud-init (package install, several minutes under TCG)..."
  run 'cloud-init status --wait >/dev/null; sudo systemctl disable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true'
  echo "[3/4] provisioning + kubeadm init..."
  run 'mkdir -p /home/ubuntu'
  scp "${SSHOPT[@]/-p/-P}" -r bin images/k8s-riscv64-images.tar images/flannel-riscv64.tar \
    cni-plugins-linux-riscv64-v1.9.1.tgz kube-flannel.yml provision.sh ubuntu@localhost:
  run 'chmod +x provision.sh && sudo ./provision.sh'
  run 'sudo ctr -n k8s.io images import flannel-riscv64.tar >/dev/null'
  # Run init detached INSIDE the VM: a dropped SSH session must never
  # kill kubeadm mid-write (it once left an empty kubelet config behind).
  run 'sudo bash -c "nohup kubeadm init --config /home/ubuntu/kubeadm-config.yaml > /home/ubuntu/kubeadm-init.log 2>&1 &"'
  INIT_OK=0
  SECONDS=0
  while true; do
    if run 'grep -q "initialized successfully" /home/ubuntu/kubeadm-init.log 2>/dev/null' 2>/dev/null; then INIT_OK=1; break; fi
    if ! run 'pgrep -x kubeadm >/dev/null' 2>/dev/null; then break; fi
    [ $SECONDS -gt 2400 ] && break
    sleep 30
  done
  if [ "$INIT_OK" != 1 ]; then
    echo "  init did not report success — applying livez-race completion (known kubeadm race under TCG)"
    SECONDS=0
    until run 'sudo KUBECONFIG=/etc/kubernetes/super-admin.conf kubectl get --raw /readyz 2>/dev/null | grep -q ok' 2>/dev/null; do
      [ $SECONDS -gt 1200 ] && { echo "ERROR: apiserver never became ready; see kubeadm-init.log in the VM"; exit 1; }
      sleep 20
    done
    run 'sudo KUBECONFIG=/etc/kubernetes/super-admin.conf kubectl create clusterrolebinding kubeadm:cluster-admins --clusterrole=cluster-admin --group=kubeadm:cluster-admins 2>/dev/null || true
sudo kubeadm init phase upload-config all --config /home/ubuntu/kubeadm-config.yaml >/dev/null
sudo kubeadm init phase mark-control-plane --config /home/ubuntu/kubeadm-config.yaml >/dev/null
sudo kubeadm init phase bootstrap-token --config /home/ubuntu/kubeadm-config.yaml >/dev/null 2>&1
sudo kubeadm init phase kubelet-finalize all --config /home/ubuntu/kubeadm-config.yaml >/dev/null
sudo kubeadm init phase addon all --config /home/ubuntu/kubeadm-config.yaml >/dev/null'
  fi
  run 'mkdir -p $HOME/.kube && sudo cp /etc/kubernetes/admin.conf $HOME/.kube/config && sudo chown $(id -u):$(id -g) $HOME/.kube/config
kubectl taint nodes --all node-role.kubernetes.io/control-plane- 2>/dev/null || true
kubectl apply -f kube-flannel.yml >/dev/null
F=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64
kubectl -n kube-flannel set image daemonset/kube-flannel-ds kube-flannel=$F install-cni-plugin=$F install-cni=$F >/dev/null
kubectl -n kube-flannel patch ds kube-flannel-ds --type=json -p "[{\"op\":\"add\",\"path\":\"/spec/template/spec/containers/0/args/-\",\"value\":\"--iface=eth1\"}]" >/dev/null 2>&1 || true'
else
  echo "[2/4] existing cluster — waiting for apiserver..."
  until run 'kubectl get --raw /readyz 2>/dev/null | grep -q ok' 2>/dev/null; do sleep 30; done
  echo "[3/4] purging stale pods from previous shutdown..."
  run 'kubectl get pods -A --no-headers 2>/dev/null | awk "\$4==\"Unknown\" {print \$1, \$2}" | while read ns p; do kubectl -n "$ns" delete pod "$p" --force --grace-period=0 2>/dev/null; done; true'
fi

echo "[4/4] waiting for green (node Ready + all pods Running)..."
until run 'kubectl get nodes --no-headers 2>/dev/null | grep -qw Ready && test "$(kubectl get pods -A --no-headers 2>/dev/null | grep -cvE " Running|Completed")" = "0"' 2>/dev/null; do sleep 30; done
echo
echo "=== SINGLE-NODE CLUSTER READY ==="
run 'kubectl get nodes; kubectl get pods -A'
echo
echo "SSH: ssh -i $(pwd)/lab_ed25519 -p 2222 ubuntu@localhost"
