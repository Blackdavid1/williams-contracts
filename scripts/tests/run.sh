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
# given code. Invocations are appended to ${CASE_DIR}/calls/<name>.log.
install_stub() {
  local name=$1 code=$2 out=${3:-}
  local path="${CASE_DIR}/bin/${name}"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\n" "$*" >> "%s/calls/%s.log"\n' "${CASE_DIR}" "${name}"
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

# assert_calls <stub> <expected-lines...> — verifies recorded invocation order.
assert_calls() {
  local stub=$1; shift
  local log_file="${CASE_DIR}/calls/${stub}.log"
  local actual expected
  actual=$(cat "${log_file}" 2>/dev/null || true)
  expected=$(printf '%s\n' "$@")
  if [ "${actual}" != "${expected}" ]; then
    log "  FAIL: unexpected ${stub} invocations"
    log "    expected: ${expected//$'\n'/ | }"
    log "    actual:   ${actual//$'\n'/ | }"
    return 1
  fi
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
  ( set -e; "${fn}" ) || rc=$?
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

# --- harness self-tests -----------------------------------------------------

# Proves that unexpected command order fails the suite.
self_test_order_detection() {
  install_stub alpha 0
  install_stub beta 0
  run_in_case bash -c '"${0}/bin/beta"; "${0}/bin/alpha"' "${CASE_DIR}" >/dev/null 2>&1 || true
  if assert_calls alpha beta >/dev/null 2>&1; then
    log "  FAIL: order self-test did not detect wrong order"
    return 1
  fi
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
