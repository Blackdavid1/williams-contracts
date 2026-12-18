#!/usr/bin/env bash
# Read-only testnet deployment drift check (issue #236).
#
# Fetches the bytecode currently installed for the contract recorded in
# deployments/testnet.json and compares its sha256 with the recorded
# wasmHash. Never deploys, installs, invokes, or edits the record.
#
# Exit codes: 0 = match, 1 = drift (hash mismatch), 2 = fetch/RPC failure
# or unusable record (not evidence of drift).
set -euo pipefail

RECORD="${RECORD:-deployments/testnet.json}"
NETWORK="${NETWORK:-testnet}"

# Issue #389: bind drift comparisons to the record's network. If the record
# declares a network, it must agree with the effective NETWORK value.
record_network="$(jq -r 'if has("network") and .network != null then .network else empty end' "$RECORD" 2>/dev/null || true)"
if [[ -n "$record_network" && "$record_network" != "$NETWORK" ]]; then
  echo "::error::$RECORD records network '$record_network' but NETWORK is '$NETWORK'; refusing to compare across networks"
  exit 2
fi

contract_id="$(jq -er '.WillContract' "$RECORD")" || { echo "::error::cannot read contract id from $RECORD"; exit 2; }

# Issue #390: validate the contract identifier before starting a drift fetch.
# jq -er only guarantees a non-null, non-false value; it does not establish
# that the value is a contract address (as opposed to null, a number, or a
# G... account address).
if [[ ! "$contract_id" =~ ^C[A-Z2-7]{55}$ ]]; then
  echo "::error::$RECORD has an invalid WillContract ($contract_id); expected a contract address (C...)"
  exit 2
fi

recorded="$(jq -er '.wasmHash' "$RECORD")" || { echo "::error::cannot read wasmHash from $RECORD"; exit 2; }
if [[ ! "$recorded" =~ ^[0-9a-f]{64}$ ]] || [[ "$recorded" =~ ^0+$ ]]; then
  echo "::error::$RECORD has a placeholder or malformed wasmHash ($recorded); record a real deployment first"
  exit 2
fi

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
if ! stellar contract fetch --id "$contract_id" --network "$NETWORK" --out-file "$tmp/live.wasm"; then
  echo "::error::RPC/fetch failure for $contract_id on $NETWORK — drift NOT demonstrated"
  exit 2
fi

if [[ ! -f "$tmp/live.wasm" ]] || [[ ! -r "$tmp/live.wasm" ]]; then
  echo "::error::fetched artifact missing or unreadable for $contract_id on $NETWORK ($tmp/live.wasm) — drift NOT demonstrated"
  exit 2
fi

if ! live="$(sha256sum "$tmp/live.wasm" | cut -d' ' -f1)" || [[ ! "$live" =~ ^[0-9a-f]{64}$ ]]; then
  echo "::error::cannot hash fetched artifact for $contract_id on $NETWORK — drift NOT demonstrated"
  exit 2
fi

if [[ "$live" != "$recorded" ]]; then
  echo "::error::DRIFT: $contract_id on $NETWORK runs $live, $RECORD records $recorded"
  exit 1
fi
echo "OK: $contract_id on $NETWORK matches recorded wasmHash $recorded"