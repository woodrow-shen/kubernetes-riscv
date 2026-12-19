#!/usr/bin/env bash
# Build all riscv64 .deb packages with nfpm.
#
# Usage: ./build-debs.sh [path-to-kubernetes-riscv-checkout]
#
# The nfpm specs reference sources via ${KUBE_BIN_DIR} (built k8s binaries)
# and ${PKG_DIR} (this directory); both are derived here so the specs stay
# machine-independent. Prerequisites bootstrap themselves when missing:
# Go comes from the gimme toolchain the k8s build fetched, crictl is built
# from cri-tools at CRI_TOOLS_VERSION, nfpm is go-installed into tools/,
# and src/cni/ is unpacked from the lab's cni-plugins tgz.
set -euo pipefail

PKG_DIR="$(cd "$(dirname "$0")" && pwd -P)"

# Subtree-aware default: when this script lives inside a Kubernetes
# checkout (riscv64/lab/ via git subtree), build that tree instead of
# cloning a nested one under workdir/.
kube_top="$(git -C "$PKG_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$kube_top" ] && [ -d "$kube_top/cmd/kubeadm" ]; then
  KUBE_ROOT="${1:-$kube_top}"
else
  KUBE_ROOT="${1:-$(cd "$PKG_DIR/.." && pwd)/workdir/kubernetes-riscv}"
fi
export PKG_DIR
export KUBE_BIN_DIR="${KUBE_BIN_DIR:-$KUBE_ROOT/_output/local/bin/linux/riscv64}"

for bin in kubelet kubeadm kubectl; do
  [ -x "$KUBE_BIN_DIR/$bin" ] || {
    echo "ERROR: $KUBE_BIN_DIR/$bin missing — build binaries first" >&2; exit 1; }
done

# --- bootstrap prerequisites (each skipped once present) ---

# Go: reuse the toolchain the k8s build fetched via gimme when the host
# has none (hack/lib/golang.sh puts it under _output/local/.gimme).
if ! command -v go >/dev/null 2>&1; then
  gobin="$(ls -d "$KUBE_ROOT"/_output/local/.gimme/versions/go*/bin 2>/dev/null | head -1 || true)"
  [ -n "$gobin" ] || {
    echo "ERROR: no go on PATH and no gimme toolchain under $KUBE_ROOT/_output" >&2
    echo "       run build-artifacts.sh first, or install Go" >&2; exit 1; }
  export PATH="$gobin:$PATH"
fi

CRI_TOOLS_VERSION="${CRI_TOOLS_VERSION:-v1.38.0}"
if [ ! -x "$PKG_DIR/tools/crictl" ]; then
  echo "--- bootstrap: crictl $CRI_TOOLS_VERSION"
  [ -d "$PKG_DIR/cri-tools-src" ] || git clone --depth 1 -b "$CRI_TOOLS_VERSION" \
    https://github.com/kubernetes-sigs/cri-tools "$PKG_DIR/cri-tools-src"
  mkdir -p "$PKG_DIR/tools"
  # GOWORK=off: in the subtree layout this clone sits inside the
  # kubernetes repo, whose go.work would otherwise hijack the build
  (cd "$PKG_DIR/cri-tools-src" && CGO_ENABLED=0 GOOS=linux GOARCH=riscv64 GOWORK=off \
    go build -o "$PKG_DIR/tools/crictl" ./cmd/crictl)
fi

NFPM="${NFPM:-$PKG_DIR/tools/nfpm}"
if ! command -v "$NFPM" >/dev/null 2>&1; then
  if command -v nfpm >/dev/null 2>&1; then
    NFPM="$(command -v nfpm)"
  else
    echo "--- bootstrap: nfpm (go install into tools/)"
    GOBIN="$PKG_DIR/tools" go install github.com/goreleaser/nfpm/v2/cmd/nfpm@latest
    NFPM="$PKG_DIR/tools/nfpm"
  fi
fi

# CNI plugin binaries for the kubernetes-cni deb
if ! ls "$PKG_DIR"/src/cni/* >/dev/null 2>&1; then
  tgz="$(ls "$PKG_DIR"/../cni-plugins-linux-riscv64-*.tgz 2>/dev/null | head -1 || true)"
  [ -n "$tgz" ] || {
    echo "ERROR: src/cni/ empty and no cni-plugins tgz in the lab dir" >&2
    echo "       (build-artifacts.sh downloads it)" >&2; exit 1; }
  echo "--- bootstrap: CNI plugins from $(basename "$tgz")"
  mkdir -p "$PKG_DIR/src/cni"
  tar -C "$PKG_DIR/src/cni" -xzf "$tgz"
fi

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
