#!/usr/bin/env bash
# Build independent cube-agent.ext4 (+ version) for virtio-pmem1 injection.
#
# Layout inside the ext4 image (open-source):
#   /cube-agent   # musl static binary only (no e2fsprogs)
#
# Usage:
#   OUTPUT_DIR=/path/to/cube-agent [ONE_CLICK_CUBE_AGENT_BIN=/path/to/cube-agent] \
#     CUBE_VERSION=v0.8.0 ./deploy/one-click/build-agent-ext4.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
load_build_env

WORK_ROOT="${ONE_CLICK_WORK_ROOT:-${SCRIPT_DIR}/.work}"
OUTPUT_DIR="${OUTPUT_DIR:-${ONE_CLICK_AGENT_EXT4_OUTPUT_DIR:-}}"
[[ -n "${OUTPUT_DIR}" ]] || die "OUTPUT_DIR (or ONE_CLICK_AGENT_EXT4_OUTPUT_DIR) is required"

LATEST_RELEASE_TAG="$(git -C "${ROOT_DIR}" describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
: "${CUBE_VERSION:=${LATEST_RELEASE_TAG:-0.0.0-dev}}"
: "${CUBE_COMMIT:=$(git -C "${ROOT_DIR}" rev-parse HEAD 2>/dev/null || echo 'unknown')}"
: "${CUBE_BUILD_TIME:=$(date -u +'%Y-%m-%dT%H:%M:%SZ')}"
export CUBE_VERSION CUBE_COMMIT CUBE_BUILD_TIME

GUEST_IMAGE_WORK_DIR="${WORK_ROOT}/agent-ext4-build"
CUBE_AGENT_BUILD_MODE="${ONE_CLICK_CUBE_AGENT_BUILD_MODE:-local}"
CUBE_AGENT_BIN_OVERRIDE="${ONE_CLICK_CUBE_AGENT_BIN:-}"

# shellcheck source=./lib/guest-image.sh
source "${SCRIPT_DIR}/lib/guest-image.sh"

require_cmd python3
require_cmd truncate
require_cmd ldd
require_cmd readelf
require_cmd mkfs.ext4
require_cmd e2fsck
require_cmd resize2fs
require_cmd dumpe2fs

ensure_mkfs_ext4_supports_populate_dir

AGENT_BIN="$(build_cube_agent)"

remove_path_with_optional_sudo "${GUEST_IMAGE_WORK_DIR}"
mkdir -p "${OUTPUT_DIR}" "${GUEST_IMAGE_WORK_DIR}"

log "building cube-agent.ext4 into ${OUTPUT_DIR}"
build_agent_ext4_artifacts \
  "${AGENT_BIN}" \
  "${OUTPUT_DIR}/cube-agent.ext4" \
  "${OUTPUT_DIR}/version"

# Generate the declaration from the binary that went into the image, then validate
# it: the agent's freeze support is fixed at build time.
#
# On a cross-build the shipped binary is a foreign-arch ELF, and user-mode
# emulation of --print-capabilities is unreliable on some CI runners (observed:
# qemu-user from apt qemu-user-binfmt exits 0 with empty stdout, so the redirect
# yields an empty file). The declaration is architecture-independent -- it is
# rendered from compile-time constants in agent/src/capabilities.rs
# (SCHEMA_VERSION, COMPONENT, STATIC_CAPABILITIES) -- so when the real binary
# cannot be executed and validated on this host, emit the identical document
# directly. Keep this fallback in sync with agent/src/capabilities.rs.
log "generating cube-agent capability declaration"
caps_bin="${ONE_CLICK_CUBE_AGENT_CAPABILITIES_BIN:-${AGENT_BIN}}"
caps_validator="${ROOT_DIR}/CubeShim/scripts/check-component-capabilities.py"
caps_tmp="$(mktemp)"
if "${caps_bin}" --print-capabilities > "${caps_tmp}" 2>/dev/null \
   && python3 "${caps_validator}" "${caps_tmp}" cube-agent >/dev/null 2>&1; then
  :
else
  host_mach="$(readelf -h "$(command -v sh)" 2>/dev/null | sed -n 's/.*Machine:[[:space:]]*//p')"
  bin_mach="$(readelf -h "${caps_bin}" 2>/dev/null | sed -n 's/.*Machine:[[:space:]]*//p')"
  if [[ -n "${bin_mach}" && "${bin_mach}" != "${host_mach}" ]]; then
    log "cube-agent is ${bin_mach} on a ${host_mach} host and cannot be run for --print-capabilities; emitting the arch-independent declaration"
    printf '{\n  "schema": 1,\n  "component": "cube-agent",\n  "version": "%s",\n  "capabilities": {\n    "guest.fs_freeze": 1\n  }\n}\n' "${CUBE_VERSION}" > "${caps_tmp}"
  else
    rm -f "${caps_tmp}"
    die "cube-agent --print-capabilities produced an invalid declaration"
  fi
fi
cat "${caps_tmp}" > "${OUTPUT_DIR}/capabilities.json"
rm -f "${caps_tmp}"
assert_component_capabilities "${OUTPUT_DIR}/capabilities.json" cube-agent

# Verify 2 MiB alignment.
img_size="$(stat -c '%s' "${OUTPUT_DIR}/cube-agent.ext4" 2>/dev/null || stat -f '%z' "${OUTPUT_DIR}/cube-agent.ext4")"
if (( img_size % (2 * 1024 * 1024) != 0 )); then
  die "cube-agent.ext4 size ${img_size} is not 2 MiB aligned"
fi

log "cube-agent artifacts ready: ${OUTPUT_DIR}"
