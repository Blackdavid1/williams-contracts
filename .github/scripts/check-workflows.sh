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

echo "workflow validation passed"
