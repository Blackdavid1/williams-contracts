#!/usr/bin/env bash
# Regression tests for #410, #413, #414, #415 covering:
#   - deploy-testnet.sh concurrent write serialization and out-of-order conflict detection (#410)
#   - run-deploy-sandbox.sh automatic ephemeral port selection without collisions (#413)
#   - run-deploy-sandbox.sh loopback-only port publishing by default (#414)
#   - run-deploy-sandbox.sh JSON-RPC response identity and health validation (#415)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

PASS=0
FAIL=0
CLEANUP_DIRS=()

cleanup_all() {
  local d
  for d in "${CLEANUP_DIRS[@]:-}"; do
    [[ -n "$d" && -d "$d" ]] && rm -rf "$d"
  done
}
trap cleanup_all EXIT

pass() {
  PASS=$((PASS + 1))
  printf 'ok   %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL %s: %s\n' "$1" "$2" >&2
}

# ── #410: Out-of-order concurrent deploy-testnet.sh conflict detection ────────
test_deploy_out_of_order_conflict() {
  local name="deploy-testnet (#410): two jobs finish out of order and detect conflict"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-410.XXXXXX")"
  CLEANUP_DIRS+=("$tmp")

  # Build an isolated git worktree containing deploy-testnet.sh and minimal stubs.
  mkdir -p "$tmp/repo/scripts" "$tmp/repo/.github/scripts" "$tmp/repo/contracts/will/src" \
           "$tmp/repo/target/wasm32v1-none/release" "$tmp/repo/deployments" "$tmp/bin"

  cp "$REPO_ROOT/scripts/deploy-testnet.sh" "$tmp/repo/scripts/deploy-testnet.sh"
  chmod +x "$tmp/repo/scripts/deploy-testnet.sh"

  printf 'pub const CONTRACT_VERSION: u32 = 1;\n' > "$tmp/repo/contracts/will/src/lib.rs"
  printf 'dummy-wasm-bytes' > "$tmp/repo/target/wasm32v1-none/release/will.wasm"

  cat > "$tmp/repo/.github/scripts/check-contract-version.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$tmp/repo/scripts/build-wasm.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$tmp/repo/.github/scripts/check-contract-version.sh" "$tmp/repo/scripts/build-wasm.sh"

  (
    cd "$tmp/repo"
    git init -q
    git config user.email "test@example.com"
    git config user.name "Test"
    git add .
    git commit -q -m "init"
  )

  # Stub stellar: JOB_DELAY controls deploy duration so job1 finishes AFTER job2.
  cat > "$tmp/bin/stellar" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  --version) echo "stellar 22.0.0" ;;
  contract)
    case "${2:-}" in
      deploy)
        sleep "${JOB_DELAY:-0}"
        echo "${JOB_CONTRACT_ID:-C_DEFAULT}"
        ;;
      invoke)
        echo "1"
        ;;
      fetch)
        out=""
        while [[ $# -gt 0 ]]; do
          if [[ "$1" == "--out-file" ]]; then out="$2"; shift 2; else shift; fi
        done
        printf 'dummy-wasm-bytes' > "$out"
        ;;
    esac
    ;;
esac
EOF
  chmod +x "$tmp/bin/stellar"

  local out_file="$tmp/repo/deployments/testnet.json"
  local log1="$tmp/job1.log"
  local log2="$tmp/job2.log"

  # Job 1 starts first but takes longer (0.8s); Job 2 starts immediately after and finishes in 0.1s.
  PATH="$tmp/bin:$PATH" TMPDIR="$tmp" DEPLOY_IDENTITY=id1 NETWORK=testnet OUTPUT_FILE="$out_file" \
    JOB_DELAY=0.8 JOB_CONTRACT_ID=C_JOB1 \
    bash "$tmp/repo/scripts/deploy-testnet.sh" >"$log1" 2>&1 &
  local pid1=$!

  sleep 0.1
  PATH="$tmp/bin:$PATH" TMPDIR="$tmp" DEPLOY_IDENTITY=id2 NETWORK=testnet OUTPUT_FILE="$out_file" \
    JOB_DELAY=0.05 JOB_CONTRACT_ID=C_JOB2 \
    bash "$tmp/repo/scripts/deploy-testnet.sh" >"$log2" 2>&1 &
  local pid2=$!

  local rc1=0 rc2=0
  wait "$pid2" || rc2=$?
  wait "$pid1" || rc1=$?

  if [[ "$rc2" -ne 0 ]]; then
    fail "$name" "faster job2 failed unexpectedly (rc=$rc2): $(cat "$log2")"
    return
  fi
  if [[ "$rc1" -eq 0 ]]; then
    fail "$name" "slower out-of-order job1 succeeded instead of detecting conflicting update"
    return
  fi
  if ! grep -qi "conflicting update" "$log1"; then
    fail "$name" "job1 did not report conflicting update: $(cat "$log1")"
    return
  fi
  if ! grep -q '"WillContract": "C_JOB2"' "$out_file"; then
    fail "$name" "OUTPUT_FILE does not retain newer C_JOB2 record: $(cat "$out_file")"
    return
  fi

  pass "$name"
}

# ── #415: Health response identity & error validation ────────────────────────
test_sandbox_health_fixtures() {
  local name="run-deploy-sandbox (#415): health probe validates id, error, and status"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-415.XXXXXX")"
  CLEANUP_DIRS+=("$tmp")

  # shellcheck source=scripts/run-deploy-sandbox.sh
  source "$REPO_ROOT/scripts/run-deploy-sandbox.sh"

  local mismatched_id='{"jsonrpc":"2.0","id":2,"result":{"status":"healthy"}}'
  local nested_id='{"jsonrpc":"2.0","id":2,"result":{"id":1,"status":"healthy"}}'
  local error_obj='{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"Invalid Request"}}'
  local correlated_ok='{"jsonrpc":"2.0","id":1,"result":{"status":"healthy"}}'

  if validate_health_response 200 "$mismatched_id" 1 >/dev/null 2>&1; then
    fail "$name" "accepted mismatched id fixture"
    return
  fi
  if command -v python3 >/dev/null 2>&1; then
    if validate_health_response 200 "$nested_id" 1 >/dev/null 2>&1; then
      fail "$name" "accepted nested id=1 with outer mismatched id=2"
      return
    fi
  fi
  if validate_health_response 200 "$error_obj" 1 >/dev/null 2>&1; then
    fail "$name" "accepted error object fixture"
    return
  fi
  if ! validate_health_response 200 "$correlated_ok" 1 >/dev/null 2>&1; then
    fail "$name" "rejected correlated healthy response fixture"
    return
  fi

  # Also verify probe_health end-to-end with stubbed curl.
  mkdir -p "$tmp/bin"
  cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n200\n' "${MOCK_RPC_BODY}"
EOF
  chmod +x "$tmp/bin/curl"
  RPC_URL="http://127.0.0.1:8000/soroban/rpc"

  if MOCK_RPC_BODY="$mismatched_id" PATH="$tmp/bin:$PATH" probe_health >/dev/null 2>&1; then
    fail "$name" "probe_health accepted mismatched id"
    return
  fi
  if MOCK_RPC_BODY="$error_obj" PATH="$tmp/bin:$PATH" probe_health >/dev/null 2>&1; then
    fail "$name" "probe_health accepted error object"
    return
  fi
  if ! MOCK_RPC_BODY="$correlated_ok" PATH="$tmp/bin:$PATH" probe_health >/dev/null 2>&1; then
    fail "$name" "probe_health rejected correlated healthy response"
    return
  fi

  pass "$name"
}

# ── #413 & #414: Concurrent sandboxes, automatic ports, loopback binding ─────
test_sandbox_loopback_and_concurrent_ports() {
  local name="run-deploy-sandbox (#413,#414): loopback binding and concurrent auto-ports"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-413-414.XXXXXX")"
  CLEANUP_DIRS+=("$tmp")

  mkdir -p "$tmp/repo/scripts" "$tmp/repo/contracts/will/src" \
           "$tmp/repo/target/wasm32v1-none/release" "$tmp/bin" "$tmp/logs"

  cp "$REPO_ROOT/scripts/run-deploy-sandbox.sh" "$tmp/repo/scripts/run-deploy-sandbox.sh"
  chmod +x "$tmp/repo/scripts/run-deploy-sandbox.sh"
  printf 'pub const CONTRACT_VERSION: u32 = 1;\n' > "$tmp/repo/contracts/will/src/lib.rs"
  printf 'dummy-wasm' > "$tmp/repo/target/wasm32v1-none/release/will.wasm"
  cat > "$tmp/repo/scripts/build-release-wasm.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$tmp/repo/scripts/build-release-wasm.sh"

  cat > "$tmp/bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
  pull) exit 0 ;;
  run)
    printf '%s\n' "\$*" >> "$tmp/logs/docker-run.log"
    echo "cid-\$\$"
    ;;
  port)
    cname="\${2:-}"
    # Deterministic distinct ephemeral ports per container name.
    port_file="$tmp/logs/port-\${cname}"
    if [[ ! -f "\$port_file" ]]; then
      lock="$tmp/logs/port-alloc.lock"
      exec 8>"\$lock"
      flock -x 8
      next_file="$tmp/logs/next-port"
      p=\$(cat "\$next_file" 2>/dev/null || echo 41001)
      echo \$((p + 1)) > "\$next_file"
      echo "\$p" > "\$port_file"
      exec 8>&-
    fi
    printf '127.0.0.1:%s\n' "\$(cat "\$port_file")"
    ;;
  rm) exit 0 ;;
esac
EOF
  chmod +x "$tmp/bin/docker"

  cat > "$tmp/bin/curl" <<EOF
#!/usr/bin/env bash
url="\${@: -1}"
printf '%s %s\n' "\${SANDBOX_TAG:-unknown}" "\$url" >> "$tmp/logs/curl-urls.log"
printf '{"jsonrpc":"2.0","id":1,"result":{"status":"healthy"}}\n200\n'
EOF
  chmod +x "$tmp/bin/curl"

  cat > "$tmp/bin/stellar" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  contract)
    case "${2:-}" in
      deploy) echo "C_SANDBOX_TEST" ;;
      invoke) echo "1" ;;
    esac
    ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$tmp/bin/stellar"

  local out1="$tmp/logs/s1.log" out2="$tmp/logs/s2.log"
  PATH="$tmp/bin:$PATH" SANDBOX_TAG=s1 bash "$tmp/repo/scripts/run-deploy-sandbox.sh" >"$out1" 2>&1 &
  local p1=$!
  PATH="$tmp/bin:$PATH" SANDBOX_TAG=s2 bash "$tmp/repo/scripts/run-deploy-sandbox.sh" >"$out2" 2>&1 &
  local p2=$!

  local rc1=0 rc2=0
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?

  if [[ "$rc1" -ne 0 || "$rc2" -ne 0 ]]; then
    fail "$name" "concurrent sandboxes failed (rc1=$rc1, rc2=$rc2): $(cat "$out1" "$out2")"
    return
  fi

  # Verify #414: docker run bound strictly to loopback 127.0.0.1:0:8000
  if ! grep -q -- '-p 127.0.0.1:0:8000' "$tmp/logs/docker-run.log"; then
    fail "$name" "docker run did not publish on 127.0.0.1:0:8000: $(cat "$tmp/logs/docker-run.log")"
    return
  fi

  # Verify #413: each sandbox probed its own distinct RPC URL
  local url1 url2
  url1="$(awk '$1=="s1" {print $2; exit}' "$tmp/logs/curl-urls.log")"
  url2="$(awk '$1=="s2" {print $2; exit}' "$tmp/logs/curl-urls.log")"
  if [[ -z "$url1" || -z "$url2" || "$url1" == "$url2" ]]; then
    fail "$name" "sandboxes did not probe distinct RPC URLs (url1=$url1, url2=$url2)"
    return
  fi

  pass "$name"
}

main() {
  test_deploy_out_of_order_conflict
  test_sandbox_health_fixtures
  test_sandbox_loopback_and_concurrent_ports

  printf '\npassed: %d, failed: %d\n' "$PASS" "$FAIL"
  if [[ "$FAIL" -ne 0 ]]; then
    exit 1
  fi
}

main "$@"
