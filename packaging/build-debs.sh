#!/usr/bin/env bash
# Build all riscv64 .deb packages with nfpm.
#
# Usage: ./build-debs.sh [path-to-kubernetes-riscv-checkout]
#
# The nfpm specs reference sources via ${KUBE_BIN_DIR} (built k8s binaries)
# and ${PKG_DIR} (this directory); both are derived here so the specs stay
# machine-independent. crictl must already exist in tools/ (cross-build:
#   CGO_ENABLED=0 GOOS=linux GOARCH=riscv64 go build ./cmd/crictl
# in a cri-tools checkout at the matching release tag). packaging/src/cni/
# must hold the riscv64 CNI plugin binaries (unpack the official
# cni-plugins-linux-riscv64 release tgz there).
set -euo pipefail

PKG_DIR="$(cd "$(dirname "$0")" && pwd -P)"
KUBE_ROOT="${1:-$(cd "$PKG_DIR/.." && pwd)/workdir/kubernetes-riscv}"
export PKG_DIR
export KUBE_BIN_DIR="${KUBE_BIN_DIR:-$KUBE_ROOT/_output/local/bin/linux/riscv64}"

NFPM="${NFPM:-$PKG_DIR/tools/nfpm}"
command -v "$NFPM" >/dev/null 2>&1 || NFPM="$(command -v nfpm)" || {
  echo "ERROR: nfpm not found (put it in tools/ or on PATH)" >&2; exit 1; }

for bin in kubelet kubeadm kubectl; do
  [ -x "$KUBE_BIN_DIR/$bin" ] || {
    echo "ERROR: $KUBE_BIN_DIR/$bin missing — build binaries first" >&2; exit 1; }
done
[ -x "$PKG_DIR/tools/crictl" ] || {
  echo "ERROR: $PKG_DIR/tools/crictl missing — cross-build cri-tools first" >&2; exit 1; }

mkdir -p "$PKG_DIR/out"
# This nfpm build does not expand env vars in specs; render them first.
render_dir="$(mktemp -d)"
trap 'rm -rf "$render_dir"' EXIT
for spec in "$PKG_DIR"/nfpm/*.yaml; do
  echo "--- $(basename "$spec" .yaml)"
  sed "s|\${KUBE_BIN_DIR}|$KUBE_BIN_DIR|g; s|\${PKG_DIR}|$PKG_DIR|g" \
    "$spec" > "$render_dir/$(basename "$spec")"
  "$NFPM" package -f "$render_dir/$(basename "$spec")" -p deb -t "$PKG_DIR/out/"
done
ls -lh "$PKG_DIR"/out/*.deb
