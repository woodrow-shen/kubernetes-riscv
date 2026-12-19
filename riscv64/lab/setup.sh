#!/usr/bin/env bash
# One-time host setup: packages, groups, sources, cloud image, seeds,
# and the full artifact build. Idempotent — safe to re-run; finished
# steps are skipped. After this, ./deploy.sh brings the cluster up.
#
# Usage:
#   ./setup.sh [path-to-kubernetes-riscv-checkout]
#
# Environment:
#   SKIP_BUILD=1   skip build-artifacts.sh (artifacts rsync'd from elsewhere)
#   BRANCH=...     kubernetes-riscv branch (default riscv-support-on-v1.38.0)
#   KUBE_REPO=...  clone URL (default woodrow-shen fork)
set -euo pipefail
cd "$(dirname "$0")"


# Subtree-aware default: when this script lives inside a Kubernetes
# checkout (riscv64/lab/ via git subtree), build that tree instead of
# cloning a nested one under workdir/.
kube_top="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$kube_top" ] && [ -d "$kube_top/cmd/kubeadm" ]; then
  KUBE_ROOT="${1:-$kube_top}"
else
  KUBE_ROOT="${1:-$PWD/workdir/kubernetes-riscv}"
fi
BRANCH="${BRANCH:-riscv-support-on-v1.38.0}"
KUBE_REPO="${KUBE_REPO:-git@github.com:woodrow-shen/kubernetes-riscv.git}"
IMG=ubuntu-26.04-server-cloudimg-riscv64.img
IMG_URL=https://cloud-images.ubuntu.com/releases/resolute/release
ARCH="$(uname -m)"

echo "=== [1/6] host packages (sudo) ==="
pkgs=(qemu-system-misc u-boot-qemu curl git make gcc rsync xorriso)
# cross tools + binfmt only matter on non-riscv64 hosts
[ "$ARCH" = riscv64 ] || pkgs+=(qemu-user-static gcc-riscv64-linux-gnu libc6-dev-riscv64-cross)
command -v docker >/dev/null || pkgs+=(docker.io)
# BuildKit is required: the Dockerfiles use $BUILDPLATFORM, which the
# legacy builder leaves empty (-> "invalid OS component" parse error)
docker buildx version >/dev/null 2>&1 || pkgs+=(docker-buildx)
sudo apt-get install -y "${pkgs[@]}"

echo "=== [2/6] group memberships ==="
relogin=0
want=(docker)
[ -e /dev/kvm ] && want+=(kvm)
for g in "${want[@]}"; do
  if getent group "$g" >/dev/null && ! id -nG | grep -qw "$g"; then
    sudo usermod -aG "$g" "$USER"
    relogin=1
  fi
done
if [ "$relogin" = 1 ] && ! docker ps >/dev/null 2>&1; then
  echo "Added to docker/kvm group(s). RE-LOGIN (or run: newgrp docker)"
  echo "then re-run ./setup.sh — it resumes where it left off."
  exit 0
fi

echo "=== [3/6] kubernetes-riscv checkout ==="
if [ ! -d "$KUBE_ROOT/.git" ]; then
  git clone -b "$BRANCH" "$KUBE_REPO" "$KUBE_ROOT"
else
  echo "exists: $KUBE_ROOT ($(git -C "$KUBE_ROOT" branch --show-current))"
fi

echo "=== [4/6] Ubuntu cloud image ==="
fresh=0
if [ ! -f "$IMG" ]; then
  curl -fsSLO "$IMG_URL/$IMG"
  fresh=1
fi
if curl -fsSL "$IMG_URL/SHA256SUMS" | grep "[ *]$IMG\$" | sed 's/\*//' | sha256sum -c -; then
  :
elif [ "$fresh" = 1 ]; then
  echo "ERROR: freshly downloaded image failed checksum" >&2; exit 1
else
  # Ubuntu republishes the release image in place, so an older local copy
  # legitimately mismatches today's SHA256SUMS. Keeping it is fine.
  echo "WARNING: existing $IMG does not match the CURRENT published build"
  echo "  (likely just older). Delete it and re-run setup.sh to refresh."
fi

echo "=== [5/6] ssh key + cloud-init seeds ==="
./make-seed.sh all

echo "=== [6/6] artifacts (binaries + images + tars + debs) ==="
if [ "${SKIP_BUILD:-0}" = 1 ]; then
  echo "SKIP_BUILD=1 — expecting bin/, images/*.tar and packaging/out/ provided externally"
else
  ./build-artifacts.sh "$KUBE_ROOT"
  # debs are how two-node deploys install the worker; bootstraps its own
  # Go (gimme)/crictl/nfpm/CNI sources when missing
  ./packaging/build-debs.sh "$KUBE_ROOT"
fi

# TCG hosts need QEMU >= 10.1 for -cpu rva23s64 (26.04 images)
if [ "$ARCH" != riscv64 ] && [ ! -x "qemu-10.1.0/build/qemu-system-riscv64" ]; then
  v=$(qemu-system-riscv64 --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1 || echo 0)
  case "$v" in
    10.*|1[1-9].*) : ;;
    *) echo "WARNING: distro QEMU $v < 10.1 cannot boot 26.04 (rva23s64);"
       echo "  build QEMU 10.1 locally or set QEMU_BIN (see README)." ;;
  esac
fi

echo ""
echo "setup complete. Next: ./deploy.sh [single|two-node] [--fresh]"
