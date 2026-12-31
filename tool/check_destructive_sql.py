#!/usr/bin/env python3
"""Destructive-DDL gate for supabase/migrations/*.sql (stdlib only).

A migration that can lose data must say so in its header:

    -- destructive-approved: <reason>

Flagged statements:
  - DROP TABLE / DROP SCHEMA (with or without IF EXISTS)
  - ALTER TABLE ... DROP [COLUMN] (also a bare "drop column" clause;
    DROP CONSTRAINT and the ALTER COLUMN ... DROP DEFAULT/NOT NULL/
    EXPRESSION/IDENTITY sub-clauses are not flagged)
  - TRUNCATE (not the TRUNCATE privilege or trigger event: "... TRUNCATE ON")
  - DELETE FROM ... without a WHERE clause at its own nesting level
    (a WHERE elsewhere in the statement, e.g. after a data-modifying CTE,
    does not count)
  - ALTER TABLE ... ALTER [COLUMN] ... [SET DATA] TYPE

Code objects (drop function/policy/trigger/index/view ... then create)
are NOT flagged: replacing them loses no data.

The header is the leading run of comment/blank lines before the first
statement; the reason must be non-empty. Comments and quoted strings
are ignored when matching; the text inside dollar-quoted bodies IS
scanned (a DO block runs at migration time), so a function body with an
unconditional DELETE is flagged too and needs the header. E'...' strings
honour backslash escapes, and quotes inside a dollar-quoted body cannot
run past its closing delimiter.

Not inspected: dynamic SQL built from strings (EXECUTE 'drop table ...'
in a DO block or function). Review such migrations by hand.

Usage:
    python3 tool/check_destructive_sql.py [FILE_OR_DIR ...]
Default target: supabase/migrations. Exit 0 = clean (or every
destructive file approved), 1 = unapproved destructive SQL, 2 = usage.
Approved destructive files are listed on stdout as
"APPROVED <file>: <reason>" so a deploy step can gate on them.
"""
from __future__ import annotations

import re
import sys
from dataclasses import dataclass
from pathlib import Path

APPROVAL_RE = re.compile(r"^\s*--\s*destructive-approved:\s*(\S.*?)\s*$", re.I)

_DOLLAR_TAG_RE = re.compile(r"\$([A-Za-z_][A-Za-z0-9_]*)?\$")

# A column name as it appears after strip_sql (quoted identifiers are kept).
_IDENT = r'(?:"[^"]*"|[a-z_][a-z0-9_$]*)'

RULES: list[tuple[str, re.Pattern[str]]] = [
    ("drop table", re.compile(r"\bdrop\s+table\b")),
    ("drop schema", re.compile(r"\bdrop\s+schema\b")),
    (
        "drop column",
        re.compile(
            r"\bdrop\s+column\b"
            # COLUMN is optional in ALTER TABLE ... DROP [COLUMN] name.
            r"|\balter\s+table\b[^;]*?[\s,]drop\s+"
            r"(?!constraint\b|not\s+null\b|default\b|expression\b|identity\b)"
        ),
    ),
    (
        "truncate",
        re.compile(r"^\s*truncate\b|\btruncate\s+(table\s+)?(?!on\b)[a-z_\"]"),
    ),
    (
        "alter column type",
        re.compile(
            rf"\balter\s+(column\s+)?{_IDENT}\s+(set\s+data\s+)?type\b"
        ),
    ),
]
_DELETE_RE = re.compile(r"\bdelete\s+from\b")
_WHERE_RE = re.compile(r"\bwhere\b")


@dataclass(frozen=True)
class Finding:
    rule: str
    line: int
    statement: str


@dataclass(frozen=True)
class Result:
    path: str
    findings: list[Finding]
    approval: str | None

    @property
    def ok(self) -> bool:
        return not self.findings or self.approval is not None


def strip_sql(text: str) -> str:
    """Blank out comments and single/double-quoted text, keep newlines.

    Dollar-quote delimiters are blanked but their content is kept, so
    statements inside DO blocks and function bodies are still seen. The
    content is stripped on its own, so an unbalanced quote inside it
    (a dollar-quoted literal like $$don't$$) cannot swallow later SQL.
    Output has the same length and line structure as the input.
    """
    out: list[str] = []
    i, n = 0, len(text)

    def blank(s: str) -> str:
        return "".join("\n" if c == "\n" else " " for c in s)

    def after_ident(k: int) -> bool:
        return k > 0 and (text[k - 1].isalnum() or text[k - 1] in "_$")

    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j == -1 else j
            out.append(blank(text[i:j]))
            i = j
        elif text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(blank(text[i:j]))
            i = j
        elif c in ("'", '"'):
            # E'...' (escape string): backslash escapes the next char.
            escapes = (
                c == "'" and i > 0 and text[i - 1] in "eE" and not after_ident(i - 1)
            )
            j = i + 1
            while j < n:
                if escapes and text[j] == "\\":
                    j += 2
                    continue
                if text[j] == c:
                    if j + 1 < n and text[j + 1] == c:  # doubled quote
                        j += 2
                        continue
                    j += 1
                    break
                j += 1
            j = min(j, n)
            # Keep identifiers ("..."), blank string literals ('...').
            out.append(text[i:j] if c == '"' else blank(text[i:j]))
            i = j
        elif c == "$":
            m = _DOLLAR_TAG_RE.match(text, i)
            if m and not after_ident(i):
                tag = m.group(0)
                close = text.find(tag, m.end())
                body_end = n if close == -1 else close
                out.append(" " * len(tag))
                out.append(strip_sql(text[m.end():body_end]))
                if close != -1:
                    out.append(" " * len(tag))
                    i = close + len(tag)
                else:
                    i = n
            else:
                out.append(c)
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def split_statements(stripped: str) -> list[tuple[int, str]]:
    """(1-based start line, lowercased statement) for each ;-separated piece."""
    stmts: list[tuple[int, str]] = []
    start = 0
    for idx, ch in enumerate(stripped + ";"):
        if ch != ";":
            continue
        piece = stripped[start:idx]
        if piece.strip():
            lead = len(piece) - len(piece.lstrip())
            line = stripped.count("\n", 0, start + lead) + 1
            stmts.append((line, " ".join(piece.split()).lower()))
        start = idx + 1
    return stmts


def header_approval(text: str) -> str | None:
    """Reason from a '-- destructive-approved:' line in the leading comments."""
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        if not line.startswith("--"):
            return None
        m = APPROVAL_RE.match(line)
        if m:
            return m.group(1)
    return None


def _where_at_same_level(stmt: str, start: int) -> bool:
    """True if WHERE follows `start` at the same parenthesis depth, before
    the group containing `start` closes (so the WHERE belongs to it)."""
    depth = 0
    chars: list[str] = []
    for ch in stmt[start:]:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth < 0:
                break
        chars.append(ch if depth == 0 and ch not in "()" else " ")
    return _WHERE_RE.search("".join(chars)) is not None


def check_text(text: str, path: str = "<sql>") -> Result:
    findings: list[Finding] = []
    for line, stmt in split_statements(strip_sql(text)):
        for name, rx in RULES:
            if rx.search(stmt):
                findings.append(Finding(name, line, stmt[:120]))
        for m in _DELETE_RE.finditer(stmt):
            if not _where_at_same_level(stmt, m.end()):
                findings.append(Finding("delete without where", line, stmt[:120]))
                break
    return Result(path, findings, header_approval(text))


def collect(targets: list[str]) -> list[Path]:
    files: list[Path] = []
    for t in targets:
        p = Path(t)
        if p.is_dir():
            files.extend(sorted(p.glob("*.sql")))
        elif p.is_file():
            files.append(p)
        else:
            raise FileNotFoundError(t)
    return files


def main(argv: list[str]) -> int:
    targets = argv or ["supabase/migrations"]
    try:
        files = collect(targets)
    except FileNotFoundError as e:
        print(f"error: no such file or directory: {e}", file=sys.stderr)
        return 2
    failed = False
    for f in files:
        r = check_text(f.read_text(encoding="utf-8"), str(f))
        if not r.findings:
            continue
        if r.approval is not None:
            print(f"APPROVED {f}: {r.approval}")
            continue
        failed = True
        for fd in r.findings:
            print(f"{f}:{fd.line}: destructive ({fd.rule}): {fd.statement}")
    if failed:
        print(
            "\nDestructive SQL needs an explicit header line before the first "
            "statement:\n    -- destructive-approved: <reason>\n"
            "See supabase/README.md (destructive gate).",
            file=sys.stderr,
        )
        return 1
    print(f"check_destructive_sql: {len(files)} file(s) checked, OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
