#!/bin/sh
set -e
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable kubelet >/dev/null 2>&1 || true
