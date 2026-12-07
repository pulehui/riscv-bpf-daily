#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Run test_progs under riscv64 vmtest inside the container.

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
LOGFILE="${WORKSPACE}/test_progs.log"
ERRORLOGS="${WORKSPACE}/test_progs_errors.txt"
TIMINGS_FILE="${WORKSPACE}/test_progs_timings.json"
DENYLIST_FILE="${WORKSPACE}/DENYLIST.merged"

DENYLIST=""
[[ -f "${DENYLIST_FILE}" ]] && DENYLIST="$(cat "${DENYLIST_FILE}")"

SHARD_ARGS=()
if [[ -n "${SHARD_INDEX:-}" ]]; then
    SHARD_FILE="${WORKSPACE}/shards/shard_${SHARD_INDEX}.nums"
    if [[ -f "${SHARD_FILE}" ]]; then
        SHARD_NUMS="$(tr -d '[:space:]' < "${SHARD_FILE}")"
        SHARD_ARGS=(-n "${SHARD_NUMS}")
        echo "Running test_progs shard ${SHARD_INDEX}/${SHARD_TOTAL:-?} (LPT plan from ${SHARD_FILE})"
    elif [[ -n "${SHARD_TOTAL:-}" && -n "${TEST_TOTAL:-}" ]]; then
        SHARD_NUMS="$(seq -s, "${SHARD_INDEX}" "${SHARD_TOTAL}" "${TEST_TOTAL}")"
        SHARD_ARGS=(-n "${SHARD_NUMS}")
        echo "Running test_progs shard ${SHARD_INDEX}/${SHARD_TOTAL} (round-robin over ${TEST_TOTAL} tests)"
    fi
fi

EXTRA_ARGS=()
if [[ -n "${TEST_PROGS_ARGS:-}" ]]; then
    read -r -a EXTRA_ARGS <<< "${TEST_PROGS_ARGS}"
fi

cd "${WORKSPACE}/bpf"

echo "::group::vmtest test_progs"
set +e
KERNEL_CHECKOUT="${WORKSPACE}/bpf" PLATFORM=riscv64 CROSS_COMPILE=riscv64-linux-gnu- \
    "${SCRIPT_DIR}/vmtest.sh" \
        -n -d "${OUTPUT_DIR}" -l "${ROOTFS}" -- \
        ./test_progs -w 0 ${DENYLIST:+-d "${DENYLIST}"} "${SHARD_ARGS[@]}" "${EXTRA_ARGS[@]}" \
    2>&1 | python3 "${SCRIPT_DIR}/shard_progs.py" record --log "${LOGFILE}" --out "${TIMINGS_FILE}"
TEST_RC="${PIPESTATUS[0]}"
echo "::endgroup::"

# Extract strictly from "All error logs:" to "Summary: ..."
awk '/^[[:space:]]*All error logs:/{p=1} p{print; if (/^[[:space:]]*Summary:/) exit}' "${LOGFILE}" > "${ERRORLOGS}" || true
if [[ -s "${ERRORLOGS}" ]] && (( $(wc -l < "${ERRORLOGS}") > 250 )); then
    head -n 250 "${ERRORLOGS}" > "${ERRORLOGS}.tmp"
    echo -e "\n... [Logs truncated] ..." >> "${ERRORLOGS}.tmp"
    mv "${ERRORLOGS}.tmp" "${ERRORLOGS}"
fi

echo "===== test_progs error logs ====="
cat "${ERRORLOGS}"
echo "===== end test_progs error logs ====="
echo "vmtest.sh exit code: ${TEST_RC}"

exit "${TEST_RC}"
