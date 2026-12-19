# kubernetes-riscv64-config

Community configuration snippets for running Kubernetes on riscv64.

## kubeadm

/etc/kubernetes-riscv64/kubeadm-config.yaml.example — ready-to-use kubeadm
config pointing at the community image registry (ghcr.io/riseproject-dev)
with the required ETCD_UNSUPPORTED_ARCH workaround. Copy, adjust, then:

    sudo kubeadm init --config <your copy>

## containerd sandbox (pause) image

registry.k8s.io/pause has no riscv64 variant. Point containerd at the
community pause image in /etc/containerd/config.toml:

  containerd 1.x:  sandbox_image = "ghcr.io/riseproject-dev/pause:3.10.2"
  containerd 2.x:  [plugins.'io.containerd.cri.v1.images'.pinned_images]
                     sandbox = 'ghcr.io/riseproject-dev/pause:3.10.2'

Then: sudo systemctl restart containerd

## Flannel

Upstream Flannel images have no riscv64 variant. After applying
kube-flannel.yml, patch all three containers:

    F=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64
    kubectl -n kube-flannel set image daemonset/kube-flannel-ds \
      kube-flannel=$F install-cni-plugin=$F install-cni=$F
