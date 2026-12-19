#!/usr/bin/env bash
# Steps 2-4a of the runbook: build riscv64 binaries + container images
# in the kubernetes-riscv checkout, then stage binaries and image tars
# into this lab directory. Run on the HOST.
#
# Usage: ./build-artifacts.sh [path-to-kubernetes-riscv-checkout]
set -euo pipefail

LAB="$(cd "$(dirname "$0")" && pwd -P)"

# Subtree-aware default: when this script lives inside a Kubernetes
# checkout (riscv64/lab/ via git subtree), build that tree instead of
# cloning a nested one under workdir/.
kube_top="$(git -C "$LAB" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$kube_top" ] && [ -d "$kube_top/cmd/kubeadm" ]; then
  KUBE_ROOT="${1:-$kube_top}"
else
  KUBE_ROOT="${1:-$LAB/workdir/kubernetes-riscv}"
fi
REG=ghcr.io/riseproject-dev
K8S_VERSION="${K8S_VERSION:-v1.38.0}"
ETCD_IMAGE_TAG="${ETCD_IMAGE_TAG:-3.7.3-0}"
COREDNS_TAG="${COREDNS_TAG:-v1.15.0}"

cd "$KUBE_ROOT"
GO_VERSION=$(cat .go-version)

# The image Dockerfiles rely on BuildKit ($BUILDPLATFORM); fail early
# with a clear message instead of a cryptic platform parse error.
export DOCKER_BUILDKIT=1
docker buildx version >/dev/null 2>&1 || {
  echo "ERROR: docker buildx missing (apt install docker-buildx)" >&2; exit 1; }

echo "=== [1/5] Build binaries (KUBE_GIT_VERSION=${K8S_VERSION}) ==="
KUBE_GIT_VERSION=$K8S_VERSION KUBE_GIT_TREE_STATE=clean \
KUBE_BUILD_PLATFORMS=linux/riscv64 \
make all WHAT="cmd/kubelet cmd/kubeadm cmd/kubectl cmd/kube-apiserver \
  cmd/kube-controller-manager cmd/kube-scheduler cmd/kube-proxy"
BIN=_output/local/bin/linux/riscv64

echo "=== [2/5] Base images: go-runner, distroless-iptables, pause ==="
docker build --platform linux/riscv64 --build-arg GO_VERSION="$GO_VERSION" \
  -t go-runner-riscv64 riscv64/images/go-runner/
docker build --platform linux/riscv64 --build-arg GORUNNERIMAGE=go-runner-riscv64 \
  -t distroless-iptables-riscv64 riscv64/images/distroless-iptables/
d=$(mktemp -d)
# Native riscv64 hosts use the system toolchain; x86 hosts cross-compile.
if [ "$(uname -m)" = riscv64 ]; then CC=gcc; STRIP=strip; else
  CC=riscv64-linux-gnu-gcc; STRIP=riscv64-linux-gnu-strip; fi
"$CC" -Os -Wall -Werror -static -DVERSION=v3.10.2-local \
  -o "$d/pause" build/pause/linux/pause.c
"$STRIP" "$d/pause"
printf 'FROM scratch\nCOPY pause /pause\nENTRYPOINT ["/pause"]\n' > "$d/Dockerfile"
docker build --platform linux/riscv64 -t "$REG/pause:3.10.2" "$d"

echo "=== [3/5] Component images ==="
for c in kube-apiserver kube-controller-manager kube-scheduler; do
  d=$(mktemp -d); cp "$BIN/$c" "$d/"
  printf 'FROM go-runner-riscv64\nCOPY %s /usr/local/bin/%s\n' "$c" "$c" > "$d/Dockerfile"
  docker build --platform linux/riscv64 -t "$REG/$c:$K8S_VERSION" "$d"
done
d=$(mktemp -d); cp "$BIN/kube-proxy" "$d/"
printf 'FROM distroless-iptables-riscv64\nCOPY kube-proxy /usr/local/bin/kube-proxy\n' > "$d/Dockerfile"
docker build --platform linux/riscv64 -t "$REG/kube-proxy:$K8S_VERSION" "$d"

echo "=== [4/5] Ecosystem images: etcd, CoreDNS, Flannel ==="
docker build --platform linux/riscv64 --build-arg GO_VERSION="$GO_VERSION" \
  -t "$REG/etcd:$ETCD_IMAGE_TAG" riscv64/ecosystem/etcd/
docker build --platform linux/riscv64 --build-arg GO_VERSION="$GO_VERSION" \
  -t "$REG/coredns:$COREDNS_TAG" riscv64/ecosystem/coredns/
docker build --platform linux/riscv64 --build-arg GO_VERSION="$GO_VERSION" \
  -t "$REG/flannel:v0.28.0-riscv64" riscv64/ecosystem/flannel/

echo "=== [5/5] Stage artifacts into ${LAB} ==="
mkdir -p "$LAB/bin" "$LAB/images"
cp "$BIN"/{kubelet,kubeadm,kubectl} "$LAB/bin/"
docker save -o "$LAB/images/k8s-riscv64-images.tar" \
  "$REG/kube-apiserver:$K8S_VERSION" "$REG/kube-controller-manager:$K8S_VERSION" \
  "$REG/kube-scheduler:$K8S_VERSION" "$REG/kube-proxy:$K8S_VERSION" \
  "$REG/pause:3.10.2" "$REG/etcd:$ETCD_IMAGE_TAG" "$REG/coredns:$COREDNS_TAG"
docker save -o "$LAB/images/flannel-riscv64.tar" "$REG/flannel:v0.28.0-riscv64"
[ -f "$LAB/cni-plugins-linux-riscv64-v1.9.1.tgz" ] || curl -fsSL \
  -o "$LAB/cni-plugins-linux-riscv64-v1.9.1.tgz" \
  https://github.com/containernetworking/plugins/releases/download/v1.9.1/cni-plugins-linux-riscv64-v1.9.1.tgz
[ -f "$LAB/kube-flannel.yml" ] || curl -fsSL -o "$LAB/kube-flannel.yml" \
  https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
ls -lh "$LAB/bin" "$LAB/images"
echo "DONE. Next: ./up-single.sh --fresh (or ./up-two-node.sh --fresh)"
