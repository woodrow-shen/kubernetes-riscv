#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
SSHOPT=(-i lab_ed25519 -p 2223 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
run() { ssh "${SSHOPT[@]}" ubuntu@localhost "$@"; }

echo "=== wait for worker SSH ==="
until run true 2>/dev/null; do sleep 15; done
echo "=== wait for cloud-init ==="
run 'cloud-init status --wait >/dev/null; echo cloud-init done'

echo "=== eth1 static IP ==="
run 'sudo tee /etc/netplan/60-internode.yaml >/dev/null <<NP
network:
  version: 2
  ethernets:
    eth1:
      match:
        macaddress: "52:54:00:aa:00:02"
      set-name: eth1
      addresses: [192.168.100.2/24]
NP
sudo chmod 600 /etc/netplan/60-internode.yaml
sudo netplan apply; sleep 3
ip -o -4 addr show eth1
ping -c2 -W3 192.168.100.1 >/dev/null && echo "INTER-VM LINK OK" || echo "INTER-VM LINK FAIL"'

echo "=== transfer debs + images ==="
run 'mkdir -p debs'
scp "${SSHOPT[@]/-p/-P}" packaging/out/*.deb ubuntu@localhost:debs/
scp "${SSHOPT[@]/-p/-P}" images/k8s-riscv64-images.tar images/flannel-riscv64.tar ubuntu@localhost:

echo "=== install debs + containerd + images ==="
run 'sudo apt-get update -q >/dev/null && sudo apt-get install -y /home/ubuntu/debs/*.deb >/dev/null
dpkg -l kubelet kubeadm | tail -2
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i -e "s/SystemdCgroup = false/SystemdCgroup = true/" \
  -e "s|sandbox_image = .*|sandbox_image = \"ghcr.io/riseproject-dev/pause:3.10.2\"|" \
  -e "s|sandbox = .*|sandbox = '"'"'ghcr.io/riseproject-dev/pause:3.10.2'"'"'|" /etc/containerd/config.toml
sudo systemctl restart containerd && sudo systemctl enable containerd
sudo ctr -n k8s.io images import /home/ubuntu/k8s-riscv64-images.tar >/dev/null
sudo ctr -n k8s.io images import /home/ubuntu/flannel-riscv64.tar >/dev/null
echo "images: $(sudo ctr -n k8s.io images ls -q | grep -c riseproject)"
echo "KUBELET_EXTRA_ARGS=--node-ip=192.168.100.2" | sudo tee /etc/default/kubelet >/dev/null'
echo "WORKER_PREP_DONE"
