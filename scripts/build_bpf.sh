#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Build the kernel and test_progs/test_verifier, and prepare the riscv64
# VM image. Runs inside the riscv-bpf-vmtest container before the test
# steps, which reuse the output directory with vmtest.sh -n.

set -euo pipefail

DEFAULT_ROOTFS="$(ls /root/libbpf-vmtest-rootfs-*.tar.zst 2>/dev/null | sort -V | tail -n 1 || true)"
ROOTFS="${ROOTFS:-${DEFAULT_ROOTFS}}"
if [[ ! -f "${ROOTFS}" ]]; then
    echo "::error::Rootfs image not found at ${ROOTFS}"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE="/workspace"
OUTPUT_DIR="${WORKSPACE}/.bpf_selftests"
LOGFILE="${WORKSPACE}/build.log"

cd "${WORKSPACE}/bpf"

if command -v ccache > /dev/null 2>&1; then
    ccache -z > /dev/null 2>&1 || true
fi

echo "::group::vmtest build"
set +e
KERNEL_CHECKOUT="${WORKSPACE}/bpf" PLATFORM=riscv64 CROSS_COMPILE=riscv64-linux-gnu- \
    "${SCRIPT_DIR}/vmtest.sh" \
        -b -d "${OUTPUT_DIR}" -l "${ROOTFS}" \
    2>&1 | tee "${LOGFILE}"
BUILD_RC="${PIPESTATUS[0]}"
echo "::endgroup::"

if (( BUILD_RC == 0 )); then
    # Ensure host runner can pack artifacts created by root inside Docker.
    chmod -R a+rX "${OUTPUT_DIR}" "${WORKSPACE}/bpf/arch/riscv/boot/Image" "${WORKSPACE}/DENYLIST.merged" 2>/dev/null || true
fi
# Save ccache runs with if: always(), so keep /ccache readable regardless of BUILD_RC.
chmod -R a+rX "${CCACHE_DIR:-/ccache}" 2>/dev/null || true

echo "vmtest.sh exit code: ${BUILD_RC}"

if command -v ccache > /dev/null 2>&1; then
    echo "::group::ccache stats"
    ccache -s || true
    echo "::endgroup::"
fi

exit "${BUILD_RC}"