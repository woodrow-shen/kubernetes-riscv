#!/usr/bin/env bash
# Bring up a two-node (CP + worker) riscv64 Kubernetes cluster to green.
#
# Usage:
#   ./up-two-node.sh            reuse existing disks where possible
#   ./up-two-node.sh --fresh    rebuild both disks from scratch
#
# Requires the CP to be initialized by up-single.sh (dual-node-ready:
# apiserver advertises 192.168.100.1 on eth1). CPs initialized before
# that change cannot accept workers — rerun with --fresh.
set -euo pipefail
cd "$(dirname "$0")"
SSHC=(-i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
SSHW=(-i lab_ed25519 -p 2223 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
cp_run() { ssh "${SSHC[@]}" ubuntu@localhost "$@"; }
w_run()  { ssh "${SSHW[@]}" ubuntu@localhost "$@"; }

echo "### Stage 1: control plane ###"
./up-single.sh "${1:-}"

if ! cp_run 'ip -o -4 addr show eth1 2>/dev/null | grep -q 192.168.100.1'; then
  echo "ERROR: CP has no 192.168.100.1 on eth1 — it predates dual-node-ready provisioning."
  echo "       Rerun as: ./up-two-node.sh --fresh"
  exit 1
fi

echo "### Stage 2: worker ###"
WFRESH=0
[ "${1:-}" = "--fresh" ] && WFRESH=1
[ -f worker-disk.qcow2 ] || WFRESH=1
if [ "$WFRESH" = 1 ]; then
  qemu-img create -f qcow2 -b ubuntu-26.04-server-cloudimg-riscv64.img -F qcow2 worker-disk.qcow2 20G >/dev/null
  echo "[worker] fresh disk created"
fi
if ! pgrep -f "qemu.*worker-disk" >/dev/null; then
  nohup ./run-worker.sh > worker-console.log 2>&1 &
  disown || true
  echo "[worker] VM booting..."
fi

echo "[w1/4] waiting for worker SSH..."
until w_run true 2>/dev/null; do sleep 15; done

if [ "$WFRESH" = 1 ]; then
  echo "[w2/4] cloud-init + provisioning (debs, containerd, images)..."
  w_run 'cloud-init status --wait >/dev/null'
  w_run 'mkdir -p debs'
  scp "${SSHW[@]/-p/-P}" packaging/out/*.deb ubuntu@localhost:debs/
  scp "${SSHW[@]/-p/-P}" images/k8s-riscv64-images.tar images/flannel-riscv64.tar ubuntu@localhost:
  w_run 'sudo tee /etc/netplan/60-internode.yaml >/dev/null <<NP
network:
  version: 2
  ethernets:
    eth1:
      match:
        macaddress: "52:54:00:aa:00:02"
      set-name: eth1
      addresses: [192.168.100.2/24]
NP
sudo chmod 600 /etc/netplan/60-internode.yaml && sudo netplan apply; sleep 2
ping -c2 -W3 192.168.100.1 >/dev/null && echo "inter-VM link OK" || { echo "inter-VM link FAILED"; exit 1; }
sudo apt-get -o DPkg::Lock::Timeout=600 install -y /home/ubuntu/debs/*.deb >/dev/null
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i -e "s/SystemdCgroup = false/SystemdCgroup = true/" \
  -e "s|sandbox_image = .*|sandbox_image = \"ghcr.io/riseproject-dev/pause:3.10.2\"|" \
  -e "s|sandbox = .*|sandbox = '"'"'ghcr.io/riseproject-dev/pause:3.10.2'"'"'|" /etc/containerd/config.toml
sudo systemctl restart containerd && sudo systemctl enable containerd 2>/dev/null
sudo ctr -n k8s.io images import /home/ubuntu/k8s-riscv64-images.tar >/dev/null
sudo ctr -n k8s.io images import /home/ubuntu/flannel-riscv64.tar >/dev/null
echo "KUBELET_EXTRA_ARGS=--node-ip=192.168.100.2" | sudo tee /etc/default/kubelet >/dev/null'
else
  echo "[w2/4] existing worker — resetting stale cluster state..."
  w_run 'sudo kubeadm reset -f >/dev/null 2>&1 || true'
fi

echo "[w3/4] joining cluster..."
# After a cold restart the worker's Node object can still be stale-Ready
# (its lease never expired while the CP was down too) and kubeadm join
# refuses a same-name Ready node; it re-registers on join anyway.
cp_run 'kubectl delete node riscv64-worker --ignore-not-found >/dev/null' || true
JOIN=$(cp_run 'kubeadm token create --print-join-command 2>/dev/null' | tr -d '\r')
[ -n "$JOIN" ] || { echo "ERROR: CP returned no join command" >&2; exit 1; }
if w_run "sudo $JOIN > /tmp/kubeadm-join.log 2>&1"; then
  echo "joined"
else
  echo "ERROR: kubeadm join failed — tail of worker /tmp/kubeadm-join.log:" >&2
  w_run 'tail -30 /tmp/kubeadm-join.log' >&2 || true
  exit 1
fi

echo "[w4/4] waiting for two-node green..."
until cp_run 'test "$(kubectl get nodes --no-headers 2>/dev/null | grep -cw Ready)" = "2" && test "$(kubectl get pods -A --no-headers 2>/dev/null | grep -cvE " Running|Completed")" = "0"' 2>/dev/null; do sleep 40; done
echo
echo "=== TWO-NODE CLUSTER READY ==="
cp_run 'kubectl get nodes -o wide; kubectl get pods -A -o wide'
