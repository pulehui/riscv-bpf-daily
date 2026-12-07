#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

IMAGE="${IMAGE:-ghcr.io/${GITHUB_REPOSITORY_OWNER}/riscv-bpf-vmtest}"
DOCKERFILE="components/Dockerfile.riscv-bpf-vmtest"

# Hash both the Dockerfile and rootfs tarball(s) copied into the image.
DOCKER_HASH=$(LC_ALL=C sha256sum "${DOCKERFILE}" components/libbpf-vmtest-rootfs-*.tar.zst | sha256sum | cut -c1-12)
TARGET_TAG="${IMAGE}:df-${DOCKER_HASH}"

echo "::group::Pull or build test image (${TARGET_TAG})"
if docker pull "${TARGET_TAG}"; then
    echo "Found existing image in GHCR: ${TARGET_TAG}. Tagging as latest."
    docker tag "${TARGET_TAG}" "${IMAGE}:latest"
else
    echo "Image ${TARGET_TAG} not found in GHCR. Building and pushing..."
    BUILD_TAGS=(--tag "${TARGET_TAG}")
    # Avoid overwriting the production :latest tag from unmerged PRs.
    if [[ "${GITHUB_EVENT_NAME:-}" != "pull_request" ]]; then
        BUILD_TAGS+=(--tag "${IMAGE}:latest")
    fi
    docker buildx build \
        --cache-from type=gha \
        --cache-to type=gha,mode=max \
        --file "./${DOCKERFILE}" \
        "${BUILD_TAGS[@]}" \
        --push .
    echo "Pulling newly built image to local daemon..."
    docker pull "${TARGET_TAG}"
    docker tag "${TARGET_TAG}" "${IMAGE}:latest"
fi
echo "::endgroup::"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "image_tag=${TARGET_TAG}" >> "$GITHUB_OUTPUT"
fi
