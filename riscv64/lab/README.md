# Reproduce: Kubernetes v1.38.0 on riscv64 Ubuntu 26.04 under QEMU

End-to-end runbook, from a clean x86_64 Ubuntu host to a working
single-node riscv64 Kubernetes cluster inside a QEMU VM.
Validated 2026-12-19 with v1.38.0 on Ubuntu 26.04 and locally built
QEMU 10.1 (originally validated 2026-09-15 with v1.36.0 on 24.04 / QEMU 8.2.2).

## Quick start

New machine, two commands:

```bash
./setup.sh [path-to-kubernetes-riscv]   # one-time: packages, groups, clone,
                                        # cloud image, key+seeds, artifacts
./deploy.sh [single|two-node] [--fresh] # bring up + verify (auto KVM/TCG)
```

setup.sh is idempotent (re-run after the group-membership re-login and it
resumes); deploy.sh auto-picks ACCEL=kvm on riscv64 hosts with /dev/kvm,
runs the matching up-*.sh, then verifies versions, pods, and workload arch.

Day-to-day wrappers underneath:

```bash
./up-single.sh              # single CP: boot existing disk, recover to green
./up-single.sh --fresh      # single CP: rebuild from scratch to green
./up-two-node.sh            # CP + worker to green (CP must be dual-node-ready)
./up-two-node.sh --fresh    # rebuild both nodes from scratch
./down.sh                   # graceful shutdown of all VMs
```

These wrappers encode every lesson from the bring-up marathon: host
thermal-throttle warning, kubeadm livez-race completion, stale-pod purge
after reboots, dual-node-ready networking (apiserver on eth1
192.168.100.1 so workers can join anytime), tb-size, stream-netdev
reconnect. Prerequisites: host packages (step 0), artifacts built
(build-artifacts.sh), cloud image + seed present (steps 4c-4d).

## Older per-step flow (reference)

After installing the host prerequisites (step 0) and cloning the branch
(step 1), the entire flow is five script calls from this directory:

```bash
./build-artifacts.sh ~/work/github/kubernetes-riscv   # steps 2-4a: binaries + images + tars (HOST, ~30-60 min first run)
# one-time: step 4c-4d below (cloud image, ssh key, seed.iso)
./prepare-disk.sh                                     # step 5a: fresh 20G overlay disk (HOST)
./run-cp.sh                                           # step 5b: boot VM; leave running (HOST, foreground)
./init-cluster.sh                                     # steps 6-7: transfer, provision, kubeadm init, flannel (HOST, second terminal)
```

Only provision.sh runs INSIDE the VM (init-cluster.sh copies it in and
invokes it via ssh). None of the scripts build images except
build-artifacts.sh -- run-cp.sh and provision.sh consume its output.

## Ubuntu 26.04 note (RVA23)

Ubuntu 25.10+ riscv64 images require the RVA23S64 ISA profile, which
needs QEMU >= 10.1 booted with `-cpu rva23s64`. Distro QEMU 8.2 cannot
boot them (hangs right after U-Boot). This lab now uses a locally built
QEMU (qemu-10.1.0/build/qemu-system-riscv64, override with $QEMU_BIN)
and `-cpu rva23s64` in run-cp.sh -- which also still boots 24.04 images.
Build deps: ninja-build libglib2.0-dev libpixman-1-dev libslirp-dev
python3-venv (libslirp-dev is required for -netdev user).

## Native riscv64 host with KVM

On a riscv64 server with KVM (/dev/kvm present), run the VMs with:

```bash
# one-time: group memberships for /dev/kvm and the docker socket
# (docker builds fail with "permission denied ... docker.sock" otherwise;
#  re-login — or newgrp — after this for the groups to take effect)
sudo usermod -aG kvm,docker $USER

# native build notes: no cross toolchain / binfmt needed, but BuildKit IS
# required (Dockerfiles use $BUILDPLATFORM; the legacy builder fails with
# an "invalid OS component" platform parse error):
sudo apt-get install -y docker-buildx

ACCEL=kvm ./run-cp.sh          # -accel kvm -cpu host (no TB cache needed)
ACCEL=kvm VM_CPUS=8 ./up-single.sh
```

The default (ACCEL=tcg) keeps the tuned tb-size for x86 hosts. On a
riscv64 host the scripts fall back to the system qemu-system-riscv64
automatically (or set $QEMU_BIN). TCG-era tunings (tb-size, rva23s64
emulation, leader-elect timing margins) do not apply under KVM, but are
harmless to keep in the config.

## 0. Host prerequisites

Hardware: x86_64, 8+ cores recommended, 16 GB RAM (8 GB for the VM),
~40 GB free disk.

```bash
sudo apt-get install -y qemu-system-misc u-boot-qemu qemu-user-static \
  genisoimage curl git make gcc rsync \
  gcc-riscv64-linux-gnu libc6-dev-riscv64-cross
```

- u-boot-qemu: S-mode U-Boot payload to boot the Ubuntu cloud image
- qemu-user-static: registers riscv64 binfmt so riscv64 binaries run
  directly and docker can build riscv64 images with apt stages
- gcc-riscv64-linux-gnu + libc6-dev-riscv64-cross: C cross toolchain,
  only needed to build the pause image (all Kubernetes binaries incl.
  kubelet are static/CGO-free since v1.38)

Docker with buildx is required. If `docker buildx version` fails:

```bash
mkdir -p ~/.docker/cli-plugins
curl -fsSL https://github.com/docker/buildx/releases/download/v0.30.1/buildx-v0.30.1.linux-amd64 \
  -o ~/.docker/cli-plugins/docker-buildx
chmod +x ~/.docker/cli-plugins/docker-buildx
```

## 1. Get the source

```bash
git clone -b riscv-support <your-fork-url> kubernetes-riscv
cd kubernetes-riscv
# riscv-support is the v1.36-based upstream branch. For v1.38.0 use the
# rebased branch riscv-support-on-v1.38.0 (all riscv64 commits on the
# v1.38.0 tag + version chase: Go 1.27.5, etcd 3.7.3-0, CoreDNS v1.15.0).
```

## 2. Build the riscv64 binaries

CRITICAL: forks usually have no git tags, so the build stamps the
fallback version v0.0.0-master, which breaks kubeadm's image-tag
resolution and version validation. Always set KUBE_GIT_VERSION.

```bash
KUBE_GIT_VERSION=v1.38.0 KUBE_GIT_TREE_STATE=clean \
KUBE_BUILD_PLATFORMS=linux/riscv64 \
make all WHAT="cmd/kubelet cmd/kubeadm cmd/kubectl cmd/kube-apiserver \
  cmd/kube-controller-manager cmd/kube-scheduler cmd/kube-proxy"

# Verify: RISC-V ELF, all binaries static (CGO-free since v1.38)
file _output/local/bin/linux/riscv64/*
# Run-level check (works via binfmt from qemu-user-static):
_output/local/bin/linux/riscv64/kubectl version --client
```

## 3. Build the container images

Image names/tags must match what kubeadm derives from
`imageRepository: ghcr.io/riseproject-dev`:
kube-*:v1.38.0, etcd:3.7.3-0, coredns:v1.15.0, pause:3.10.2.

```bash
REG=ghcr.io/riseproject-dev
K8S_VERSION=v1.38.0
GO_VERSION=$(cat .go-version)

# 3a. go-runner (base for control-plane images)
docker build --platform linux/riscv64 --build-arg GO_VERSION=$GO_VERSION \
  -t go-runner-riscv64 riscv64/images/go-runner/

# 3b. control-plane components: binary layered onto go-runner
for c in kube-apiserver kube-controller-manager kube-scheduler; do
  d=$(mktemp -d)
  cp _output/local/bin/linux/riscv64/$c "$d/"
  printf 'FROM go-runner-riscv64\nCOPY %s /usr/local/bin/%s\n' $c $c > "$d/Dockerfile"
  docker build --platform linux/riscv64 -t "$REG/$c:$K8S_VERSION" "$d"
done

# 3c. distroless-iptables + kube-proxy (apt stage runs via binfmt)
docker build --platform linux/riscv64 \
  --build-arg GORUNNERIMAGE=go-runner-riscv64 \
  -t distroless-iptables-riscv64 riscv64/images/distroless-iptables/
d=$(mktemp -d)
cp _output/local/bin/linux/riscv64/kube-proxy "$d/"
printf 'FROM distroless-iptables-riscv64\nCOPY kube-proxy /usr/local/bin/kube-proxy\n' > "$d/Dockerfile"
docker build --platform linux/riscv64 -t "$REG/kube-proxy:$K8S_VERSION" "$d"

# 3d. pause (cross-compiled, scratch image)
d=$(mktemp -d)
riscv64-linux-gnu-gcc -Os -Wall -Werror -static -DVERSION=v3.10.2-local \
  -o "$d/pause" build/pause/linux/pause.c
riscv64-linux-gnu-strip "$d/pause"
printf 'FROM scratch\nCOPY pause /pause\nENTRYPOINT ["/pause"]\n' > "$d/Dockerfile"
docker build --platform linux/riscv64 -t "$REG/pause:3.10.2" "$d"

# 3e. ecosystem: etcd, CoreDNS, Flannel (built from source)
docker build --platform linux/riscv64 --build-arg GO_VERSION=$GO_VERSION \
  -t "$REG/etcd:3.7.3-0" riscv64/ecosystem/etcd/
docker build --platform linux/riscv64 --build-arg GO_VERSION=$GO_VERSION \
  -t "$REG/coredns:v1.15.0" riscv64/ecosystem/coredns/
docker build --platform linux/riscv64 --build-arg GO_VERSION=$GO_VERSION \
  -t "$REG/flannel:v0.28.0-riscv64" riscv64/ecosystem/flannel/
```

## 4. Prepare the lab directory

```bash
mkdir -p ~/work/riscv64-qemu-lab/{bin,images} && cd ~/work/riscv64-qemu-lab

# 4a. artifacts
cp <kubernetes-riscv>/_output/local/bin/linux/riscv64/{kubelet,kubeadm,kubectl} bin/
docker save -o images/k8s-riscv64-images.tar \
  $REG/kube-apiserver:$K8S_VERSION $REG/kube-controller-manager:$K8S_VERSION \
  $REG/kube-scheduler:$K8S_VERSION $REG/kube-proxy:$K8S_VERSION \
  $REG/pause:3.10.2 $REG/etcd:3.7.3-0 $REG/coredns:v1.15.0
docker save -o images/flannel-riscv64.tar $REG/flannel:v0.28.0-riscv64

# 4b. CNI plugins + flannel manifest (download on host: in-VM slirp
# downloads from GitHub are flaky)
curl -fsSLO https://github.com/containernetworking/plugins/releases/download/v1.9.1/cni-plugins-linux-riscv64-v1.9.1.tgz
curl -fsSL -o kube-flannel.yml https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml

# 4c. Ubuntu cloud image (verify checksum against SHA256SUMS)
curl -fsSLO https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-riscv64.img
curl -fsSL https://cloud-images.ubuntu.com/releases/resolute/release/SHA256SUMS | grep riscv64.img
sha256sum ubuntu-26.04-server-cloudimg-riscv64.img

# 4d. SSH key + cloud-init seed — one command:
#   ./make-seed.sh        (CP only; "worker" or "all" for two-node)
# It generates lab_ed25519 if missing and builds the seed ISO(s) with
# genisoimage/mkisofs/xorrisofs, whichever exists. Manual equivalent:
ssh-keygen -t ed25519 -f lab_ed25519 -N "" -C riscv64-qemu-lab
printf 'instance-id: riscv64-k8s-lab\nlocal-hostname: riscv64-k8s\n' > meta-data
cat > user-data <<EOF
#cloud-config
users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat lab_ed25519.pub)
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
EOF
genisoimage -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data
```

## 5. Boot the VM

`prepare-disk.sh` and `run-cp.sh` in this directory wrap these:

```bash
qemu-img create -f qcow2 -b ubuntu-26.04-server-cloudimg-riscv64.img \
  -F qcow2 disk.qcow2 20G

# run-cp.sh uses the locally built QEMU 10.1 ($QEMU_BIN), -cpu rva23s64
# (required by 25.10+ images) and tb-size=2048 (see TCG tuning notes):
qemu-system-riscv64 \
  -machine virt -cpu rva23s64 -smp 8 -m 6G -accel tcg,tb-size=2048 \
  -kernel /usr/lib/u-boot/qemu-riscv64_smode/uboot.elf \
  -drive file=disk.qcow2,format=qcow2,if=virtio \
  -drive file=seed.iso,format=raw,if=virtio \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 \
  -device virtio-net-device,netdev=net0 \
  -device virtio-rng-pci \
  -nographic
```

SSH is reachable in ~90 s: `ssh -i lab_ed25519 -p 2222 ubuntu@localhost`.
Wait for cloud-init to finish: `cloud-init status --wait`.

## 6. Provision Kubernetes in the VM

```bash
SSH="ssh -i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no ubuntu@localhost"
scp -i lab_ed25519 -P 2222 -o StrictHostKeyChecking=no -r \
  bin images/k8s-riscv64-images.tar images/flannel-riscv64.tar \
  cni-plugins-linux-riscv64-v1.9.1.tgz kube-flannel.yml provision.sh \
  ubuntu@localhost:
$SSH 'chmod +x provision.sh && sudo ./provision.sh'
```

`provision.sh` (in this directory) does, in order: install binaries to
/usr/local/bin; unpack CNI plugins to /opt/cni/bin; write containerd
config with SystemdCgroup=true and the sandbox image pointed at
ghcr.io/riseproject-dev/pause:3.10.2 (NOTE: Ubuntu 24.04 ships
containerd 2.x whose key is `sandbox = '...'`, not the 1.x
`sandbox_image = "..."` -- the script handles both); import the image
tar into containerd's k8s.io namespace (`ctr -n k8s.io images import`);
write the kubelet systemd unit + kubeadm drop-in; write
/home/ubuntu/kubeadm-config.yaml:

```yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
timeouts:                       # generous margins for TCG emulation
  controlPlaneComponentHealthCheck: 25m0s
  kubernetesAPICall: 10m0s
  etcdAPICall: 10m0s
nodeRegistration:
  criSocket: unix:///run/containerd/containerd.sock
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: v1.38.0
imageRepository: ghcr.io/riseproject-dev
networking:
  podSubnet: 10.244.0.0/16
etcd:
  local:
    extraEnvs:                  # etcd refuses riscv64 without this
      - name: ETCD_UNSUPPORTED_ARCH
        value: riscv64
```

## 7. Initialize the cluster

```bash
$SSH 'sudo ctr -n k8s.io images import flannel-riscv64.tar
sudo kubeadm init --config /home/ubuntu/kubeadm-config.yaml
mkdir -p $HOME/.kube && sudo cp /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
kubectl taint nodes --all node-role.kubernetes.io/control-plane-

# Flannel: patch ALL THREE containers to the community image (upstream
# images have no riscv64; our image also provides /flannel for the
# install-cni-plugin init container)
kubectl apply -f kube-flannel.yml
F=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64
kubectl -n kube-flannel set image daemonset/kube-flannel-ds \
  kube-flannel=$F install-cni-plugin=$F install-cni=$F'
```

Observed timings under TCG on a 12-core host: kubelet healthy ~4 s,
controller-manager ~26 s, scheduler ~42 s, apiserver ~62 s; full
convergence (node Ready, all pods Running) a few minutes after the
flannel rollout. Control-plane components may restart once early on
(liveness probes during slow first start) -- this self-heals.

## 8. Verify

```bash
$SSH 'kubectl get nodes -o wide          # Ready, ARCH riscv64
kubectl get pods -A                      # all Running
kubectl run t1 --image=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64 \
  --restart=Never --command -- uname -m && sleep 60 && kubectl logs t1   # riscv64
kubectl run t2 --image=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64 \
  --restart=Never --command -- getent hosts kubernetes.default.svc.cluster.local \
  && sleep 60 && kubectl logs t2         # 10.96.0.1'
```

## 9. Reset / cleanup

```bash
# Recreate cluster only:   $SSH 'sudo kubeadm reset -f'  then step 7
# Fresh VM:                rm disk.qcow2  then step 5 (re-runs cloud-init)
# Stop VM:                 $SSH 'sudo poweroff'  (or kill qemu-system-riscv64)
```

## Known gotchas (already fixed in the repo, listed for awareness)

1. v0.0.0 version stamp on tagless clones -> set KUBE_GIT_VERSION (step 2).
2. distroless base must be the ROOT variant (static-debian13:latest);
   nonroot breaks PKI reads, etcd datadir writes, and CoreDNS port 53.
3. distroless-iptables needs (a) iptables symlinks resolved past Debian's
   /etc/alternatives and (b) the dlopen'd xtables plugin directory staged
   -- both are in riscv64/images/distroless-iptables/Dockerfile now.
4. containerd 1.x vs 2.x sandbox image config key differs (step 6).
5. etcd/CoreDNS/pause tags must track kubeadm constants
   (cmd/kubeadm/app/constants/constants.go) for the target k8s version.
6. Guest kernel 7.0.0-30 (26.04 cloudimg of 2026-09) can panic under TCG
   (usercopy BUG in mm/usercopy.c via runc, probabilistic) and hard-reset
   the VM mid-init; a newer cloudimg (kernel 7.0.0-43) is staged as
   ubuntu-26.04-server-cloudimg-riscv64.img.new -- swap it in if hit.
   All lab scripts use ssh ServerAliveInterval so waits stay bounded.

## Debian packages (alternative install path)

packaging/ holds nfpm specs and prebuilt .debs (kubelet/kubeadm/kubectl/
cri-tools 1.38.0-0riscv1, kubernetes-cni 1.9.1, kubernetes-riscv64-config
with the kubeadm template). apt-install flow validated 2026-09-16 with the
1.36 debs; the 1.38.0 debs are rebuilt but not yet cluster-validated.

Two-node deploys need them: the worker installs kubelet/kubeadm from
packaging/out/*.deb (deploy.sh two-node preflights this). out/ is not in
git, so on a fresh host build the debs once. No system Go is required:
the k8s build bootstraps its own toolchain via gimme when the host has
none, so after build-artifacts.sh has run you can reuse it:

    # from the kubernetes checkout root (not riscv64/lab)
    export PATH="$(ls -d $PWD/_output/local/.gimme/versions/go*/bin | head -1):$PATH"

Then:

    cd packaging
    git clone --depth 1 -b v1.38.0 \
      https://github.com/kubernetes-sigs/cri-tools cri-tools-src
    (cd cri-tools-src && CGO_ENABLED=0 go build -o ../tools/crictl ./cmd/crictl)
    GOBIN="$PWD/tools" go install github.com/goreleaser/nfpm/v2/cmd/nfpm@latest
    mkdir -p src/cni && tar -C src/cni -xzf ../cni-plugins-linux-riscv64-v1.9.1.tgz
    ./build-debs.sh

On an x86 host add GOOS=linux GOARCH=riscv64 to the crictl build (nfpm
itself runs on the build host, so plain go install is right either way).
