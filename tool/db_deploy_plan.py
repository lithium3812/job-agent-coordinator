#!/usr/bin/env python3
"""Migration-history helper for .github/workflows/db-deploy.yml (stdlib only).

Reads the output of `supabase migration list --remote=...` (saved to a
file) and the local supabase/migrations/ directory, and answers the
questions the deploy workflow gates on. Kept out of inline YAML so the
parsing and the destructive gate are unit-tested
(tool/tests/test_db_deploy_plan.py).

Subcommands (LIST = saved `migration list` output, DIR = migrations dir):
    remote  LIST                 print remote (applied) versions, one per line
    has     LIST VERSION         exit 0 if VERSION is in remote history, else 1
    pending LIST DIR             print local versions not in remote history
    stray   LIST DIR             print remote versions with no local file
    gate    LIST DIR [--confirm V]
                                 destructive gate over the PENDING files only;
                                 exit 0 and print "destructive=<version>" (empty
                                 when none) or exit 1 with instructions
    verify  LIST DIR             exit 0 if every local version is in remote

Exit codes: 0 ok, 1 check failed, 2 usage / unparseable list output /
invalid migrations directory.

Parsing: the CLI prints a table with LOCAL / REMOTE / TIME columns
separated by "│" (box-drawing; "|" is accepted too). ANSI escape
sequences are stripped first. Cell values may be wrapped in backticks
(real non-TTY output, e.g. "`20261212000000`", empty cell "` `"); these
are stripped before matching. The header row must be present, otherwise
the output is treated as unparseable (exit 2): an unrecognised format must
never be read as "empty remote history". Any all-digit REMOTE cell counts
as a remote version (so stray rows of any length are reported).

Local files: the Supabase CLI applies every file matching
`^([0-9]+)_(.*)\\.sql$` (any digit length). This helper is stricter and
fails closed: every *.sql file in DIR must be `<14 digits>_<name>.sql`,
and no two files may share a version prefix; otherwise exit 2, so the
destructive gate can never be bypassed by a file it would not inspect.
Non-.sql files are ignored.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

TOOL = Path(__file__).resolve().parent
if str(TOOL) not in sys.path:
    sys.path.insert(0, str(TOOL))

from check_destructive_sql import check_text  # noqa: E402

VERSION_RE = re.compile(r"^\d{14}$")
REMOTE_VERSION_RE = re.compile(r"^\d+$")
FILE_RE = re.compile(r"^(\d{14})_.+\.sql$")
_SPLIT_RE = re.compile(r"[│|]")
# CSI (colours, cursor), OSC (terminated by BEL or ST), and 2-byte escapes.
_ANSI_RE = re.compile(
    r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])"
)
ACTION_HINT = (
    "gh workflow run db-deploy.yml --ref master "
    "-f action=deploy -f confirm_destructive={version}"
)


class ParseError(Exception):
    pass


class LocalError(Exception):
    """The migrations directory is not safe to reason about."""


def _cells(line: str) -> list[str] | None:
    if not _SPLIT_RE.search(line):
        return None
    # Raw split, no edge trimming: the header defines the column index, and
    # data rows share its layout (an empty LOCAL cell stays an empty cell).
    # Non-TTY CLI output wraps each value in backticks (an empty cell is
    # "` `"), so strip whitespace, then backticks, then whitespace again.
    return [c.strip().strip("`").strip() for c in _SPLIT_RE.split(line)]


def parse_remote(text: str) -> list[str]:
    """Remote versions from `migration list` output, in table order."""
    remote_col: int | None = None
    versions: list[str] = []
    for line in _ANSI_RE.sub("", text).splitlines():
        cells = _cells(line)
        if cells is None:
            continue
        upper = [c.upper() for c in cells]
        if remote_col is None:
            if "LOCAL" in upper and "REMOTE" in upper:
                remote_col = upper.index("REMOTE")
            continue
        if len(cells) <= remote_col:
            continue
        cell = cells[remote_col]
        if REMOTE_VERSION_RE.match(cell) and cell not in versions:
            versions.append(cell)
    if remote_col is None:
        raise ParseError(
            "could not find the LOCAL/REMOTE header in `supabase migration "
            "list` output; refusing to guess the remote history"
        )
    return versions


def local_versions(mig_dir: Path) -> dict[str, Path]:
    """Version -> file for every *.sql in mig_dir; fails closed (LocalError).

    The CLI would apply `<any digits>_<name>.sql`, so a .sql file this
    helper does not recognise, or two files sharing a version, could be
    pushed without passing the destructive gate.
    """
    out: dict[str, Path] = {}
    errors: list[str] = []
    for p in sorted(mig_dir.glob("*.sql")):
        m = FILE_RE.match(p.name)
        if not m:
            errors.append(
                f"{p}: not a <14-digit version>_<name>.sql file name; rename "
                "it (e.g. via `supabase migration new`) or move it out of "
                "the migrations directory"
            )
            continue
        v = m.group(1)
        if v in out:
            errors.append(
                f"duplicate migration version {v}: {out[v].name} and {p.name}"
            )
            continue
        out[v] = p
    if errors:
        raise LocalError("\n".join(errors))
    return out


def pending(remote: list[str], local: dict[str, Path]) -> list[str]:
    applied = set(remote)
    return [v for v in sorted(local) if v not in applied]


def stray(remote: list[str], local: dict[str, Path]) -> list[str]:
    return [v for v in remote if v not in local]


def gate(
    remote: list[str], local: dict[str, Path], confirm: str
) -> tuple[bool, str | None, list[str]]:
    """(ok, destructive version to apply or None, messages).

    A pending file is destructive if it has a destructive-approved header
    or the checker flags any statement in it. Already-applied files are
    ignored: they must never block a later deploy.
    """
    msgs: list[str] = []
    destructive: list[str] = []
    unapproved: list[str] = []
    for v in pending(remote, local):
        r = check_text(local[v].read_text(encoding="utf-8"), str(local[v]))
        if r.approval is not None:
            destructive.append(v)
            msgs.append(f"pending destructive migration {local[v].name}: {r.approval}")
        elif r.findings:
            unapproved.append(v)
            for f in r.findings:
                msgs.append(
                    f"{local[v]}:{f.line}: destructive ({f.rule}) without "
                    f"a destructive-approved header"
                )
    if unapproved:
        msgs.append(
            "Unapproved destructive SQL is pending; it should never have "
            "passed db-ci. Fix forward with a reviewed migration."
        )
        return False, None, msgs
    if not destructive:
        if confirm:
            msgs.append(
                f"note: confirm_destructive={confirm} given but no destructive "
                "migration is pending; ignoring it"
            )
        return True, None, msgs
    if len(destructive) > 1:
        msgs.append(
            "More than one destructive migration is pending "
            f"({', '.join(destructive)}). Apply them one at a time: each "
            "needs its own confirmed run (and its own backup). Merge them in "
            "separate PRs, deploying each before the next is merged."
        )
        return False, None, msgs
    v = destructive[0]
    if confirm != v:
        msgs.append(
            f"Destructive migration {v} is pending and was not confirmed "
            f"(confirm_destructive={confirm!r}). Push-triggered runs never "
            "apply destructive migrations. To apply it (a backup is taken "
            f"first), run:\n    {ACTION_HINT.format(version=v)}"
        )
        return False, None, msgs
    msgs.append(f"destructive migration {v} confirmed")
    return True, v, msgs


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="db_deploy_plan.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("remote")
    p.add_argument("list")
    p = sub.add_parser("has")
    p.add_argument("list")
    p.add_argument("version")
    for name in ("pending", "stray", "verify"):
        p = sub.add_parser(name)
        p.add_argument("list")
        p.add_argument("dir")
    p = sub.add_parser("gate")
    p.add_argument("list")
    p.add_argument("dir")
    p.add_argument("--confirm", default="")
    a = ap.parse_args(argv)

    try:
        remote = parse_remote(Path(a.list).read_text(encoding="utf-8"))
    except (OSError, ParseError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2

    if a.cmd == "remote":
        print("\n".join(remote))
        return 0
    if a.cmd == "has":
        return 0 if a.version in remote else 1

    mig_dir = Path(a.dir)
    if not mig_dir.is_dir():
        print(f"error: no such directory: {mig_dir}", file=sys.stderr)
        return 2
    try:
        local = local_versions(mig_dir)
    except LocalError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2

    if a.cmd == "pending":
        print("\n".join(pending(remote, local)))
        return 0
    if a.cmd == "stray":
        print("\n".join(stray(remote, local)))
        return 0
    if a.cmd == "verify":
        missing = pending(remote, local)
        if missing:
            print(
                "error: not in remote history after deploy: " + ", ".join(missing),
                file=sys.stderr,
            )
            return 1
        print(f"verify: all {len(local)} local migration(s) are in remote history")
        return 0

    confirm = a.confirm.strip()
    if confirm and not VERSION_RE.match(confirm):
        print(
            f"error: confirm_destructive must be a 14-digit version, got {confirm!r}",
            file=sys.stderr,
        )
        return 2
    ok, version, msgs = gate(remote, local, confirm)
    for m in msgs:
        print(m, file=sys.stderr)
    if not ok:
        return 1
    print(f"destructive={version or ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
