#!/usr/bin/env bash
# Deb-based provisioning: validates the community .deb packages end to end.
# Run INSIDE the VM as root (sudo ./provision-deb.sh) after copying in:
#   /home/ubuntu/debs/*.deb
#   /home/ubuntu/k8s-riscv64-images.tar
#   /home/ubuntu/flannel-riscv64.tar
# Unlike provision.sh, binaries/units/CNI all come from the packages.
set -euo pipefail

REGISTRY=ghcr.io/riseproject-dev

echo "=== Install packages via apt (resolves dependencies) ==="
apt-get update -q
apt-get install -y /home/ubuntu/debs/*.deb

echo "=== Verify what the packages installed ==="
dpkg -l kubelet kubeadm kubectl kubernetes-cni cri-tools kubernetes-riscv64-config | tail -6
command -v kubelet kubeadm kubectl crictl
ls /opt/cni/bin | wc -l
systemctl is-enabled kubelet   # postinst should have enabled it

echo "=== containerd config ==="
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sed -i -e "s|sandbox_image = .*|sandbox_image = \"${REGISTRY}/pause:3.10.2\"|" \
       -e "s|sandbox = .*|sandbox = '${REGISTRY}/pause:3.10.2'|" /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd

echo "=== Import images ==="
ctr -n k8s.io images import /home/ubuntu/k8s-riscv64-images.tar
ctr -n k8s.io images import /home/ubuntu/flannel-riscv64.tar
ctr -n k8s.io images ls -q | grep -c riseproject-dev

echo "=== kubeadm config from the config package template ==="
cp /etc/kubernetes-riscv64/kubeadm-config.yaml.example /home/ubuntu/kubeadm-config.yaml
chown ubuntu:ubuntu /home/ubuntu/kubeadm-config.yaml

echo "=== Provisioning complete (all binaries/units from debs) ==="
echo "Next: sudo kubeadm init --config /home/ubuntu/kubeadm-config.yaml"
