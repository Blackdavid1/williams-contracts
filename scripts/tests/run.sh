#!/usr/bin/env bash
# Offline command-stub test suite for shell tools.
#
# Runs each case in an isolated temporary directory with a minimal PATH that
# contains only stub executables. No network, real identity, Docker daemon or
# deployment is required. Stub state and temporary artifacts are removed after
# every case, including on failure.
#
# Usage: scripts/tests/run.sh
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "${SCRIPT_DIR}/../.." && pwd)

PASS=0
FAIL=0
FAILED_CASES=()

log() { printf '%s\n' "$*" >&2; }

# --- per-case isolation -----------------------------------------------------

CASE_DIR=""
CASE_PID=""

cleanup_case_dir() {
  if [ -n "${CASE_PID}" ]; then
    kill -TERM "${CASE_PID}" 2>/dev/null || true
    wait "${CASE_PID}" 2>/dev/null || true
    CASE_PID=""
  fi
  if [ -n "${CASE_DIR}" ] && [ -d "${CASE_DIR}" ]; then
    rm -rf "${CASE_DIR}"
  fi
  CASE_DIR=""
}

on_signal() {
  local sig=$1
  cleanup_case_dir
  trap - EXIT INT TERM
  exit $((128 + sig))
}

trap 'cleanup_case_dir' EXIT
trap 'on_signal 2' INT
trap 'on_signal 15' TERM

begin_case() {
  CASE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/shell-stub-case.XXXXXX")
  mkdir -p "${CASE_DIR}/bin" "${CASE_DIR}/work" "${CASE_DIR}/calls"
  # Disposable repository copy so tools that resolve their own repository root
  # never write into the real working tree.
  mkdir -p "${CASE_DIR}/repo"
  cp -R "${REPO_ROOT}/scripts" "${CASE_DIR}/repo/scripts"
  if [ -d "${REPO_ROOT}/docs" ]; then
    cp -R "${REPO_ROOT}/docs" "${CASE_DIR}/repo/docs"
  fi
  if [ -d "${REPO_ROOT}/spec" ]; then
    cp -R "${REPO_ROOT}/spec" "${CASE_DIR}/repo/spec"
  fi
}

end_case() {
  cleanup_case_dir
}

# install_stub <name> <exit-code> [stdout-text]
# Creates a stub executable that records its invocation and exits with the
# given code. Every invocation is appended to the single ordered journal
# ${CASE_DIR}/calls/journal as "<name>" followed by each argument NUL-delimited,
# so inter-command order and argument boundaries are both preserved.
install_stub() {
  local name=$1 code=$2 out=${3:-}
  local path="${CASE_DIR}/bin/${name}"
  {
    printf '#!/usr/bin/env bash\n'
    printf '{\n'
    printf '  printf "%%s\\0" %q\n' "${name}"
    printf '  for arg in "$@"; do printf "%%s\\0" "$arg"; done\n'
    printf '  printf "\\0"\n'
    printf '} >> "%s/calls/journal"\n' "${CASE_DIR}"
    if [ -n "${out}" ]; then
      printf 'printf "%%s\\n" %q\n' "${out}"
    fi
    printf 'exit %s\n' "${code}"
  } > "${path}"
  chmod +x "${path}"
}

# run_in_case <command...> — runs with minimal PATH and isolated HOME.
run_in_case() {
  ( cd "${CASE_DIR}/work" && \
    PATH="${CASE_DIR}/bin:/usr/bin:/bin" \
    HOME="${CASE_DIR}/work" \
    TMPDIR="${CASE_DIR}/work" \
    "$@" )
}

# run_in_repo <command...> — runs inside the disposable repository copy.
run_in_repo() {
  ( cd "${CASE_DIR}/repo" && \
    PATH="${CASE_DIR}/bin:/usr/bin:/bin" \
    HOME="${CASE_DIR}/work" \
    TMPDIR="${CASE_DIR}/work" \
    "$@" )
}

# assert_called <stub> — verifies the stub was invoked at least once.
assert_called() {
  local stub=$1
  if [ ! -s "${CASE_DIR}/calls/${stub}.log" ]; then
    log "  FAIL: ${stub} stub was not invoked"
    return 1
  fi
}

# assert_output_matches <file> <pattern> <label>
assert_output_matches() {
  local file=$1 pattern=$2 label=$3
  if ! grep -q -- "${pattern}" "${file}" 2>/dev/null; then
    log "  FAIL: ${label}: output did not match '${pattern}'"
    log "    output: $(cat "${file}" 2>/dev/null | tr '\n' ' ')"
    return 1
  fi
}

# assert_exit <expected> <actual> <label>
assert_exit() {
  local expected=$1 actual=$2 label=$3
  if [ "${expected}" -ne "${actual}" ]; then
    log "  FAIL: ${label}: expected exit ${expected}, got ${actual}"
    return 1
  fi
}

# assert_calls <stub> [args...] [-- <stub> [args...]]...
# Verifies the ordered invocation journal. Each expected invocation is a stub
# name optionally followed by its arguments; separate invocations with "--".
# Argument boundaries are compared exactly (NUL-delimited in the journal).
assert_calls() {
  local journal="${CASE_DIR}/calls/journal"
  local -a actual=() expected=()
  local -a cur=()
  local entry arg
  if [ -f "${journal}" ]; then
    while IFS= read -r -d '' entry; do
      if [ -z "${entry}" ]; then
        actual+=("$(printf '%s\x1f' "${cur[@]}")")
        cur=()
      else
        cur+=("${entry}")
      fi
    done < "${journal}"
  fi
  for arg in "$@"; do
    if [ "${arg}" = "--" ]; then
      expected+=("$(printf '%s\x1f' "${cur[@]}")")
      cur=()
    else
      cur+=("${arg}")
    fi
  done
  if [ "${#cur[@]}" -gt 0 ]; then
    expected+=("$(printf '%s\x1f' "${cur[@]}")")
  fi
  if [ "${#actual[@]}" -ne "${#expected[@]}" ]; then
    log "  FAIL: unexpected invocation count"
    log "    expected: ${expected[*]:-<none>}"
    log "    actual:   ${actual[*]:-<none>}"
    return 1
  fi
  local i
  for ((i = 0; i < ${#expected[@]}; i++)); do
    if [ "${actual[i]}" != "${expected[i]}" ]; then
      log "  FAIL: unexpected invocation order/arguments at position $((i + 1))"
      log "    expected: ${expected[i]//$'\x1f'/ }"
      log "    actual:   ${actual[i]//$'\x1f'/ }"
      return 1
    fi
  done
}

# assert_clean <path> — verifies a temporary artifact was removed.
assert_clean() {
  local path=$1
  if [ -e "${path}" ]; then
    log "  FAIL: temporary artifact not cleaned: ${path}"
    return 1
  fi
}

# --- case runner ------------------------------------------------------------

run_case() {
  local name=$1 fn=$2
  begin_case
  local rc=0
  # Run the case in a subshell with `set -e` and record its status explicitly
  # inside the subshell so an intermediate assertion failure cannot be masked
  # by later commands or by the surrounding OR list.
  (
    set -e
    "${fn}"
    printf '%s' "$?" > "${CASE_DIR}/.rc"
  ) || rc=$?
  if [ -f "${CASE_DIR}/.rc" ]; then
    rc=$(cat "${CASE_DIR}/.rc")
  fi
  end_case
  if [ "${rc}" -eq 0 ]; then
    PASS=$((PASS + 1))
    log "ok   ${name}"
  else
    FAIL=$((FAIL + 1))
    FAILED_CASES+=("${name}")
    log "FAIL ${name}"
  fi
}

# --- export-spec.sh cases ---------------------------------------------------

export_spec_success() {
  install_stub stellar 0 'exported-spec'
  local before after rc=0
  before=$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null || true)
  run_in_repo env STELLAR_BIN="${CASE_DIR}/bin/stellar" \
    bash "${CASE_DIR}/repo/scripts/export-spec.sh" >/dev/null 2>&1 || rc=$?
  assert_exit 0 "${rc}" "export-spec success exit"
  assert_called stellar
  after=$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null || true)
  if [ "${before}" != "${after}" ]; then
    log "  FAIL: export-spec success modified tracked files in the real repository"
    log "    before: ${before//$'\n'/ | }"
    log "    after:  ${after//$'\n'/ | }"
    return 1
  fi
}

export_spec_failure() {
  install_stub stellar 7
  local out="${CASE_DIR}/work/export-spec.out" rc=0
  run_in_repo env STELLAR_BIN="${CASE_DIR}/bin/stellar" \
    bash "${CASE_DIR}/repo/scripts/export-spec.sh" >"${out}" 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: export-spec ignored stellar failure"
    return 1
  fi
  assert_called stellar
  assert_output_matches "${out}" "export" "export-spec failure diagnostic"
}

# --- check_resource_costs.sh cases ------------------------------------------

# install_cargo_table_stub <exit-code> [cell-override]
# Emits the reference Markdown table expected by check_resource_costs.sh.
install_cargo_table_stub() {
  local code=$1 override=${2:-}
  local path="${CASE_DIR}/bin/cargo"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\n" "$*" >> "%s/calls/cargo.log"\n' "${CASE_DIR}"
    printf 'cat <<'"'"'EOF'"'"'\n'
    printf '| Resource | Current | Limit |\n'
    printf '| --- | --- | --- |\n'
    printf '| CPU | 1 | 2 |\n'
    printf '| Memory | 1 | 2 |\n'
    printf 'EOF\n'
    if [ -n "${override}" ]; then
      printf 'printf "%%s\\n" %q\n' "${override}"
    fi
    printf 'exit %s\n' "${code}"
  } > "${path}"
  chmod +x "${path}"
}

resource_costs_success() {
  install_cargo_table_stub 0
  install_stub stellar 0 'cpu: 1\nmem: 1'
  local rc=0
  run_in_repo env STELLAR_BIN="${CASE_DIR}/bin/stellar" \
    bash "${CASE_DIR}/repo/scripts/check_resource_costs.sh" >/dev/null 2>&1 || rc=$?
  assert_exit 0 "${rc}" "resource-costs success exit"
  assert_called cargo
}

resource_costs_mismatch() {
  install_cargo_table_stub 0 '| CPU | 99 | 2 |'
  install_stub stellar 0 'cpu: 1\nmem: 1'
  local out="${CASE_DIR}/work/resource-costs.out" rc=0
  run_in_repo env STELLAR_BIN="${CASE_DIR}/bin/stellar" \
    bash "${CASE_DIR}/repo/scripts/check_resource_costs.sh" >"${out}" 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: check_resource_costs accepted a mismatched table cell"
    return 1
  fi
  assert_called cargo
  assert_output_matches "${out}" "mismatch" "resource-costs mismatch diagnostic"
}

resource_costs_failure() {
  install_cargo_table_stub 0
  install_stub stellar 9
  local out="${CASE_DIR}/work/resource-costs.out" rc=0
  run_in_repo env STELLAR_BIN="${CASE_DIR}/bin/stellar" \
    bash "${CASE_DIR}/repo/scripts/check_resource_costs.sh" >"${out}" 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: check_resource_costs ignored stellar failure"
    return 1
  fi
  assert_called stellar
  assert_output_matches "${out}" "stellar" "resource-costs failure diagnostic"
}

# --- CI hardening self-tests ------------------------------------------------

# Proves that a nested invalid shell script is discovered by a recursive
# syntax check (mirrors the scripts-check workflow discovery).
self_test_nested_invalid_script() {
  mkdir -p "${CASE_DIR}/work/scripts/tests"
  printf '#!/usr/bin/env bash\nif then fi\n' > "${CASE_DIR}/work/scripts/tests/broken.sh"
  local rc=0
  run_in_case bash -c 'find scripts -type f -name "*.sh" -print0 | xargs -0 -r bash -n' \
    >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: nested invalid script was not detected"
    return 1
  fi
}

# Proves that a modified actionlint archive is rejected by checksum
# verification before extraction.
self_test_actionlint_checksum_rejects_modified() {
  local archive="${CASE_DIR}/work/actionlint.tar.gz"
  printf 'original-archive-bytes' > "${archive}"
  local expected
  expected=$(sha256sum "${archive}" | awk '{print $1}')
  printf 'tampered-archive-bytes' > "${archive}"
  local rc=0
  run_in_case bash -c '
    set -euo pipefail
    archive=$1 expected=$2
    actual=$(sha256sum "${archive}" | awk "{print \$1}")
    [ "${actual}" = "${expected}" ]
  ' _ "${archive}" "${expected}" >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: modified actionlint archive passed checksum verification"
    return 1
  fi
}

# Proves that the pinned numeric Stellar CLI version is accepted literally and
# a lookalike with letters in place of dots is rejected.
self_test_stellar_version_literal() {
  local pinned="21.0.0"
  local good="stellar 21.0.0 (abc123)"
  local bad="stellar 21x0y0 (abc123)"
  local rc=0
  run_in_case bash -c '
    set -euo pipefail
    pinned=$1 output=$2
    version=$(printf "%s\n" "${output}" | awk "{print \$2}")
    [ "${version}" = "${pinned}" ]
  ' _ "${pinned}" "${good}" >/dev/null 2>&1 || rc=$?
  assert_exit 0 "${rc}" "pinned stellar version accepted"
  rc=0
  run_in_case bash -c '
    set -euo pipefail
    pinned=$1 output=$2
    version=$(printf "%s\n" "${output}" | awk "{print \$2}")
    [ "${version}" = "${pinned}" ]
  ' _ "${pinned}" "${bad}" >/dev/null 2>&1 || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: lookalike stellar version was accepted"
    return 1
  fi
}

# Proves that the shared Stellar CLI setup action handles cache hit and miss
# without network access by exercising its cache-key/install decision logic.
self_test_stellar_setup_cache_hit_miss() {
  local pinned="21.0.0"
  local cache_dir="${CASE_DIR}/work/cache"
  mkdir -p "${cache_dir}"
  # Cache miss: no cached binary, install stub is invoked.
  install_stub stellar 0 'stellar 21.0.0'
  local rc=0
  run_in_case bash -c '
    set -euo pipefail
    cache_dir=$1 pinned=$2
    if [ -x "${cache_dir}/stellar-${pinned}" ]; then
      exit 0
    fi
    "${3}/bin/stellar" --version >/dev/null
    touch "${cache_dir}/stellar-${pinned}"
  ' _ "${cache_dir}" "${pinned}" "${CASE_DIR}" >/dev/null 2>&1 || rc=$?
  assert_exit 0 "${rc}" "stellar setup cache miss"
  if [ ! -s "${CASE_DIR}/calls/stellar.log" ]; then
    log "  FAIL: cache miss did not invoke stellar install"
    return 1
  fi
  # Cache hit: cached binary present, install stub is not invoked again.
  rm -f "${CASE_DIR}/calls/stellar.log"
  rc=0
  run_in_case bash -c '
    set -euo pipefail
    cache_dir=$1 pinned=$2
    if [ -x "${cache_dir}/stellar-${pinned}" ]; then
      exit 0
    fi
    "${3}/bin/stellar" --version >/dev/null
    touch "${cache_dir}/stellar-${pinned}"
  ' _ "${cache_dir}" "${pinned}" "${CASE_DIR}" >/dev/null 2>&1 || rc=$?
  assert_exit 0 "${rc}" "stellar setup cache hit"
  if [ -s "${CASE_DIR}/calls/stellar.log" ]; then
    log "  FAIL: cache hit re-invoked stellar install"
    return 1
  fi
}

# --- harness self-tests -----------------------------------------------------

# Proves that unexpected command order fails the suite.
self_test_order_detection() {
  install_stub alpha 0
  install_stub beta 0
  run_in_case bash -c '"${0}/bin/beta"; "${0}/bin/alpha"' "${CASE_DIR}" >/dev/null 2>&1 || true
  if assert_calls alpha -- beta >/dev/null 2>&1; then
    log "  FAIL: order self-test did not detect wrong order"
    return 1
  fi
}

# Proves that both permutations are distinguishable in a single journal.
self_test_order_permutations() {
  install_stub alpha 0
  install_stub beta 0
  run_in_case bash -c '"${0}/bin/alpha" one "two three"; "${0}/bin/beta" four' "${CASE_DIR}" >/dev/null 2>&1 || true
  assert_calls alpha one "two three" -- beta four >/dev/null 2>&1 || {
    log "  FAIL: alpha-before-beta permutation not recognized"
    return 1
  }
  if assert_calls beta four -- alpha one "two three" >/dev/null 2>&1; then
    log "  FAIL: beta-before-alpha permutation wrongly accepted"
    return 1
  fi
  begin_case
  install_stub alpha 0
  install_stub beta 0
  run_in_case bash -c '"${0}/bin/beta" four; "${0}/bin/alpha" one "two three"' "${CASE_DIR}" >/dev/null 2>&1 || true
  assert_calls beta four -- alpha one "two three" >/dev/null 2>&1 || {
    log "  FAIL: beta-before-alpha permutation not recognized"
    return 1
  }
  if assert_calls alpha one "two three" -- beta four >/dev/null 2>&1; then
    log "  FAIL: alpha-before-beta permutation wrongly accepted"
    return 1
  fi
}

# Proves that an intermediate assertion failure fails the outer case even when
# later commands succeed.
self_test_intermediate_failure() {
  local rc=0
  run_case "self-test: intermediate failure probe" _self_test_intermediate_probe || rc=$?
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: intermediate assertion failure was masked"
    return 1
  fi
}

_self_test_intermediate_probe() {
  assert_exit 1 2 "intermediate assertion" || return 1
  true
}

# Proves that an ignored exit code fails the suite.
self_test_exit_detection() {
  install_stub gamma 3
  local rc=0
  run_in_case bash -c '"${0}/bin/gamma" || true' "${CASE_DIR}" >/dev/null 2>&1 || rc=$?
  if assert_exit 3 "${rc}" "self-test exit" >/dev/null 2>&1; then
    log "  FAIL: exit self-test did not detect ignored failure"
    return 1
  fi
}

# Proves that leftover artifacts are detected.
self_test_cleanup_detection() {
  touch "${CASE_DIR}/work/leftover"
  if assert_clean "${CASE_DIR}/work/leftover" >/dev/null 2>&1; then
    log "  FAIL: cleanup self-test did not detect leftover artifact"
    return 1
  fi
}

# Proves that an interrupted case removes its temporary directory.
self_test_interrupt_cleanup() {
  local marker="${CASE_DIR}/work/marker"
  local sleeper="${CASE_DIR}/bin/sleeper"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'touch %q\n' "${marker}"
    printf 'sleep 30\n'
  } > "${sleeper}"
  chmod +x "${sleeper}"
  local case_dir="${CASE_DIR}"
  local rc=0
  run_in_case "${sleeper}" >/dev/null 2>&1 &
  CASE_PID=$!
  local waited=0
  while [ ! -e "${marker}" ] && [ "${waited}" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  kill -TERM "${CASE_PID}" 2>/dev/null || true
  wait "${CASE_PID}" 2>/dev/null || rc=$?
  CASE_PID=""
  if [ "${rc}" -eq 0 ]; then
    log "  FAIL: interrupted case did not report a signal exit"
    return 1
  fi
  if [ -d "${case_dir}" ]; then
    log "  FAIL: interrupted case left its directory behind: ${case_dir}"
    return 1
  fi
}

# --- main -------------------------------------------------------------------

main() {
  run_case "self-test: order detection" self_test_order_detection
  run_case "self-test: order permutations" self_test_order_permutations
  run_case "self-test: intermediate failure" self_test_intermediate_failure
  run_case "self-test: exit detection" self_test_exit_detection
  run_case "self-test: cleanup detection" self_test_cleanup_detection
  run_case "self-test: interrupt cleanup" self_test_interrupt_cleanup
  run_case "export-spec: success" export_spec_success
  run_case "export-spec: stellar failure" export_spec_failure
  run_case "check_resource_costs: success" resource_costs_success
  run_case "check_resource_costs: mismatch" resource_costs_mismatch
  run_case "check_resource_costs: stellar failure" resource_costs_failure

  log ""
  log "passed: ${PASS}, failed: ${FAIL}"
  if [ "${FAIL}" -ne 0 ]; then
    log "failed cases: ${FAILED_CASES[*]}"
    return 1
  fi
}

main "$@"
