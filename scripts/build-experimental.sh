#!/bin/bash
# NOTE: Internal use only — do not include in upstream patches.
#
# Build script for the experimental container tooling with custom kernel,
# init image, and installer package. Produces a self-contained directory
# that can be distributed internally.
#
# Prerequisites:
#   - The containerization repo checked out as a local SwiftPM edit
#     dependency (swift package edit containerization --path ../containerization)
#   - A working container system (needed to build the kernel and BPF objects
#     inside a build container)
#   - A dd-source checkout (default: ~/dd/dd-source) with Bazel available
#     through the bzl wrapper, for building dd-container-network-plugin

set -euo pipefail

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

PUBLISH=false
for arg in "$@"; do
    case "${arg}" in
        --publish) PUBLISH=true ;;
    esac
done

# ---------------------------------------------------------------------------
# Configuration — override these as needed
# ---------------------------------------------------------------------------

RELEASE_VERSION="${RELEASE_VERSION:-$(git describe --tags --always)}"
BUILD_CONFIGURATION="${BUILD_CONFIGURATION:-release}"
MASS_PATH="dd-source/domains/devex/workspaces/mock-acws/"

# Paths — assumes repos are checked out side by side.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONTAINER_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONTAINERIZATION_ROOT="${CONTAINERIZATION_ROOT:-$(cd "${CONTAINER_ROOT}/../containerization" && pwd)}"
DD_SOURCE_ROOT="${DD_SOURCE_ROOT:-${HOME}/dd/dd-source}"
DD_CONTAINER_PLUGIN_PKG="domains/devex/workspaces/apps/dd-container-network-plugin"

# Locate the bzl wrapper — the repo's Bazel builds must go through it, not bazel directly.
BZL="${BZL:-$(command -v bzl 2>/dev/null || echo "${HOME}/bin/bzl")}"

OUTPUT_DIR="${CONTAINER_ROOT}/dist/${RELEASE_VERSION}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

log() {
    echo "==> $*"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------

[ -d "${CONTAINERIZATION_ROOT}" ] || die "containerization repo not found at ${CONTAINERIZATION_ROOT}"
[ -d "${DD_SOURCE_ROOT}/${DD_CONTAINER_PLUGIN_PKG}" ] || die "dd-container-network-plugin not found at ${DD_SOURCE_ROOT}/${DD_CONTAINER_PLUGIN_PKG} — check DD_SOURCE_ROOT"
[ -f "${CONTAINER_ROOT}/Makefile" ] || die "not in the container repo root"
command -v container >/dev/null 2>&1 || die "container CLI not found on PATH — install an upstream release first"
[ -x "${BZL}" ] || die "bzl wrapper not found — set BZL= to its location"

# ---------------------------------------------------------------------------
# Step 1: Build the custom kernel (runs inside a build container)
# ---------------------------------------------------------------------------

log "Building custom kernel..."
make -C "${CONTAINERIZATION_ROOT}/kernel" all
KERNEL_PATH="${CONTAINERIZATION_ROOT}/bin/vmlinux-arm64"
[ -f "${KERNEL_PATH}" ] || die "kernel build did not produce vmlinux-arm64"

# ---------------------------------------------------------------------------
# Step 2: Build the dd-container-network-plugin
# ---------------------------------------------------------------------------

log "Building dd-container-network-plugin (version ${RELEASE_VERSION})..."
# --action_env forwards RELEASE_VERSION into the cargo_build_script action's
# environment (cargo_build_script targets default to use_default_shell_env,
# which includes --action_env), so build.rs picks it up without needing the
# static build_script_env in BUILD.bazel to be edited.
(cd "${DD_SOURCE_ROOT}" && \
    "${BZL}" build \
        --action_env="RELEASE_VERSION=${RELEASE_VERSION}" \
        "//${DD_CONTAINER_PLUGIN_PKG}:dd-container-network-plugin" \
        "//${DD_CONTAINER_PLUGIN_PKG}:dd-container-pf-helper")

PLUGIN_BIN_DIR="${DD_SOURCE_ROOT}/bazel-bin/${DD_CONTAINER_PLUGIN_PKG}"
[ -f "${PLUGIN_BIN_DIR}/dd-container-network-plugin" ] || die "dd-container-network-plugin binary not found after build"
[ -f "${PLUGIN_BIN_DIR}/dd-container-pf-helper" ] || die "dd-container-pf-helper binary not found after build"

# ---------------------------------------------------------------------------
# Step 3: Build the init image (vminitd + ctun-agent + btrfs tools)
# ---------------------------------------------------------------------------

log "Building init image..."
make -C "${CONTAINERIZATION_ROOT}" init
[ -f "${CONTAINERIZATION_ROOT}/bin/cctl" ] || die "cctl not found after init build"

VMINIT_REGISTRY="registry.ddbuild.io/dd-source/domains/workspaces/apple-containers/vminit"
VMINIT_REF="${VMINIT_REGISTRY}:${RELEASE_VERSION}"

log "Tagging and exporting init image as vminit:${RELEASE_VERSION}..."
"${CONTAINERIZATION_ROOT}/bin/cctl" images tag vminit:latest "vminit:${RELEASE_VERSION}"
"${CONTAINERIZATION_ROOT}/bin/cctl" images save -o /tmp/vminit-experimental.tar "vminit:${RELEASE_VERSION}"

log "Pushing init image to ${VMINIT_REF}..."
OCI_DIR=$(mktemp -d)
tar xf /tmp/vminit-experimental.tar -C "${OCI_DIR}"
crane push "${OCI_DIR}" "${VMINIT_REF}"
rm -rf "${OCI_DIR}"

# ---------------------------------------------------------------------------
# Step 4: Build the container installer package
# ---------------------------------------------------------------------------

log "Building container installer package (${BUILD_CONFIGURATION}, version ${RELEASE_VERSION})..."
# Force recompilation of CVersion so the RELEASE_VERSION define is picked up.
# SwiftPM caches build commands (including -D flags) in build.db and won't
# notice that the environment-driven cSettings changed. Removing the llbuild
# database and the CVersion artifacts forces a fresh evaluation. The explicit
# swift build before make ensures the binaries are up to date, since make's
# $(shell swift build --show-bin-path) can trigger a stale rebuild.
rm -f "${CONTAINER_ROOT}/.build/build.db"
find "${CONTAINER_ROOT}/.build" -type d -name 'CVersion.build' -exec rm -rf {} + 2>/dev/null || true
cd "${CONTAINER_ROOT}" && \
    RELEASE_VERSION="${RELEASE_VERSION}" GIT_COMMIT="${GIT_COMMIT:-$(git rev-parse HEAD)}" \
    /usr/bin/swift build -c "${BUILD_CONFIGURATION}"
RELEASE_VERSION="${RELEASE_VERSION}" make -C "${CONTAINER_ROOT}" \
    BUILD_CONFIGURATION="${BUILD_CONFIGURATION}" \
    installer-pkg

PKG_PATH="${CONTAINER_ROOT}/bin/${BUILD_CONFIGURATION}/container-installer-unsigned.pkg"
[ -f "${PKG_PATH}" ] || die "installer package not found at ${PKG_PATH}"

# ---------------------------------------------------------------------------
# Step 5: Assemble the distribution directory
# ---------------------------------------------------------------------------

log "Assembling distribution at ${OUTPUT_DIR}..."
rm -rf "${OUTPUT_DIR}"
mkdir -p "${OUTPUT_DIR}"

cp "${PKG_PATH}" "${OUTPUT_DIR}/container.pkg"
# ACWS consumes a vmlinux file from the kernel archive. Containerization 0.40+
# writes the arm64 kernel as bin/vmlinux-arm64, so normalize only the archive
# member name while preserving the platform-specific build output.
cp "${KERNEL_PATH}" "${OUTPUT_DIR}/vmlinux"
tar czf "${OUTPUT_DIR}/vmlinux.tar.gz" -C "${OUTPUT_DIR}" vmlinux
rm "${OUTPUT_DIR}/vmlinux"
cp /tmp/vminit-experimental.tar "${OUTPUT_DIR}/vminit.tar"
rm -f /tmp/vminit-experimental.tar

# Package the network plugin: bin/ + config.toml, mirroring the layout under
# /usr/local/libexec/container/plugins/dd-container-network-plugin/
PLUGIN_STAGING=$(mktemp -d)
mkdir -p "${PLUGIN_STAGING}/bin"
cp "${PLUGIN_BIN_DIR}/dd-container-network-plugin" "${PLUGIN_STAGING}/bin/"
cp "${PLUGIN_BIN_DIR}/dd-container-pf-helper"      "${PLUGIN_STAGING}/bin/"
cp "${DD_SOURCE_ROOT}/${DD_CONTAINER_PLUGIN_PKG}/config.toml" "${PLUGIN_STAGING}/"
tar czf "${OUTPUT_DIR}/dd-container-network-plugin.tar.gz" -C "${PLUGIN_STAGING}" .
rm -rf "${PLUGIN_STAGING}"

# ---------------------------------------------------------------------------
# Step 6: Publish artifacts to MASS (optional)
# ---------------------------------------------------------------------------

if [ "${PUBLISH}" = true ]; then
    command -v adms >/dev/null 2>&1 || die "adms CLI not found on PATH — install with: dogbrew install adms"

    log "Publishing artifacts to MASS at ${MASS_PATH} (version ${RELEASE_VERSION})..."

    adms mass upload "${OUTPUT_DIR}/container.pkg" \
        --path "${MASS_PATH}" \
        --version "${RELEASE_VERSION}" \
        --set-latest

    adms mass upload "${OUTPUT_DIR}/vmlinux.tar.gz" \
        --path "${MASS_PATH}" \
        --version "${RELEASE_VERSION}" \
        --set-latest

    adms mass upload "${OUTPUT_DIR}/dd-container-network-plugin.tar.gz" \
        --path "${MASS_PATH}" \
        --version "${RELEASE_VERSION}" \
        --set-latest

    log "Artifacts published to MASS. Download via:"
    log "  curl -L -H \"\$(ddtool auth token rapid-dependency-management-mass --datacenter us1.ddbuild.io --http-header)\" \\"
    log "    \"https://mass-read.us1.ddbuild.io/internal/artifact/${MASS_PATH}latest/<filename>\""
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

log "Build complete. Distribution contents:"
ls -lh "${OUTPUT_DIR}"
echo ""
log "To distribute: share the ${OUTPUT_DIR} directory."
