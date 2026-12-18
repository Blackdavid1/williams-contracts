#!/usr/bin/env python3
"""Generate (or --check) the README "Contract Functions" table from the
public entry points declared in contracts/will/src/lib.rs (issue #235)."""
import re, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB = ROOT / "contracts/will/src/lib.rs"
README = ROOT / "README.md"
BEGIN, END = "<!-- api-table:begin -->", "<!-- api-table:end -->"
USAGE = "usage: gen-api-table.py [--check]"


def parse_args(argv):
    check = False
    for arg in argv:
        if arg == "--check":
            check = True
        else:
            sys.stderr.write(f"gen-api-table.py: unrecognized argument: {arg}\n{USAGE}\n")
            sys.exit(2)
    return check


def contract_impl_ranges(src):
    """Return (start, end) offsets of the body of each #[contractimpl] impl block."""
    ranges = []
    for m in re.finditer(r"#\[contractimpl[^\]]*\]\s*impl\b[^{]*\{", src):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        ranges.append((m.end(), i - 1))
    return ranges


def signatures(src):
    ranges = contract_impl_ranges(src)
    for m in re.finditer(r"\n    pub fn (\w+)\(", src):
        if not any(lo <= m.start() < hi for lo, hi in ranges):
            continue
        i, depth = m.end(), 1
        while depth:
            depth += {"(": 1, ")": -1}.get(src[i], 0)
            i += 1
        args = src[m.end():i - 1]
        ret = re.match(r"\s*(?:->\s*([^{]+?))?\s*\{", src[i:]).group(1)
        parts, depth, cur = [], 0, ""
        for ch in args:
            depth += {"<": 1, "(": 1, ">": -1, ")": -1}.get(ch, 0)
            if ch == "," and depth == 0:
                parts.append(cur); cur = ""
            else:
                cur += ch
        parts.append(cur)
        params = []
        for p in parts:
            if ":" not in p:
                continue
            name, typ = p.split(":", 1)
            name, typ = name.strip(), " ".join(typ.split())
            if name == "env" or typ == "Env":
                continue
            params.append(f"{name}: {typ}")
        yield m.group(1), params, ret


def table():
    rows = ["| Function | Parameters | Returns |", "|---|---|---|"]
    for name, params, ret in signatures(LIB.read_text()):
        p = ", ".join(f"`{x}`" for x in params) or "—"
        r = f"`{' '.join(ret.split())}`" if ret else "—"
        rows.append(f"| `{name}` | {p} | {r} |")
    return "\n".join(rows)


def split_readme(readme):
    begins, ends = readme.count(BEGIN), readme.count(END)
    if begins == 0:
        sys.exit(f"README is missing the API table marker {BEGIN}")
    if ends == 0:
        sys.exit(f"README is missing the API table marker {END}")
    if begins > 1:
        sys.exit(f"README contains repeated API table marker {BEGIN}")
    if ends > 1:
        sys.exit(f"README contains repeated API table marker {END}")
    b, e = readme.index(BEGIN), readme.index(END)
    if e < b:
        sys.exit(f"README API table markers are reversed: {END} appears before {BEGIN}")
    return readme[:b], readme[b + len(BEGIN):e], readme[e + len(END):]


check = parse_args(sys.argv[1:])
readme = open(README).read()
head, _, tail = split_readme(readme)
new = f"{head}{BEGIN}\n{table()}\n{END}{tail}"
if check:
    if new != readme:
        sys.exit("README function table is stale; run scripts/gen-api-table.py")
else:
    README.write_text(new)
