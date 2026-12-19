#!/usr/bin/env bash
# Provision Kubernetes on the Ubuntu 24.04 riscv64 QEMU VM.
# Run INSIDE the VM as root (sudo ./provision.sh) after copying in:
#   /home/ubuntu/bin/{kubelet,kubeadm,kubectl}  (riscv64 binaries)
#   /home/ubuntu/k8s-riscv64-images.tar         (docker save bundle)
set -euo pipefail

K8S_VERSION=v1.38.0
REGISTRY=ghcr.io/riseproject-dev
CNI_VERSION=v1.9.1

echo "=== Install binaries ==="
install -m 0755 /home/ubuntu/bin/kubelet /home/ubuntu/bin/kubeadm /home/ubuntu/bin/kubectl /usr/local/bin/

echo "=== CNI plugins ==="
mkdir -p /opt/cni/bin
if [ -f "/home/ubuntu/cni-plugins-linux-riscv64-${CNI_VERSION}.tgz" ]; then
  tar -C /opt/cni/bin -xzf "/home/ubuntu/cni-plugins-linux-riscv64-${CNI_VERSION}.tgz"
else
  curl -fsSL --retry 5 --retry-delay 5 "https://github.com/containernetworking/plugins/releases/download/${CNI_VERSION}/cni-plugins-linux-riscv64-${CNI_VERSION}.tgz" \
    | tar -C /opt/cni/bin -xz
fi

echo "=== containerd config ==="
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sed -i -e "s|sandbox_image = .*|sandbox_image = \"${REGISTRY}/pause:3.10.2\"|" -e "s|sandbox = .*|sandbox = '${REGISTRY}/pause:3.10.2'|" /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd

echo "=== Import images into containerd (k8s.io namespace) ==="
ctr -n k8s.io images import /home/ubuntu/k8s-riscv64-images.tar
ctr -n k8s.io images ls -q | grep riseproject-dev

echo "=== kubelet systemd unit ==="
cat > /etc/systemd/system/kubelet.service <<'UNIT'
[Unit]
Description=kubelet: The Kubernetes Node Agent
Documentation=https://kubernetes.io/docs/
Wants=network-online.target
After=network-online.target

[Service]
ExecStart=/usr/local/bin/kubelet
Restart=always
StartLimitInterval=0
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT

mkdir -p /etc/systemd/system/kubelet.service.d
cat > /etc/systemd/system/kubelet.service.d/10-kubeadm.conf <<'UNIT'
[Service]
Environment="KUBELET_KUBECONFIG_ARGS=--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf"
Environment="KUBELET_CONFIG_ARGS=--config=/var/lib/kubelet/config.yaml"
EnvironmentFile=-/var/lib/kubelet/kubeadm-flags.env
ExecStart=
ExecStart=/usr/local/bin/kubelet $KUBELET_KUBECONFIG_ARGS $KUBELET_CONFIG_ARGS $KUBELET_KUBEADM_ARGS $KUBELET_EXTRA_ARGS
UNIT
systemctl daemon-reload
systemctl enable kubelet

echo "=== inter-node NIC (eth1) static IP ==="
tee /etc/netplan/60-internode.yaml >/dev/null <<NP
network:
  version: 2
  ethernets:
    eth1:
      match:
        macaddress: "52:54:00:aa:00:01"
      set-name: eth1
      addresses: [192.168.100.1/24]
NP
chmod 600 /etc/netplan/60-internode.yaml
netplan apply; sleep 2
ip -o -4 addr show eth1 || echo "WARN: eth1 not configured"

echo "=== kubeadm config ==="
cat > /home/ubuntu/kubeadm-config.yaml <<CFG
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
# Generous margins for TCG emulation
timeouts:
  controlPlaneComponentHealthCheck: 25m0s
  kubernetesAPICall: 10m0s
  etcdAPICall: 10m0s
# Advertise on the inter-node network so workers can join anytime;
# harmless for single-node use (the IP lives on this VM's eth1).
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
kubernetesVersion: ${K8S_VERSION}
imageRepository: ${REGISTRY}
# Single control plane: disable leader election so slow TCG emulation
# cannot cause lease-renewal timeouts that restart these components.
controllerManager:
  extraArgs:
    - name: leader-elect
      value: "false"
scheduler:
  extraArgs:
    - name: leader-elect
      value: "false"
networking:
  podSubnet: 10.244.0.0/16
etcd:
  local:
    extraEnvs:
      - name: ETCD_UNSUPPORTED_ARCH
        value: riscv64
CFG

echo "=== Provisioning complete ==="
echo "Next: sudo kubeadm init --config /home/ubuntu/kubeadm-config.yaml"
echo "NOTE: kube-proxy image is not in the bundle yet; init with"
echo "  --skip-phases=addon/kube-proxy if it is still missing."
