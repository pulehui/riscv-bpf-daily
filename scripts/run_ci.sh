#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

STEP="${1:-setup}"
IMAGE="${IMAGE:-ghcr.io/${GITHUB_REPOSITORY_OWNER}/riscv-bpf-vmtest}"

mkdir -p ccache-dir logs

run_container_cmd() {
    local script="$1"
    local stdout_log="$2"

    CONTAINER_RC=0
    docker run --rm --privileged \
        -v "${PWD}:/repo" \
        -v "${PWD}/ccache-dir:/ccache" \
        -v "${PWD}/logs:/workspace" \
        -e CCACHE_DIR=/ccache \
        -e TEST_PROGS_ARGS="${TEST_PROGS_ARGS:-}" \
        -e SHARD_INDEX="${SHARD_INDEX:-}" \
        -e SHARD_TOTAL="${SHARD_TOTAL:-}" \
        -e TEST_TOTAL="${TEST_TOTAL:-}" \
        "${IMAGE}:latest" \
        bash "/repo/scripts/${script}" \
        2>&1 | tee "${stdout_log}" || CONTAINER_RC=$?
}

case "${STEP}" in
    setup)
        run_container_cmd "setup_bpf.sh" "setup.stdout"
        bpf_base_commit=$(grep -E '^bpf base commit: ' setup.stdout | tail -1 | awk '{print $NF}' || true)
        if [[ -n "${GITHUB_OUTPUT:-}" && -n "${bpf_base_commit}" ]]; then
            echo "bpf_base_commit=${bpf_base_commit}" >> "$GITHUB_OUTPUT"
            echo "bpf_commit=${bpf_base_commit}" >> "$GITHUB_OUTPUT"
        fi
        if [[ "${CONTAINER_RC}" != "0" ]]; then
            echo "::error::setup_bpf.sh failed with exit code ${CONTAINER_RC}"
            exit 1
        fi
        if [[ -z "${bpf_base_commit}" ]]; then
            echo "::error::Failed to parse bpf base commit in setup"
            exit 1
        fi
        ;;
    build)
        run_container_cmd "build_bpf.sh" "build.stdout"
        cp logs/build.log ./ 2>/dev/null || true
        rc=$(grep -E '^vmtest\.sh exit code: ' build.stdout | tail -1 | awk '{print $NF}')
        if [[ -z "${rc}" || "${rc}" != "0" ]]; then
            exit 1
        fi
        ;;
    test_verifier)
        run_container_cmd "run_test_verifier.sh" "test_verifier.stdout"
        cp logs/test_verifier.log ./ 2>/dev/null || true
        cp logs/test_verifier_errors.txt ./ 2>/dev/null || true
        rc=$(grep -E '^vmtest\.sh exit code: ' test_verifier.stdout | tail -1 | awk '{print $NF}')
        if [[ -z "${rc}" || "${rc}" != "0" ]]; then
            exit 1
        fi
        ;;
    test_progs)
        run_container_cmd "run_test_progs.sh" "test_progs.stdout"
        cp logs/test_progs.log ./ 2>/dev/null || true
        cp logs/test_progs_errors.txt ./ 2>/dev/null || true
        cp logs/test_progs_timings.json ./ 2>/dev/null || true
        rc=$(grep -E '^vmtest\.sh exit code: ' test_progs.stdout | tail -1 | awk '{print $NF}')
        if [[ -z "${rc}" || "${rc}" != "0" ]]; then
            exit 1
        fi
        ;;
    *)
        echo "Unknown step: ${STEP}"
        exit 1
        ;;
esac
