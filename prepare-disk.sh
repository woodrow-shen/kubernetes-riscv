#!/usr/bin/env bash
# Create a fresh working disk from the pristine cloud image (20G sparse).
set -euo pipefail
cd "$(dirname "$0")"
qemu-img create -f qcow2 -b ubuntu-26.04-server-cloudimg-riscv64.img -F qcow2 disk.qcow2 20G
qemu-img info disk.qcow2 | head -5
