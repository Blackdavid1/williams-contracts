# Restoration Runbook: Network-Archived Will State

**Status:** Operational guide (documentation only)
**Applies to:** Soroban Will contract deployments on Stellar networks (local, testnet, mainnet)
**Related issues:** #305 (this runbook), #113 (archived-entry diagnostics), #23 (application archived-record TTL), ISSUE-091 (exact-token rent maintenance), #221 (tested tool matrix), ISSUE-083 (contributor docs)

> **Important:** This runbook is about **network-level archival** (Soroban ledger entry expiry / state archival) and how to **restore existing ledger state**. It is **not** about the contract's own `archive_will` application function, and it is **not** a fresh deployment procedure. Do **not** deploy a new contract instance as a recovery shortcut — see [§7](#7-why-not-redeploy).

---

## 1. Scope and terminology

Soroban has two distinct notions of "archived" that are easy to confuse. This runbook separates them explicitly, plus a third case (genuinely missing IDs).

| Case | What happened | Where it lives | How to recover |
| --- | --- | --- | --- |
| **A. Network archival (ledger entry expiry)** | A ledger entry (contract instance, contract code, or a `Will` storage key) exceeded its TTL and was archived by the network. The entry still exists in the network's archival history but is not in the live ledger. | Soroban state archival (network) | **Restore** the entry via `RestoreFootprint` (see [§5](#5-restoration-procedure)). |
| **B. Explicit application archival (`archive_will`)** | The contract's own `archive_will` function marked a Will as archived in application storage. The ledger entry is still live; the application logic treats it as archived. | Contract storage (application) | Application-level handling; **not** a network restore. See [§2](#2-distinguishing-the-three-cases). |
| **C. Genuinely missing ID** | The Will ID never existed, or was never created on this contract instance. | N/A | Nothing to restore. Verify the ID and contract address. |

**Key rule:** `archive_will` (case B) is **not** the network restoration operation. Restoring a network-archived entry (case A) does **not** un-archive an application-archived Will (case B). They are independent.

See also:
- `README.md` → *"Reading wills and Soroban"* (archival model overview)
- `docs/RESOURCE_COSTS.md` → notes that expired instances revert until restored
- `contracts/will/src/storage.rs` → `load_will` (how the contract reads a Will key)

---

## 2. Distinguishing the three cases

Before doing anything, classify the situation with **read-only** checks. Do not submit any transaction until you have classified the case.

### 2.1 Read-only diagnosis

Set placeholders for your environment. **Never commit real secret keys.**

```bash
# --- Placeholders (replace with your values) ---
export NETWORK="testnet"                       # local | testnet | mainnet
export RPC_URL="https://soroban-testnet.stellar.org"
export NETWORK_PASSPHRASE="Test SDF Network ; September 2015"
export CONTRACT_ID="CXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"
export WILL_ID="1"                             # the Will ID you are investigating
export SOURCE_ACCOUNT="GXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"  # read-only; no secret needed for queries
```

> **Version note:** Commands below are written for **Stellar CLI v22.x** and the Soroban RPC `getLedgerEntries` / `simulateTransaction` methods as documented for Protocol 22. Verify your CLI version with `stellar --version` and consult the official versioned docs for your target protocol before running write operations. If your CLI/RPC version differs, adjust flags accordingly (see [§8](#8-version-and-host-limitations)).

#### Step 1 — Confirm the contract instance exists and is live

```bash
stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$SOURCE_ACCOUNT" \
  --network "$NETWORK" \
  -- \
  --help 2>/dev/null || echo "invoke help unavailable; check CLI version"
```

A simpler read-only probe is to query the contract instance ledger entry directly via RPC:

```bash
# Read-only: fetch the contract instance ledger entry
curl -s "$RPC_URL" -H 'Content-Type: application/json' -d '{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "getLedgerEntries",
  "params": {
    "keys": ["'"$CONTRACT_INSTANCE_KEY"'"]
  }
}' | jq .
```

> **Note:** Constructing the exact ledger key (contract instance, contract code, or a specific `Will` storage key) requires the ledger-key XDR. Use the CLI helper or the contract's own read path where available rather than hand-encoding XDR. See [§3](#3-identifying-the-necessary-ledger-keys).

#### Step 2 — Attempt a read-only Will query

```bash
stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$SOURCE_ACCOUNT" \
  --network "$NETWORK" \
  -- \
  get_will \
  --will_id "$WILL_ID"
```

Interpret the result:

| Observation | Likely case | Next step |
| --- | --- | --- |
| Returns Will data normally | Live | Nothing to restore. |
| Returns an "archived" / application-archived marker | **Case B** (application archival) | Handle at application level; **not** a network restore. |
| Fails with a missing-entry / archived-entry error from the host | **Case A** (network archival) | Proceed to [§3](#3-identifying-the-necessary-ledger-keys) and [§5](#5-restoration-procedure). |
| Fails with "not found" / invalid ID | **Case C** (genuinely missing) | Verify `CONTRACT_ID` and `WILL_ID`; nothing to restore. |

> **Diagnostics reference:** See issue #113 for archived-entry diagnostics tooling and error-message interpretation.

---

## 3. Identifying the necessary ledger keys

Network restoration operates on **ledger keys**, not on application IDs. You must identify which keys are archived. Depending on what expired, you may need to restore one or more of:

1. **Contract code** (`ContractCode` ledger key) — the WASM blob.
2. **Contract instance** (`ContractData` with the instance key) — the contract's instance storage and metadata.
3. **Individual `Will` storage keys** (`ContractData` persistent entries keyed by the Will ID) — the per-Will data.

### 3.1 Determine what is archived

Use read-only RPC queries to check each key's live/archived status. The `getLedgerEntries` response indicates whether an entry is present in the live ledger; entries that are archived will not be returned as live and may require restoration.

```bash
# Example: check a specific persistent Will key (read-only)
# Replace <LEDGER_KEY_XDR> with the key obtained from your tooling.
curl -s "$RPC_URL" -H 'Content-Type: application/json' -d '{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "getLedgerEntries",
  "params": { "keys": ["<LEDGER_KEY_XDR>"] }
}' | jq '.result.entries'
```

> **Practical tip:** The most reliable way to obtain the exact ledger keys for a Will is to run the failing read path under simulation (see [§4](#4-simulation-before-restoration)) — the simulation response surfaces the footprint (read/write keys) the contract needs, which is exactly the set of keys that must be live.

### 3.2 Record the keys

Write down every archived key you identify (code, instance, and each affected Will key). You will pass these to the restoration operation. Keep this list with your incident notes.

---

## 4. Simulation before restoration

**Always simulate before submitting a restoration transaction.** Simulation is read-only and reveals:

- The exact footprint (ledger keys) that will be restored.
- The resource fees (including any restoration fee / rent) that will be charged.
- Whether the operation would succeed.

```bash
# Simulate the read path that failed; capture the footprint and fee estimate.
stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$SOURCE_ACCOUNT" \
  --network "$NETWORK" \
  --fee-bump 2 \
  -- \
  get_will \
  --will_id "$WILL_ID"
```

> **Note:** `stellar contract invoke` simulates by default and only submits when you pass the appropriate submit flag / confirm. Confirm your CLI version's behavior before relying on it. The simulation output includes the footprint and the estimated fee; use it to size the restoration transaction.

If simulation reports the missing/archived keys, those are the keys to restore in [§5](#5-restoration-procedure).

---

## 5. Restoration procedure

Restoration is performed by submitting a transaction containing a **`RestoreFootprint`** operation (via the Soroban RPC `restoreFootprint` flow or the CLI equivalent) that names the archived ledger keys. The network charges a restoration fee (rent for the restored entries) and requires the transaction to be authorized by the source account.

### 5.1 Authorization and fees

- **Authorization:** The restoration transaction must be signed by a source account that is authorized to pay fees. This is typically an **operator/admin account**, not a beneficiary account. Do **not** use a beneficiary's key.
- **Fees:** Restoration incurs:
  - The base transaction fee.
  - The **restoration fee / rent** for the restored entries (proportional to the restored data size and the TTL you set).
  - Resource fees for the operation.
- **TTL:** Restoration sets a new TTL for the restored entries. Choose a TTL that matches your operational policy (see `docs/RESOURCE_COSTS.md` for rent-maintenance guidance, and ISSUE-091 for exact-token rent maintenance).

> **Secret handling:** Use a secure signer (hardware wallet, `stellar keys` with a protected keystore, or an environment-injected secret that is never echoed). Never paste secret seeds into shell history or commit them. The placeholders in this runbook are intentionally non-secret.

### 5.2 Submit the restoration

```bash
# Placeholder: restore the archived footprint identified in §3/§4.
# The exact CLI subcommand/flags depend on your Stellar CLI version.
# Verify against the official versioned docs for your protocol before running.
stellar contract restore \
  --id "$CONTRACT_ID" \
  --source "$OPERATOR_ACCOUNT" \
  --network "$NETWORK" \
  --ledger-file "<PATH_TO_FOOTPRINT_OR_KEYS>" \
  --ttl-ledgers "<NEW_TTL_LEDGERS>"
```

> **Version caveat:** The `stellar contract restore` subcommand and its flags vary across CLI versions. If your CLI does not provide a `restore` subcommand, use the Soroban RPC `restoreFootprint` method directly with a signed transaction built from the footprint returned by simulation. Consult the official Stellar CLI / Soroban RPC documentation for your exact version. **Do not guess flags** — a malformed restoration transaction can waste fees or fail.

### 5.3 What restoration does and does not do

- **Does:** Bring the named ledger entries back into the live ledger with a fresh TTL.
- **Does not:** Change application state, beneficiary assignments, or accounting balances. Restoration is a storage-layer operation.
- **Does not:** Un-archive an application-archived Will (case B). If a Will was archived via `archive_will`, restoration of its ledger key does not change its application-archived status.

---

## 6. Post-restoration checks

After restoration, verify the state **without altering beneficiary or accounting state**. All checks below are read-only.

### 6.1 Confirm the entries are live

```bash
# Re-run the read-only ledger entry query from §3.1; entries should now be returned as live.
curl -s "$RPC_URL" -H 'Content-Type: application/json' -d '{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "getLedgerEntries",
  "params": { "keys": ["<LEDGER_KEY_XDR>"] }
}' | jq '.result.entries'
```

### 6.2 Confirm the Will is queryable

```bash
stellar contract invoke \
  --id "$CONTRACT_ID" \
  --source "$SOURCE_ACCOUNT" \
  --network "$NETWORK" \
  -- \
  get_will \
  --will_id "$WILL_ID"
```

Expected: the Will data is returned, matching the pre-archival state.

### 6.3 Confirm beneficiary and accounting state are unchanged

Compare the restored Will's beneficiary, amounts, and any accounting fields against your pre-incident records. Restoration must **not** have modified these. If any beneficiary or accounting field differs from the recorded pre-archival state, **stop** and investigate before proceeding — do not attempt further writes.

### 6.4 Confirm failed-payout liabilities are preserved

If the Will had **failed payouts** (liabilities recorded in contract state) before archival, verify they are still present after restoration. Restoration must preserve these liabilities; they are part of the ledger state and must not be silently dropped or reset. Cross-check against your incident notes and any payout-failure records.

> **Why this matters:** Failed-payout liabilities represent obligations the contract still owes. Losing them during recovery would misstate the contract's obligations. If they are missing after restoration, treat it as a data-integrity incident and escalate.

---

## 7. Why not redeploy

**Do not deploy a new contract instance as a recovery shortcut.** Reasons:

1. **State loss:** A new deployment starts with empty storage. All existing Wills, beneficiaries, accounting, and failed-payout liabilities would be lost or require manual re-entry (error-prone and unauditable).
2. **Identity change:** A new contract has a new `CONTRACT_ID`. Integrations, indexers, and users referencing the old ID would break.
3. **Accounting integrity:** Re-entering state by hand risks divergence from the authoritative ledger history and can mask or duplicate liabilities.
4. **The existing state is recoverable:** Network archival is a *recoverable* condition by design. Restoration brings back the exact existing state; redeployment does not.

If restoration genuinely cannot recover the state (e.g., the archival history is unavailable), escalate as a separate incident with explicit sign-off — do not silently redeploy.

---

## 8. Version and host limitations

- **CLI/RPC version:** This runbook targets **Stellar CLI v22.x** and Soroban RPC for **Protocol 22**. Command names and flags (notably `stellar contract restore` and `restoreFootprint`) may differ in other versions. **Verify every write command against the official versioned documentation for your target protocol before executing.**
- **Local ledger testing:** Restoration is best exercised on a **deliberately aged local ledger** (a local network where entries have been allowed to expire) before relying on the procedure on testnet/mainnet. If your host cannot run a local network with TTL expiry (e.g., restricted environment), mark the procedure as **untested on that host** and validate on testnet with a disposable contract first.
- **No restoration was attempted during the investigation that produced this runbook.** All commands are documented from source inspection and official versioned docs; they are acceptance-test work for the implementing change.
- **Tooling matrix:** Use the tested tool matrix from issue #221 to confirm supported CLI/RPC versions for your environment.

---

## 9. Quick reference checklist

1. [ ] Classify: network archival (A) vs application `archive_will` (B) vs missing ID (C) — read-only.
2. [ ] Identify archived ledger keys (code / instance / Will keys) — read-only.
3. [ ] Simulate to confirm footprint and fees — read-only.
4. [ ] Confirm operator authorization and fee budget; set TTL policy.
5. [ ] Submit `RestoreFootprint` restoration (version-verified command).
6. [ ] Post-restoration: entries live, Will queryable, beneficiary/accounting unchanged, failed-payout liabilities preserved — all read-only.
7. [ ] Do **not** redeploy as a shortcut.

---

*This runbook is documentation. It does not itself perform restoration. Operators must verify commands against their supported CLI/RPC version and exercise the procedure on a disposable/aged local ledger before production use.*