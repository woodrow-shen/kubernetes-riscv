#!/usr/bin/env bash
# Control plane VM: slirp (SSH :2222) + socket-net listener (inter-VM L2).
# Start this BEFORE run-worker.sh (worker connects to the listener).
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
  tcg) ACCEL_OPTS=(-accel tcg,tb-size=2048 -cpu rva23s64) ;;
  *) echo "ERROR: ACCEL must be tcg or kvm, got: ${ACCEL}" >&2; exit 1 ;;
esac
[ -f disk.qcow2 ] || { echo "ERROR: disk.qcow2 missing" >&2; exit 1; }

exec "$QEMU_BIN" \
  -machine virt "${ACCEL_OPTS[@]}" -smp "${VM_CPUS:-10}" -m "${VM_MEM:-6G}" \
  -kernel /usr/lib/u-boot/qemu-riscv64_smode/uboot.elf \
  -drive file=disk.qcow2,format=qcow2,if=virtio \
  -drive file=seed.iso,format=raw,if=virtio \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 \
  -device virtio-net-device,netdev=net0,mac=52:54:00:12:34:56 \
  -netdev stream,id=net1,server=on,addr.type=inet,addr.host=127.0.0.1,addr.port=7010 \
  -device virtio-net-device,netdev=net1,mac=52:54:00:aa:00:01 \
  -device virtio-rng-pci \
  -nographic "$@"
