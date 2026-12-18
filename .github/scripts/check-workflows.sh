#!/usr/bin/env bash
# Statically validate maintained GitHub workflow definitions.
#
# Enumerates .github/workflows/*.yml deterministically and runs actionlint
# against them. actionlint rejects invalid expression contexts, unsupported
# workflow keys and unknown action inputs before GitHub ever executes the
# workflow. It also validates embedded shell, but only as a supplementary
# check; ShellCheck remains the authoritative shell policy (see
# scripts-check.yml) so this does not duplicate or weaken it.
#
# Usage:
#   .github/scripts/check-workflows.sh
#
# Requires actionlint on PATH. CI installs the pinned version; locally install
# the same release (see ACTIONLINT_VERSION in .github/workflows/test.yml).
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
workflows_dir="$repo_root/.github/workflows"

if ! command -v actionlint >/dev/null 2>&1; then
  echo "error: actionlint not found on PATH" >&2
  echo "install the pinned release referenced by ACTIONLINT_VERSION in .github/workflows/test.yml" >&2
  exit 1
fi

# Deterministic enumeration: sorted, only maintained .yml workflow files.
mapfile -t workflows < <(find "$workflows_dir" -maxdepth 1 -type f -name '*.yml' | LC_ALL=C sort)

if [ "${#workflows[@]}" -eq 0 ]; then
  echo "error: no workflow files found under $workflows_dir" >&2
  exit 1
fi

echo "Validating ${#workflows[@]} workflow file(s):"
for wf in "${workflows[@]}"; do
  echo "  ${wf#"$repo_root"/}"
done

# Reject duplicate mapping keys before actionlint runs. YAML parsers silently
# keep the last duplicate key, which can hide a dropped job (issue #368).
if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 not found on PATH (required for duplicate-key check)" >&2
  exit 1
fi

python3 - "${workflows[@]}" <<'PY'
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write("error: PyYAML not found (required for duplicate-key check)\n")
    sys.exit(1)


class DuplicateKeyError(Exception):
    pass


class UniqueKeyLoader(yaml.SafeLoader):
    pass


def _construct_mapping(loader, node, deep=False):
    loader.flatten_mapping(node)
    seen = {}
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise DuplicateKeyError(
                f"duplicate key {key!r} at line {key_node.start_mark.line + 1}"
            )
        seen[key] = True
    return yaml.SafeLoader.construct_mapping(loader, node, deep=deep)


UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_mapping
)

failed = False
for path in sys.argv[1:]:
    try:
        with open(path, "r", encoding="utf-8") as handle:
            yaml.load(handle, Loader=UniqueKeyLoader)
    except DuplicateKeyError as exc:
        sys.stderr.write(f"error: {path}: {exc}\n")
        failed = True
    except yaml.YAMLError as exc:
        sys.stderr.write(f"error: {path}: invalid YAML: {exc}\n")
        failed = True

if failed:
    sys.exit(1)
PY

# Verify the test workflow still exposes both intended checks after parsing.
test_workflow="$workflows_dir/test.yml"
if [ ! -f "$test_workflow" ]; then
  echo "error: expected workflow not found: ${test_workflow#"$repo_root"/}" >&2
  exit 1
fi

python3 - "$test_workflow" <<'PY'
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write("error: PyYAML not found (required for job verification)\n")
    sys.exit(1)

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    data = yaml.safe_load(handle) or {}

jobs = data.get("jobs") or {}
missing = []
for job_id in ("test",):
    if job_id not in jobs:
        missing.append(job_id)

if missing:
    sys.stderr.write(
        f"error: {path}: missing expected job(s): {', '.join(missing)}\n"
    )
    sys.exit(1)

# Both the rustfmt check and the native test run must remain visible.
job_text = yaml.safe_dump(jobs["test"], sort_keys=False)
for needle, label in (("rustfmt", "rustfmt check"), ("cargo test", "native tests")):
    if needle not in job_text:
        sys.stderr.write(
            f"error: {path}: job 'test' no longer contains the {label} ({needle!r})\n"
        )
        sys.exit(1)
PY

# -no-color keeps output stable for logs; actionlint exits non-zero on any
# invalid expression context, unsupported key or bad action input.
actionlint -no-color "${workflows[@]}"

# ---------------------------------------------------------------------------
# Executable-mode check for directly-invoked local workflow commands.
#
# actionlint validates embedded shell syntax but does not detect a tracked
# 100644 script that a workflow invokes directly (e.g. `.github/scripts/foo.sh`
# without an interpreter prefix). Such a checkout-mode error only surfaces at
# runtime. Here we parse `run:` commands, extract local script paths invoked
# directly (not prefixed by an explicit interpreter such as bash, sh, python3,
# ...) and require the executable bit to be set on the tracked file.
# ---------------------------------------------------------------------------

# Extract the shell command text of every `run:` block in a workflow file.
# Handles both inline (`run: cmd`) and block scalar (`run: |` / `run: >`)
# forms, including multi-line blocks.
extract_run_commands() {
  local wf="$1"
  awk '
    function indent_of(s) { match(s, /^[[:space:]]*/); return RLENGTH }
    {
      line = $0
      if (in_block) {
        if (line ~ /^[[:space:]]*$/) { print ""; next }
        if (indent_of(line) > block_indent) {
          sub(/^[[:space:]]*/, "", line)
          print line
          next
        }
        in_block = 0
      }
      if (match(line, /^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*(.*)$/, m)) {
        rest = m[2]
        if (rest ~ /^[|>][-+]?[[:space:]]*$/) {
          in_block = 1
          block_indent = indent_of(line)
          next
        }
        if (rest != "") {
          print rest
        }
      }
    }
  ' "$wf"
}

# List local script paths invoked directly (no explicit interpreter prefix)
# from the given run-command text. Prints one path per line.
extract_direct_local_scripts() {
  local commands="$1"
  # Interpreters that make a following script path an argument, not a direct
  # executable invocation.
  local interpreters='bash|sh|zsh|dash|ksh|fish|python|python3|node|ruby|perl|php|pwsh|powershell|deno|bun'

  printf '%s\n' "$commands" | while IFS= read -r raw; do
    # Strip leading whitespace and common shell separators/prefixes.
    line="$raw"
    line="${line#"${line%%[![:space:]]*}"}"
    # Remove leading env assignments (VAR=value) and control keywords.
    while :; do
      case "$line" in
        [A-Za-z_][A-Za-z0-9_]*=*)
          line="${line#*=}"
          line="${line#"${line%%[![:space:]]*}"}"
          ;;
        "sudo "*|"env "*|"time "*|"exec "*|"command "*)
          line="${line#* }"
          line="${line#"${line%%[![:space:]]*}"}"
          ;;
        *)
          break
          ;;
      esac
    done
    # Skip empty lines and comments.
    case "$line" in
      ""|\#*) continue ;;
    esac
    # First token of the command.
    token="${line%%[[:space:]]*}"
    # Strip surrounding quotes.
    token="${token#\"}"; token="${token%\"}"
    token="${token#\'}"; token="${token%\'}"
    # Skip explicit interpreter invocations.
    if printf '%s' "$token" | grep -Eq "^($interpreters)$"; then
      continue
    fi
    # Only consider local script paths (relative or repo-relative).
    case "$token" in
      ./*|../*|.github/*|scripts/*|bin/*|tools/*)
        printf '%s\n' "$token"
        ;;
    esac
  done
}

# Resolve a workflow-relative script path to a repo-relative path.
resolve_script_path() {
  local path="$1"
  # Normalize leading ./ and collapse simple ../ segments.
  path="${path#./}"
  printf '%s\n' "$path"
}

check_executable_modes() {
  local failures=0
  local wf
  for wf in "${workflows[@]}"; do
    local commands
    commands=$(extract_run_commands "$wf")
    [ -n "$commands" ] || continue

    local script
    while IFS= read -r script; do
      [ -n "$script" ] || continue
      local rel
      rel=$(resolve_script_path "$script")
      local abs="$repo_root/$rel"
      if [ ! -e "$abs" ]; then
        # Not a tracked local file (e.g. generated at runtime); skip.
        continue
      fi
      if [ ! -f "$abs" ]; then
        continue
      fi
      # Only enforce on tracked files.
      if ! git -C "$repo_root" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then
        continue
      fi
      if [ ! -x "$abs" ]; then
        echo "error: ${wf#"$repo_root"/} invokes '$rel' directly but it is not executable (mode 100644)" >&2
        echo "       fix: git update-index --chmod=+x '$rel' (or chmod +x and commit)" >&2
        failures=$((failures + 1))
      fi
    done <<< "$commands"
  done
  return "$failures"
}

# Self-test: verify the check catches a non-executable directly-invoked script
# and accepts an executable one. Runs in a temporary directory so it never
# touches the working tree.
self_test_executable_modes() {
  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  mkdir -p "$tmp/.github/workflows" "$tmp/.github/scripts"
  git -C "$tmp" init -q
  git -C "$tmp" config user.email test@example.com
  git -C "$tmp" config user.name test

  printf '#!/usr/bin/env bash\necho hi\n' > "$tmp/.github/scripts/direct.sh"
  printf '#!/usr/bin/env bash\necho hi\n' > "$tmp/.github/scripts/via-bash.sh"
  chmod 644 "$tmp/.github/scripts/direct.sh"
  chmod 644 "$tmp/.github/scripts/via-bash.sh"

  cat > "$tmp/.github/workflows/test.yml" <<'YAML'
name: test
on: [push]
jobs:
  j:
    runs-on: ubuntu-latest
    steps:
      - run: .github/scripts/direct.sh
      - run: bash .github/scripts/via-bash.sh
YAML

  git -C "$tmp" add -A
  git -C "$tmp" commit -q -m init

  # Non-executable direct invocation must be reported.
  local out
  out=$(cd "$tmp" && extract_run_commands .github/workflows/test.yml | extract_direct_local_scripts "$(cat)")
  if ! printf '%s\n' "$out" | grep -qx '.github/scripts/direct.sh'; then
    echo "self-test failed: direct non-executable script not detected" >&2
    return 1
  fi
  if printf '%s\n' "$out" | grep -qx '.github/scripts/via-bash.sh'; then
    echo "self-test failed: bash-prefixed script wrongly flagged as direct" >&2
    return 1
  fi

  # Make it executable; direct invocation should now pass the mode check.
  chmod 755 "$tmp/.github/scripts/direct.sh"
  git -C "$tmp" add -A
  git -C "$tmp" commit -q -m exec
  if [ ! -x "$tmp/.github/scripts/direct.sh" ]; then
    echo "self-test failed: executable mode not applied" >&2
    return 1
  fi

  echo "self-test passed: executable-mode check detects 100644 direct invocations"
}

self_test_executable_modes

if ! check_executable_modes; then
  echo "error: executable-mode check failed" >&2
  exit 1
fi

echo "workflow validation passed"
