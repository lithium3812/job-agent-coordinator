"""Deploy-workflow helper (tool/db_deploy_plan.py). Stdlib only.

Runs without the tool venv (the deploy workflow uses the runner's python3):
    python3 -m unittest discover -s tool/tests -p 'test_db_deploy_plan.py'
"""
import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parent.parent
if str(TOOL) not in sys.path:
    sys.path.insert(0, str(TOOL))

import db_deploy_plan as ddp  # noqa: E402

BASE = "20261212000000"
REVOKE = "20261212120000"

LIST_BOTH_APPLIED = f"""\
Connecting to remote database...


   LOCAL          │ REMOTE         │ TIME (UTC)
  ────────────────┼────────────────┼─────────────────────
   {BASE} │ {BASE} │ 2026-12-12 00:00:00
   {REVOKE} │ {REVOKE} │ 2026-12-12 12:00:00

A new version of Supabase CLI is available: v3.7.0
"""

LIST_BASELINE_ONLY = f"""\
   LOCAL          │ REMOTE         │ TIME (UTC)
  ────────────────┼────────────────┼─────────────────────
   {BASE} │ {BASE} │ 2026-12-12 00:00:00
   {REVOKE} │                │ 2026-12-12 12:00:00
"""

LIST_EMPTY_REMOTE = f"""\
   LOCAL          │ REMOTE         │ TIME (UTC)
  ────────────────┼────────────────┼─────────────────────
   {BASE} │                │ 2026-12-12 00:00:00
   {REVOKE} │                │ 2026-12-12 12:00:00
"""

LIST_STRAY = f"""\
   LOCAL          │ REMOTE         │ TIME (UTC)
  ────────────────┼────────────────┼─────────────────────
                  │ 20251201093000 │ 2025-12-01 09:30:00
   {BASE} │ {BASE} │ 2026-12-12 00:00:00
"""

LIST_MARKDOWN = f"""\
| LOCAL | REMOTE | TIME (UTC) |
|-------|--------|------------|
| {BASE} | {BASE} | 2026-12-12 00:00:00 |
| {REVOKE} | | 2026-12-12 12:00:00 |
"""

# Verbatim non-TTY `supabase migration list` output captured from
# db-deploy run 49089545410 (repair-baseline): backticked cells, "` `" empty.
LIST_BACKTICKS = f"""\
Target: custom Postgres (aws-1-ap-northeast-1.pooler.supabase.com:5432)

   Local            | Remote           | Time (UTC)
  ------------------|------------------|-----------------------
   `{BASE}` | `{BASE}` | `2026-12-12 00:00:00`
   `{REVOKE}` | ` `              | `2026-12-12 12:00:00`
"""

LIST_BACKTICKS_STRAY = f"""\
   Local            | Remote           | Time (UTC)
  ------------------|------------------|-----------------------
   ` `              | `20251201093000` | `2025-12-01 09:30:00`
   ` `              | `2026`           | `2026-01-01 00:00:00`
   `{BASE}` | `{BASE}` | `2026-12-12 00:00:00`
"""

DESTRUCTIVE = """\
-- destructive-approved: drop the unused legacy table
drop table public.old_stuff;
"""
UNAPPROVED = "drop table public.old_stuff;\n"
SAFE = "revoke execute on function public.f() from anon;\n"


class Repo:
    """Temp migrations dir + saved list output."""

    def __init__(self, files, list_text):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.dir = root / "migrations"
        self.dir.mkdir()
        for name, body in files.items():
            (self.dir / name).write_text(body, encoding="utf-8")
        self.list = root / "list.txt"
        self.list.write_text(list_text, encoding="utf-8")

    def run(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = ddp.main([a.format(list=self.list, dir=self.dir) for a in args])
        return code, out.getvalue(), err.getvalue()

    def close(self):
        self._tmp.cleanup()


def files(**extra):
    base = {
        f"{BASE}_baseline.sql": "create table if not exists t (id int);\n",
        f"{REVOKE}_revoke_internal_helpers.sql": SAFE,
    }
    base.update(extra)
    return base


class ParseRemote(unittest.TestCase):
    def test_both_applied(self):
        self.assertEqual(ddp.parse_remote(LIST_BOTH_APPLIED), [BASE, REVOKE])

    def test_remote_column_only(self):
        self.assertEqual(ddp.parse_remote(LIST_BASELINE_ONLY), [BASE])

    def test_empty_remote(self):
        self.assertEqual(ddp.parse_remote(LIST_EMPTY_REMOTE), [])

    def test_remote_only_row(self):
        self.assertEqual(ddp.parse_remote(LIST_STRAY), ["20251201093000", BASE])

    def test_ascii_pipes(self):
        self.assertEqual(ddp.parse_remote(LIST_MARKDOWN), [BASE])

    def test_missing_header_is_an_error(self):
        with self.assertRaises(ddp.ParseError):
            ddp.parse_remote(f"{BASE} │ {BASE} │ x\n")
        with self.assertRaises(ddp.ParseError):
            ddp.parse_remote("")

    def test_any_digit_cell_is_a_remote_version(self):
        # The CLI accepts `<any digits>_name.sql`, so remote history can hold
        # non-14-digit versions; they must surface (as stray), not vanish.
        text = (
            "LOCAL │ REMOTE │ TIME\n"
            "x │ 2026121200000 │ short\n"
            "x │ 202612120000000 │ long\n"
            "x │ REMOTE │ repeated header\n"
            "x │ 2026-12-12 │ not digits\n"
            f"x │ {BASE} │ ok\n"
        )
        self.assertEqual(
            ddp.parse_remote(text), ["2026121200000", "202612120000000", BASE]
        )

    def test_ansi_wrapped_table(self):
        e = "\x1b"
        text = (
            f"{e}[1m   LOCAL          │ REMOTE         │ TIME (UTC){e}[0m\n"
            "  ────────────────┼────────────────┼─────────────────────\n"
            f"   {e}[32m{BASE}{e}[0m │ {e}[32m{BASE}{e}[0m │ 2026-12-12 00:00:00\n"
            f"   {e}[33m{REVOKE}{e}[0m │                │ 2026-12-12 12:00:00\n"
            f"{e}]8;;https://example.invalid{e}\\link{e}]8;;{e}\\\n"
        )
        self.assertEqual(ddp.parse_remote(text), [BASE])

    def test_backticked_real_cli_output(self):
        self.assertEqual(ddp.parse_remote(LIST_BACKTICKS), [BASE])

    def test_backticked_stray_rows(self):
        self.assertEqual(
            ddp.parse_remote(LIST_BACKTICKS_STRAY), ["20251201093000", "2026", BASE]
        )

    def test_backticked_without_header_is_an_error(self):
        with self.assertRaises(ddp.ParseError):
            ddp.parse_remote(f"   `{BASE}` | `{BASE}` | `2026-12-12 00:00:00`\n")


class Commands(unittest.TestCase):
    def repo(self, files_, list_text):
        r = Repo(files_, list_text)
        self.addCleanup(r.close)
        return r

    def test_has(self):
        r = self.repo(files(), LIST_BASELINE_ONLY)
        self.assertEqual(r.run("has", "{list}", BASE)[0], 0)
        r = self.repo(files(), LIST_EMPTY_REMOTE)
        self.assertEqual(r.run("has", "{list}", BASE)[0], 1)

    def test_unparseable_exits_2(self):
        r = self.repo(files(), "Error: connection refused\n")
        for cmd in (("remote", "{list}"), ("has", "{list}", BASE),
                    ("pending", "{list}", "{dir}"), ("gate", "{list}", "{dir}"),
                    ("verify", "{list}", "{dir}")):
            self.assertEqual(r.run(*cmd)[0], 2, cmd)

    def test_pending_and_stray(self):
        r = self.repo(files(), LIST_STRAY)
        self.assertEqual(r.run("pending", "{list}", "{dir}")[1].split(), [REVOKE])
        self.assertEqual(r.run("stray", "{list}", "{dir}")[1].split(), ["20251201093000"])

    def test_non_sql_files_ignored(self):
        r = self.repo(files(**{".gitkeep": "", "README.md": "x"}), LIST_BOTH_APPLIED)
        code, out, _ = r.run("pending", "{list}", "{dir}")
        self.assertEqual((code, out.split()), (0, []))

    def test_misnamed_sql_file_fails_closed(self):
        # The CLI would push `2026_bad.sql` (any digit length); the gate
        # must not silently skip it.
        for name in ("2026_bad.sql", "202701010000000_long.sql",
                     "20270101000000_.sql", "notes.sql"):
            r = self.repo(files(**{name: DESTRUCTIVE}), LIST_BOTH_APPLIED)
            for cmd in (("pending", "{list}", "{dir}"), ("stray", "{list}", "{dir}"),
                        ("gate", "{list}", "{dir}"), ("verify", "{list}", "{dir}")):
                code, out, err = r.run(*cmd)
                self.assertEqual(code, 2, (name, cmd))
                self.assertEqual(out, "", (name, cmd))
                self.assertIn(name, err, (name, cmd))

    def test_duplicate_version_fails_closed(self):
        d = "20270101000000"
        r = self.repo(
            files(**{f"{d}_a_safe.sql": SAFE, f"{d}_b_drop.sql": DESTRUCTIVE}),
            LIST_BOTH_APPLIED,
        )
        code, out, err = r.run("gate", "{list}", "{dir}")
        self.assertEqual((code, out), (2, ""))
        self.assertIn(f"{d}_a_safe.sql", err)
        self.assertIn(f"{d}_b_drop.sql", err)
        self.assertIn("duplicate", err)

    def test_non_14_digit_remote_reported_as_stray(self):
        text = LIST_BOTH_APPLIED.replace(
            "  ────────────────┼────────────────┼─────────────────────\n",
            "  ────────────────┼────────────────┼─────────────────────\n"
            "                  │ 2026         │ 2026-01-01 00:00:00\n",
        )
        r = self.repo(files(), text)
        self.assertEqual(r.run("stray", "{list}", "{dir}")[1].split(), ["2026"])
        self.assertEqual(r.run("pending", "{list}", "{dir}")[1].split(), [])
        self.assertEqual(r.run("has", "{list}", BASE)[0], 0)
        self.assertEqual(r.run("verify", "{list}", "{dir}")[0], 0)

    def test_backticked_real_cli_output(self):
        r = self.repo(files(), LIST_BACKTICKS)
        self.assertEqual(r.run("has", "{list}", BASE)[0], 0)
        self.assertEqual(r.run("has", "{list}", REVOKE)[0], 1)
        self.assertEqual(r.run("remote", "{list}")[1].split(), [BASE])
        self.assertEqual(r.run("pending", "{list}", "{dir}")[1].split(), [REVOKE])
        self.assertEqual(r.run("stray", "{list}", "{dir}")[1].split(), [])
        r = self.repo(files(), LIST_BACKTICKS_STRAY)
        self.assertEqual(
            r.run("stray", "{list}", "{dir}")[1].split(), ["20251201093000", "2026"]
        )

    def test_verify(self):
        r = self.repo(files(), LIST_BOTH_APPLIED)
        self.assertEqual(r.run("verify", "{list}", "{dir}")[0], 0)
        r = self.repo(files(), LIST_BASELINE_ONLY)
        code, _, err = r.run("verify", "{list}", "{dir}")
        self.assertEqual(code, 1)
        self.assertIn(REVOKE, err)


class Gate(unittest.TestCase):
    D1 = "20270101000000"
    D2 = "20270102000000"

    def repo(self, files_, list_text):
        r = Repo(files_, list_text)
        self.addCleanup(r.close)
        return r

    def test_nothing_destructive_pending(self):
        r = self.repo(files(), LIST_BASELINE_ONLY)
        code, out, _ = r.run("gate", "{list}", "{dir}")
        self.assertEqual((code, out.strip()), (0, "destructive="))

    def test_applied_destructive_does_not_block(self):
        list_text = LIST_BOTH_APPLIED.replace(
            f"   {REVOKE} │ {REVOKE} │ 2026-12-12 12:00:00",
            f"   {REVOKE} │ {REVOKE} │ 2026-12-12 12:00:00\n"
            f"   {self.D1} │ {self.D1} │ 2027-01-01 00:00:00",
        )
        r = self.repo(files(**{f"{self.D1}_drop.sql": DESTRUCTIVE}), list_text)
        code, out, _ = r.run("gate", "{list}", "{dir}")
        self.assertEqual((code, out.strip()), (0, "destructive="))

    def test_unconfirmed_destructive_blocks(self):
        r = self.repo(files(**{f"{self.D1}_drop.sql": DESTRUCTIVE}), LIST_BOTH_APPLIED)
        code, out, err = r.run("gate", "{list}", "{dir}")
        self.assertEqual(code, 1)
        self.assertEqual(out, "")
        self.assertIn(f"confirm_destructive={self.D1}", err)

    def test_wrong_confirm_blocks(self):
        r = self.repo(files(**{f"{self.D1}_drop.sql": DESTRUCTIVE}), LIST_BOTH_APPLIED)
        self.assertEqual(r.run("gate", "{list}", "{dir}", "--confirm", REVOKE)[0], 1)

    def test_confirmed_destructive_passes(self):
        r = self.repo(files(**{f"{self.D1}_drop.sql": DESTRUCTIVE}), LIST_BOTH_APPLIED)
        code, out, _ = r.run("gate", "{list}", "{dir}", "--confirm", self.D1)
        self.assertEqual((code, out.strip()), (0, f"destructive={self.D1}"))

    def test_two_destructive_pending_blocks_even_if_one_confirmed(self):
        r = self.repo(
            files(**{f"{self.D1}_a.sql": DESTRUCTIVE, f"{self.D2}_b.sql": DESTRUCTIVE}),
            LIST_BOTH_APPLIED,
        )
        code, _, err = r.run("gate", "{list}", "{dir}", "--confirm", self.D1)
        self.assertEqual(code, 1)
        self.assertIn("one at a time", err)

    def test_unapproved_destructive_pending_blocks(self):
        r = self.repo(files(**{f"{self.D1}_drop.sql": UNAPPROVED}), LIST_BOTH_APPLIED)
        code, _, err = r.run("gate", "{list}", "{dir}", "--confirm", self.D1)
        self.assertEqual(code, 1)
        self.assertIn("without a destructive-approved header", err)

    def test_mixed_batch_safe_plus_approved_destructive(self):
        r = self.repo(
            files(**{f"{self.D1}_safe.sql": SAFE, f"{self.D2}_drop.sql": DESTRUCTIVE}),
            LIST_BOTH_APPLIED,
        )
        code, out, err = r.run("gate", "{list}", "{dir}")
        self.assertEqual((code, out), (1, ""))
        self.assertIn(f"confirm_destructive={self.D2}", err)
        code, out, _ = r.run("gate", "{list}", "{dir}", "--confirm", self.D2)
        self.assertEqual((code, out.strip()), (0, f"destructive={self.D2}"))

    def test_approved_plus_unapproved_pending_blocks(self):
        r = self.repo(
            files(**{f"{self.D1}_ok.sql": DESTRUCTIVE, f"{self.D2}_bad.sql": UNAPPROVED}),
            LIST_BOTH_APPLIED,
        )
        for confirm in ((), ("--confirm", self.D1), ("--confirm", self.D2)):
            code, out, err = r.run("gate", "{list}", "{dir}", *confirm)
            self.assertEqual((code, out), (1, ""), confirm)
            self.assertIn("without a destructive-approved header", err)

    def test_header_without_findings_still_needs_confirm(self):
        body = "-- destructive-approved: data backfill\nupdate t set id = 1 where true;\n"
        r = self.repo(files(**{f"{self.D1}_x.sql": body}), LIST_BOTH_APPLIED)
        self.assertEqual(r.run("gate", "{list}", "{dir}")[0], 1)

    def test_confirm_must_be_a_version(self):
        r = self.repo(files(), LIST_BOTH_APPLIED)
        self.assertEqual(r.run("gate", "{list}", "{dir}", "--confirm", "yes")[0], 2)

    def test_stray_confirm_is_ignored_with_note(self):
        r = self.repo(files(), LIST_BOTH_APPLIED)
        code, out, err = r.run("gate", "{list}", "{dir}", "--confirm", self.D1)
        self.assertEqual((code, out.strip()), (0, "destructive="))
        self.assertIn("ignoring", err)


if __name__ == "__main__":
    unittest.main()
