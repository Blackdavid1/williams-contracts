#!/usr/bin/env bash
# Canonical locked WASM build for all artifact-producing workflows.
#
# This is the single source of truth for how the deployable WASM artifact is
# built. Size checks, spec export, testnet deployment, sandbox deployment and
# the justfile all invoke this script so that the bytecode measured/validated
# is built under the same declared inputs as the artifact that is deployed.
#
# Canonical build settings:
#   - package:      will (explicit)
#   - target:       wasm32-unknown-unknown (explicit)
#   - profile:      release (explicit)
#   - lockfile:     enforced via --locked (a required lockfile update fails)
#   - SDK flags:    SOROBAN_SDK_BUILD_SYSTEM_SUPPORTS_SPEC_SHAKING_V2=1
#
# Usage:
#   scripts/build-wasm.sh                  # build the canonical artifact
#   scripts/build-wasm.sh will             # build package "will" (positional)
#   scripts/build-wasm.sh --package will   # build package "will" (flag)
#   scripts/build-wasm.sh --print          # print the canonical artifact path only
#
# Environment overrides (kept minimal and explicit):
#   WASM_PACKAGE       package name to build (default: will)
#   WASM_TARGET        build target (default: wasm32-unknown-unknown)
#   WASM_PROFILE       build profile (default: release)
#   CARGO              cargo binary (default: cargo)
#   CARGO_TARGET_DIR   Cargo target directory (default: <repo>/target)
#
# The artifact is written to:
#   <target-dir>/<target>/<profile-dir>/<package>.wasm
# where <target-dir> is CARGO_TARGET_DIR when set (otherwise <repo>/target) and
# <profile-dir> is the Cargo artifact directory for the profile:
#   release -> release, dev -> debug

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# --- Canonical build settings -------------------------------------------------

WASM_PACKAGE="${WASM_PACKAGE:-will}"
WASM_TARGET="${WASM_TARGET:-wasm32-unknown-unknown}"
WASM_PROFILE="${WASM_PROFILE:-release}"
CARGO="${CARGO:-cargo}"

# Shared SDK build flags. These must be identical across every entrypoint so
# that spec shaking is applied consistently to the measured/deployed artifact.
export SOROBAN_SDK_BUILD_SYSTEM_SUPPORTS_SPEC_SHAKING_V2=1

# --- Helpers ------------------------------------------------------------------

usage() {
  cat <<'EOF'
Usage: scripts/build-wasm.sh [PACKAGE] [--package PACKAGE] [--print] [--help]

Builds the canonical locked WASM artifact used by all workflows.

Arguments:
  PACKAGE           Package to build (positional form of --package).

Options:
  --package NAME    Package to build (also accepts --package=NAME).
  --print           Print the canonical artifact path and exit (no build).
  --help, -h        Show this help text.

Environment:
  WASM_PACKAGE       Package to build (default: will)
  WASM_TARGET        Build target (default: wasm32-unknown-unknown)
  WASM_PROFILE       Build profile (default: release; supported: release, dev)
  CARGO              Cargo binary (default: cargo)
  CARGO_TARGET_DIR   Cargo target directory (default: <repo>/target)

Profile mapping (Cargo profile -> artifact directory):
  release -> release
  dev     -> debug
EOF
}

log() {
  printf '[build-wasm] %s\n' "$*" >&2
}

# Map a Cargo profile name to the directory Cargo writes artifacts into.
# Returns non-zero for unsupported profiles.
profile_dir_for() {
  case "$1" in
    release) printf '%s\n' "release" ;;
    dev)     printf '%s\n' "debug" ;;
    *)       return 1 ;;
  esac
}

# --- Argument parsing ---------------------------------------------------------

PRINT_ONLY=0
PACKAGE_ARG=""
PACKAGE_SET=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --print)
      PRINT_ONLY=1
      shift
      ;;
    --package)
      if [[ $# -lt 2 ]]; then
        log "--package requires a value"
        usage >&2
        exit 2
      fi
      PACKAGE_ARG="$2"
      PACKAGE_SET=1
      shift 2
      ;;
    --package=*)
      PACKAGE_ARG="${1#--package=}"
      if [[ -z "${PACKAGE_ARG}" ]]; then
        log "--package requires a non-empty value"
        usage >&2
        exit 2
      fi
      PACKAGE_SET=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        if [[ "${PACKAGE_SET}" -eq 1 ]]; then
          log "unexpected argument: $1"
          usage >&2
          exit 2
        fi
        PACKAGE_ARG="$1"
        PACKAGE_SET=1
        shift
      done
      ;;
    -*)
      log "unknown argument: $1"
      usage >&2
      exit 2
      ;;
    *)
      if [[ "${PACKAGE_SET}" -eq 1 ]]; then
        log "unexpected argument: $1"
        usage >&2
        exit 2
      fi
      PACKAGE_ARG="$1"
      PACKAGE_SET=1
      shift
      ;;
  esac
done

if [[ "${PACKAGE_SET}" -eq 1 ]]; then
  WASM_PACKAGE="${PACKAGE_ARG}"
fi

# --- Resolve artifact paths ---------------------------------------------------

# Resolve the Cargo target directory: CARGO_TARGET_DIR when set, otherwise the
# repository-local target directory. Relative values are resolved against the
# repository root so that --print and the build agree regardless of the
# caller's working directory.
if [[ -n "${CARGO_TARGET_DIR:-}" ]]; then
  case "${CARGO_TARGET_DIR}" in
    /*) TARGET_DIR="${CARGO_TARGET_DIR}" ;;
    *)  TARGET_DIR="${REPO_ROOT}/${CARGO_TARGET_DIR}" ;;
  esac
else
  TARGET_DIR="${REPO_ROOT}/target"
fi

# Map the Cargo profile to its artifact directory, rejecting unsupported
# profiles before invoking Cargo.
if ! PROFILE_DIR="$(profile_dir_for "${WASM_PROFILE}")"; then
  log "unsupported profile: ${WASM_PROFILE} (supported: release, dev)"
  exit 2
fi

# Standard artifact path derived from the canonical settings.
WASM_ARTIFACT="${TARGET_DIR}/${WASM_TARGET}/${PROFILE_DIR}/${WASM_PACKAGE}.wasm"

if [[ "${PRINT_ONLY}" -eq 1 ]]; then
  printf '%s\n' "${WASM_ARTIFACT}"
  exit 0
fi

if [[ "${PRINT_COMMAND_ONLY}" -eq 1 ]]; then
  render_build_command
  printf '\n'
  exit 0
fi

# --- Build --------------------------------------------------------------------

cd "${REPO_ROOT}"

log "package=${WASM_PACKAGE} target=${WASM_TARGET} profile=${WASM_PROFILE} (artifact dir: ${PROFILE_DIR})"
log "target-dir=${TARGET_DIR}"
log "SOROBAN_SDK_BUILD_SYSTEM_SUPPORTS_SPEC_SHAKING_V2=${SOROBAN_SDK_BUILD_SYSTEM_SUPPORTS_SPEC_SHAKING_V2}"
log "enforcing --locked (a required lockfile update will fail this build)"

# --locked ensures the committed Cargo.lock is authoritative: if the manifest
# requires a lockfile update, cargo errors out instead of silently resolving.
"${CARGO}" build \
  --locked \
  --package "${WASM_PACKAGE}" \
  --target "${WASM_TARGET}" \
  --profile "${WASM_PROFILE}"

if [[ ! -f "${WASM_ARTIFACT}" ]]; then
  log "expected artifact not found: ${WASM_ARTIFACT}"
  exit 1
fi

log "artifact: ${WASM_ARTIFACT}"
printf '%s\n' "${WASM_ARTIFACT}"