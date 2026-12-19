#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
SSHOPT=(-i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
run() { ssh "${SSHOPT[@]}" ubuntu@localhost "$@"; }

echo "=== wait for SSH ==="
until run true 2>/dev/null; do sleep 15; done

echo "=== configure eth1 static IP ==="
run 'sudo tee /etc/netplan/60-internode.yaml >/dev/null <<NP
network:
  version: 2
  ethernets:
    eth1:
      match:
        macaddress: "52:54:00:aa:00:01"
      set-name: eth1
      addresses: [192.168.100.1/24]
NP
sudo chmod 600 /etc/netplan/60-internode.yaml
sudo netplan apply
sleep 3; ip -o -4 addr show eth1'

echo "=== new kubeadm config (advertise on inter-node net) ==="
run 'cat > /home/ubuntu/kubeadm-config.yaml <<CFG
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
timeouts:
  controlPlaneComponentHealthCheck: 25m0s
  kubernetesAPICall: 10m0s
  etcdAPICall: 10m0s
localAPIEndpoint:
  advertiseAddress: 192.168.100.1
nodeRegistration:
  criSocket: unix:///run/containerd/containerd.sock
  kubeletExtraArgs:
    - name: node-ip
      value: 192.168.100.1
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: ${K8S_VERSION:-v1.38.0}
imageRepository: ghcr.io/riseproject-dev
networking:
  podSubnet: 10.244.0.0/16
etcd:
  local:
    extraEnvs:
      - name: ETCD_UNSUPPORTED_ARCH
        value: riscv64
controllerManager:
  extraArgs:
    - name: leader-elect
      value: "false"
scheduler:
  extraArgs:
    - name: leader-elect
      value: "false"
CFG'

echo "=== kubeadm reset + init ==="
run 'sudo kubeadm reset -f >/dev/null 2>&1 || true; sudo rm -rf /etc/cni/net.d/* $HOME/.kube'
run 'sudo bash -c "nohup kubeadm init --config /home/ubuntu/kubeadm-config.yaml > /home/ubuntu/kubeadm-init.log 2>&1 & echo init launched"'
echo "CP_REINIT_LAUNCHED"
