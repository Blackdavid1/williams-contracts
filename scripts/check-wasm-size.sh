#!/usr/bin/env bash
# Verifies that the release WASM binary compiles and stays within
# the Soroban deployment size budget (docs/WASM_SIZE.md).
#
# Usage:
#   scripts/check-wasm-size.sh
#
# Environment variables:
#   MAX_WASM_SIZE_BYTES  Max allowed size in bytes (default: 250000)

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

# Preflight: fail early with an actionable diagnostic when a required
# executable is missing, so an unmet local prerequisite is distinguishable
# from a repository/build regression.
missing_tools=()
for tool in cargo stat; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    missing_tools+=("${tool}")
  fi
done

if [[ ${#missing_tools[@]} -gt 0 ]]; then
  for tool in "${missing_tools[@]}"; do
    echo "ERROR: required executable '${tool}' not found in PATH." >&2
  done
  echo "Install the missing tool(s) and re-run scripts/check-wasm-size.sh." >&2
  exit 127
fi

# Default budget if not supplied
MAX_WASM_SIZE_BYTES="${MAX_WASM_SIZE_BYTES:-250000}"

# Validate that the budget is a positive decimal integer without leading zeros.
# This avoids shell arithmetic overflow and octal interpretation (e.g. "08").
if ! [[ "$MAX_WASM_SIZE_BYTES" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: MAX_WASM_SIZE_BYTES must be a positive decimal integer without leading zeros (got '${MAX_WASM_SIZE_BYTES}')." >&2
  exit 1
fi

# Compare two non-negative decimal integer strings without shell arithmetic.
# Returns 0 if $1 <= $2, 1 otherwise.
decimal_le() {
  local a="$1" b="$2"
  # Strip any leading zeros (defensive; inputs are already normalized).
  a="${a#"${a%%[!0]*}"}"
  b="${b#"${b%%[!0]*}"}"
  [[ -z "$a" ]] && a="0"
  [[ -z "$b" ]] && b="0"
  if [[ ${#a} -ne ${#b} ]]; then
    [[ ${#a} -lt ${#b} ]]
    return
  fi
  [[ "$a" < "$b" || "$a" == "$b" ]]
}

echo "Building will contract (release, locked)..."
"${repo_root}/scripts/build-wasm.sh" will

# Resolve the canonical artifact path from the build helper so a stale
# artifact at a former location is never measured.
wasm_path="$("${repo_root}/scripts/build-wasm.sh" --print)"
if [[ -z "${wasm_path}" ]]; then
  echo "ERROR: scripts/build-wasm.sh --print did not report an artifact path." >&2
  exit 1
fi
# Resolve relative paths against the repository root.
if [[ "${wasm_path}" != /* ]]; then
  wasm_path="${repo_root}/${wasm_path}"
fi

if [[ ! -f "${wasm_path}" ]]; then
  echo "ERROR: ${wasm_path} does not exist after build." >&2
  exit 1
fi

if stat --version >/dev/null 2>&1; then
  # GNU stat
  wasm_size="$(stat -c%s "${wasm_path}")"
else
  # BSD / macOS stat
  wasm_size="$(stat -f%z "${wasm_path}")"
fi

if [[ "${wasm_size}" -eq 0 ]]; then
  echo "ERROR: ${wasm_path} is empty (0 bytes); expected a compiled WASM module." >&2
  exit 1
fi

# Verify the WASM magic bytes: 00 61 73 6d ("\0asm").
magic="$(LC_ALL=C head -c 4 "${wasm_path}" | od -An -tx1 | tr -d ' \n')"
if [[ "${magic}" != "0061736d" ]]; then
  echo "ERROR: ${wasm_path} is not a valid WASM module (unexpected magic bytes '${magic}')." >&2
  exit 1
fi

echo "Compiled WASM binary size: ${wasm_size} bytes (budget: ${MAX_WASM_SIZE_BYTES} bytes)"

if ! decimal_le "${wasm_size}" "${MAX_WASM_SIZE_BYTES}"; then
  echo "ERROR: ${wasm_path} size (${wasm_size} bytes) exceeds budget of ${MAX_WASM_SIZE_BYTES} bytes!" >&2
  exit 1
fi

echo "OK: WASM binary size is within budget (${wasm_size} <= ${MAX_WASM_SIZE_BYTES} bytes)."