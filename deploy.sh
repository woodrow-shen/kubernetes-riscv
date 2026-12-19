#!/usr/bin/env bash
# Bring the cluster up and verify it end to end.
#
# Usage:
#   ./deploy.sh [single|two-node] [--fresh]
#
# ACCEL is auto-detected: kvm on a riscv64 host with /dev/kvm, else tcg
# (override with ACCEL=tcg|kvm). All up-*.sh tunables (VM_CPUS, VM_MEM,
# QEMU_BIN, K8S_VERSION) pass through.
set -euo pipefail
cd "$(dirname "$0")"

MODE=single
FRESH=""
for a in "$@"; do
  case "$a" in
    single|two-node) MODE="$a" ;;
    --fresh) FRESH="--fresh" ;;
    *) echo "Usage: $0 [single|two-node] [--fresh]" >&2; exit 1 ;;
  esac
done

K8S_VERSION="${K8S_VERSION:-v1.38.0}"

# --- accel auto-detect: KVM only accelerates same-arch guests ---
if [ -z "${ACCEL:-}" ]; then
  if [ "$(uname -m)" = riscv64 ] && [ -w /dev/kvm ]; then ACCEL=kvm; else ACCEL=tcg; fi
fi
export ACCEL
echo "mode=$MODE $FRESH accel=$ACCEL k8s=$K8S_VERSION"

# --- preflight: everything setup.sh should have produced ---
missing=0
for f in lab_ed25519 seed.iso ubuntu-26.04-server-cloudimg-riscv64.img \
         bin/kubeadm bin/kubelet bin/kubectl \
         images/k8s-riscv64-images.tar images/flannel-riscv64.tar \
         kube-flannel.yml; do
  [ -e "$f" ] || { echo "MISSING: $f" >&2; missing=1; }
done
ls cni-plugins-linux-riscv64-*.tgz >/dev/null 2>&1 || { echo "MISSING: cni-plugins tgz" >&2; missing=1; }
[ "$MODE" = two-node ] && [ ! -f worker-seed.iso ] && { echo "MISSING: worker-seed.iso (run ./make-seed.sh all)" >&2; missing=1; }
# the worker installs kubelet/kubeadm from debs (see README "Debian packages")
[ "$MODE" = two-node ] && ! ls packaging/out/*.deb >/dev/null 2>&1 && { echo "MISSING: packaging/out/*.deb (run packaging/build-debs.sh)" >&2; missing=1; }
[ "$missing" = 0 ] || { echo "run ./setup.sh first" >&2; exit 1; }

# --- bring-up (the up-* scripts wait until node Ready + pods Running) ---
if [ "$MODE" = two-node ]; then
  ./up-two-node.sh $FRESH
else
  ./up-single.sh $FRESH
fi

# --- verification ---
SSH=(ssh -i lab_ed25519 -p 2222 -o StrictHostKeyChecking=no
     -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
     -o ConnectTimeout=10 -o ServerAliveInterval=15 ubuntu@localhost)

echo ""
echo "=== verify: versions ==="
"${SSH[@]}" 'kubectl version -o json 2>/dev/null' | grep -E 'gitVersion|gitCommit|goVersion' | sort -u

echo "=== verify: nodes + pods ==="
"${SSH[@]}" 'kubectl get nodes -o wide && kubectl get pods -A'

echo "=== verify: workload arch (smoke pod) ==="
# distroless images carry no uname; read the kernel arch instead
"${SSH[@]}" "kubectl delete pod smoke --now >/dev/null 2>&1 || true
kubectl run smoke --image=ghcr.io/riseproject-dev/kube-proxy:${K8S_VERSION} \
  --restart=Never --command -- /usr/bin/cat /proc/sys/kernel/arch >/dev/null
for i in \$(seq 1 36); do
  [ \"\$(kubectl get pod smoke -o jsonpath='{.status.phase}' 2>/dev/null)\" = Succeeded ] && break
  sleep 10
done
if [ \"\$(kubectl get pod smoke -o jsonpath='{.status.phase}' 2>/dev/null)\" = Succeeded ]; then
  kubectl logs smoke
  kubectl delete pod smoke --now >/dev/null 2>&1
else
  # keep the pod for inspection; surface where it landed and why it is stuck
  echo 'SMOKE TEST FAILED — pod kept for debugging:' >&2
  kubectl get pod smoke -o wide
  kubectl describe pod smoke | sed -n '/Events:/,\$p'
  exit 1
fi"

echo "=== verify: cluster DNS (pod -> CoreDNS -> service VIP) ==="
# the flannel image is Debian-based, so getent resolves via cluster DNS;
# this exercises the full chain a plain pod depends on
"${SSH[@]}" "kubectl delete pod dnstest --now >/dev/null 2>&1 || true
kubectl run dnstest --image=ghcr.io/riseproject-dev/flannel:v0.28.0-riscv64 \
  --restart=Never --command -- getent hosts kubernetes.default.svc.cluster.local >/dev/null
for i in \$(seq 1 18); do
  [ \"\$(kubectl get pod dnstest -o jsonpath='{.status.phase}' 2>/dev/null)\" = Succeeded ] && break
  sleep 10
done
if [ \"\$(kubectl get pod dnstest -o jsonpath='{.status.phase}' 2>/dev/null)\" = Succeeded ]; then
  kubectl logs dnstest
  kubectl delete pod dnstest --now >/dev/null 2>&1
else
  echo 'DNS TEST FAILED — pod kept for debugging:' >&2
  kubectl get pod dnstest -o wide
  kubectl describe pod dnstest | sed -n '/Events:/,\$p'
  exit 1
fi"

echo ""
echo "=== DEPLOYED (accel=$ACCEL) ==="
echo "SSH: ssh -i $PWD/lab_ed25519 -p 2222 ubuntu@localhost"
[ "$MODE" = two-node ] && echo "Worker: ssh -i $PWD/lab_ed25519 -p 2223 ubuntu@localhost"
echo "Teardown: ./down.sh"
