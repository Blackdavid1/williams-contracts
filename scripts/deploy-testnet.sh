#!/usr/bin/env bash
#
# deploy-testnet.sh — build and deploy the `will` contract to Stellar
# Testnet, then record the result in deployments/testnet.json.
#
# Prerequisites:
#   - stellar-cli >= 22.0.0 (`cargo install --locked stellar-cli`)
#   - rustup target wasm32v1-none (`rustup target add wasm32v1-none`)
#   - A funded testnet identity already configured in stellar-cli, e.g.:
#       stellar keys generate deployer --network testnet --fund
#     or, to import an existing key:
#       stellar keys add deployer --secret-key
#
# Configuration (environment variables):
#   DEPLOY_IDENTITY   Required. stellar-cli identity name used to sign and
#                      pay for the deployment. Must already exist and be
#                      funded on testnet.
#   NETWORK            Optional. Soroban network alias. Default: testnet
#                      Must be one of: testnet, futurenet, mainnet, sandbox.
#   RPC_URL             Optional. Soroban RPC endpoint. Must be consistent
#                      with NETWORK (see NETWORK_RPC_DEFAULTS below).
#                        Default: https://soroban-testnet.stellar.org
#   OUTPUT_FILE         Optional. Deployment artifact path. Defaults to
#                      deployments/<NETWORK>.json, so a non-testnet run can
#                      never overwrite deployments/testnet.json.
#   PROVENANCE_OUTPUT_FILE
#                      Optional. Destination for `--emit-provenance-only`
#                      records. Defaults to
#                      deployments/provenance-<NETWORK>.json, kept separate
#                      from OUTPUT_FILE so provenance-only runs can never
#                      clobber a populated deployment record.
#
# Usage:
#   DEPLOY_IDENTITY=deployer ./scripts/deploy-testnet.sh
#
# After it finishes, review and commit the updated deployment artifact
# (deployments/testnet.json for the default network)
# — see CONTRIBUTING.md#updating-deploymentstestnetjson-after-a-redeploy.
#
# Version consistency (#501): CONTRACT_VERSION being correct in source is not
# the same thing as the *deployed* contract actually running that source. A
# stale local build, a wrong --wasm path, or deploying from the wrong git
# worktree would all still "succeed" as far as `stellar contract deploy` is
# concerned. So after deploying, this script calls the freshly deployed
# contract's own `get_contract_version` over RPC and fails loudly, before
# writing deployments/testnet.json, if it disagrees with the source
# CONTRACT_VERSION that was supposedly just built and deployed.
#
# Deployment artifact (#87): deployments/testnet.json records the concrete
# contract ID, the network, an ISO-8601 deployment timestamp, and the SHA-256
# hash of the deployed WASM bytecode so the artifact can be verified against
# the current release build.
#
# Provenance (#285): the artifact also records a nested `provenance` object
# identifying the source revision (git HEAD), whether the worktree was dirty,
# the pinned tool identifiers (rustc/cargo/stellar-cli versions and the
# wasm32v1-none target) and the canonical build invocation. A hash alone does
# not tell a reviewer which source state produced it; this record does. Dirty
# builds are explicitly marked (dirty: true plus a dirtyDisclosure string)
# rather than being presented as the clean revision. No secrets, private keys
# or environment variables beyond the already-recorded identity name are
# serialized.
#
# Testing: `./scripts/deploy-testnet.sh --emit-provenance-only` writes just the
# provenance record (no build, no deploy) so tests can exercise it in clean and
# dirty temporary git trees. Provenance-only records go to
# PROVENANCE_OUTPUT_FILE (default deployments/provenance-<NETWORK>.json), never
# to OUTPUT_FILE, so they cannot overwrite a populated deployment record.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

: "${DEPLOY_IDENTITY:?Set DEPLOY_IDENTITY to a funded stellar-cli identity name, e.g. DEPLOY_IDENTITY=deployer ./scripts/deploy-testnet.sh}"
NETWORK="${NETWORK:-testnet}"

# Known networks and their canonical RPC endpoints. Keeping this mapping in
# one place lets us reject unknown networks and catch a NETWORK/RPC_URL
# mismatch before any transaction is submitted.
declare -A NETWORK_RPC_DEFAULTS=(
  [testnet]="https://soroban-testnet.stellar.org"
  [futurenet]="https://rpc-futurenet.stellar.org"
  [mainnet]="https://soroban-rpc.mainnet.stellar.gateway.fm"
  [sandbox]="http://localhost:8000/soroban/rpc"
)

if [[ -z "${NETWORK_RPC_DEFAULTS[$NETWORK]+set}" ]]; then
  echo "error: unsupported NETWORK '$NETWORK'. Supported networks: ${!NETWORK_RPC_DEFAULTS[*]}" >&2
  exit 1
fi

RPC_URL="${RPC_URL:-${NETWORK_RPC_DEFAULTS[$NETWORK]}}"
WASM_PATH="target/wasm32v1-none/release/will.wasm"
# Network-specific artifact path: a non-testnet run writes its own file and
# can never silently overwrite deployments/testnet.json.
OUTPUT_FILE="${OUTPUT_FILE:-deployments/${NETWORK}.json}"
# Provenance-only records use a separate destination so they can never
# clobber a populated deployment record (which also carries WillContract).
PROVENANCE_OUTPUT_FILE="${PROVENANCE_OUTPUT_FILE:-deployments/provenance-${NETWORK}.json}"
LIB_RS="contracts/will/src/lib.rs"
# The canonical build invocation. Recorded verbatim in the provenance record so
# a reviewer can reproduce the artifact under the same pinned settings.
BUILD_COMMAND="cargo build --package will --release --target wasm32v1-none"
WASM_TARGET="wasm32v1-none"

# Resolve a path to its canonical absolute form, following symlinks and
# collapsing `.`/`..` segments. Works even when the target does not exist yet
# by canonicalizing the deepest existing ancestor and re-appending the rest.
canonicalize_path() {
  local p="$1"
  local dir base
  if [[ -e "$p" || -L "$p" ]]; then
    if command -v realpath >/dev/null 2>&1; then
      realpath -m -- "$p" 2>/dev/null && return 0
    fi
    if command -v readlink >/dev/null 2>&1; then
      readlink -f -- "$p" 2>/dev/null && return 0
    fi
  fi
  # Fallback: canonicalize the parent directory and append the basename.
  dir="$(dirname -- "$p")"
  base="$(basename -- "$p")"
  if [[ -d "$dir" ]]; then
    dir="$(cd -- "$dir" && pwd -P)"
  fi
  printf '%s/%s' "$dir" "$base"
}

# Guard (#407): a non-testnet run must never overwrite the protected testnet
# deployment record, regardless of how OUTPUT_FILE is spelled (absolute path,
# dotted segments, or a symlink alias). Compare canonical destinations before
# any network action is taken.
PROTECTED_TESTNET_FILE="deployments/testnet.json"
if [[ "$NETWORK" != "testnet" ]]; then
  CANONICAL_OUTPUT="$(canonicalize_path "$OUTPUT_FILE")"
  CANONICAL_PROTECTED="$(canonicalize_path "$PROTECTED_TESTNET_FILE")"
  if [[ "$CANONICAL_OUTPUT" == "$CANONICAL_PROTECTED" ]]; then
    echo "error: OUTPUT_FILE '$OUTPUT_FILE' resolves to the protected testnet artifact '$PROTECTED_TESTNET_FILE'; refusing to overwrite it from a '$NETWORK' run" >&2
    exit 1
  fi
fi

# --emit-provenance-only: write just the provenance record (no build, no
# deploy) so tests can generate it in clean/dirty temporary git trees.
EMIT_PROVENANCE_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --emit-provenance-only) EMIT_PROVENANCE_ONLY=1 ;;
    *)
      echo "error: unknown argument '$arg'" >&2
      exit 1
      ;;
  esac
done

# JSON-escape a string for safe embedding in the artifact. Only quotes and
# backslashes need escaping for the values we record (versions, paths, commit
# hashes); control characters are stripped defensively.
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/ }"
  s="${s//$'\r'/ }"
  s="${s//$'\t'/ }"
  printf '%s' "$s"
}

# Capture the source revision and dirty state. Fails loudly if this is not a
# git worktree, since provenance without a revision is meaningless.
capture_git_provenance() {
  if ! command -v git >/dev/null 2>&1; then
    echo "error: git not found on PATH; cannot record source provenance" >&2
    exit 1
  fi
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "error: not inside a git worktree; cannot record source provenance" >&2
    exit 1
  fi
  GIT_REVISION="$(git rev-parse HEAD)"
  if [[ -n "$(git status --porcelain)" ]]; then
    GIT_DIRTY=true
    GIT_DIRTY_DISCLOSURE="worktree had uncommitted changes at build time; this artifact does NOT correspond to clean revision ${GIT_REVISION}"
    echo "warning: git worktree is dirty -- the recorded revision ${GIT_REVISION} does not fully describe the built source" >&2
  else
    GIT_DIRTY=false
    GIT_DIRTY_DISCLOSURE=""
  fi
}

# Capture pinned tool identifiers. Missing tools are recorded as "unknown"
# rather than aborting, so the record is still emitted for review.
capture_tool_provenance() {
  if command -v rustc >/dev/null 2>&1; then
    RUSTC_VERSION="$(rustc --version)"
  else
    RUSTC_VERSION="unknown"
  fi
  if command -v cargo >/dev/null 2>&1; then
    CARGO_VERSION="$(cargo --version)"
  else
    CARGO_VERSION="unknown"
  fi
  if command -v stellar >/dev/null 2>&1; then
    STELLAR_CLI_VERSION="$(stellar --version 2>/dev/null | head -n1)"
  else
    STELLAR_CLI_VERSION="unknown"
  fi
}

# Emit the provenance JSON object (without surrounding braces) to stdout.
emit_provenance_fields() {
  local wasm_hash="${1:-}"
  printf '    "revision": "%s",\n' "$(json_escape "$GIT_REVISION")"
  printf '    "dirty": %s,\n' "$GIT_DIRTY"
  printf '    "dirtyDisclosure": "%s",\

/* … truncated 873 chars — edit only what you need near the top … */
