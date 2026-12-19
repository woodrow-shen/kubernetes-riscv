#!/usr/bin/env bash
# Worker VM: slirp (SSH :2223) + socket-net connect to control plane.
# Start AFTER run-cp.sh is up.
set -euo pipefail
cd "$(dirname "$0")"
QEMU_BIN="${QEMU_BIN:-$HOME/work/riscv64-qemu-lab/qemu-10.1.0/build/qemu-system-riscv64}"
# Fall back to the system QEMU (e.g. on a native riscv64 server)
[ -x "$QEMU_BIN" ] || QEMU_BIN="$(command -v qemu-system-riscv64 || true)"
[ -n "$QEMU_BIN" ] && [ -x "$QEMU_BIN" ] || { echo "ERROR: no usable qemu-system-riscv64 (set QEMU_BIN)" >&2; exit 1; }

# ACCEL=kvm on a riscv64 host with KVM (-cpu host, no TB cache);
# default tcg keeps the tuned tb-size for x86 hosts.
case "${ACCEL:-tcg}" in
  kvm) ACCEL_OPTS=(-accel kvm -cpu host) ;;
  tcg) ACCEL_OPTS=(-accel tcg,tb-size=1024 -cpu rva23s64) ;;
  *) echo "ERROR: ACCEL must be tcg or kvm, got: ${ACCEL}" >&2; exit 1 ;;
esac
[ -f worker-disk.qcow2 ] || { echo "ERROR: worker-disk.qcow2 missing; run: qemu-img create -f qcow2 -b ubuntu-26.04-server-cloudimg-riscv64.img -F qcow2 worker-disk.qcow2 20G" >&2; exit 1; }

exec "$QEMU_BIN" \
  -machine virt "${ACCEL_OPTS[@]}" -smp "${VM_CPUS:-4}" -m "${VM_MEM:-4G}" \
  -kernel /usr/lib/u-boot/qemu-riscv64_smode/uboot.elf \
  -drive file=worker-disk.qcow2,format=qcow2,if=virtio \
  -drive file=worker-seed.iso,format=raw,if=virtio \
  -netdev user,id=net0,hostfwd=tcp::2223-:22 \
  -device virtio-net-device,netdev=net0,mac=52:54:00:12:34:57 \
  -netdev stream,id=net1,server=off,addr.type=inet,addr.host=127.0.0.1,addr.port=7010,reconnect-ms=5000 \
  -device virtio-net-device,netdev=net1,mac=52:54:00:aa:00:02 \
  -device virtio-rng-pci \
  -nographic "$@"
