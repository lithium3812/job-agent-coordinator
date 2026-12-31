"""Destructive-DDL gate (tool/check_destructive_sql.py). Stdlib only.

Runs without the tool venv (db-ci uses the runner's python3):
    python3 -m unittest discover -s tool/tests -p 'test_check_destructive_sql.py'
"""
import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parent.parent
REPO = TOOL.parent
if str(TOOL) not in sys.path:
    sys.path.insert(0, str(TOOL))

import check_destructive_sql as cds  # noqa: E402


def rules(sql):
    return [f.rule for f in cds.check_text(sql).findings]


class FlagsDestructive(unittest.TestCase):
    def test_drop_table(self):
        self.assertEqual(rules("drop table public.groups;"), ["drop table"])
        self.assertEqual(rules("DROP TABLE IF EXISTS x CASCADE;"), ["drop table"])

    def test_drop_schema(self):
        self.assertEqual(rules("drop schema legacy cascade;"), ["drop schema"])

    def test_drop_column(self):
        self.assertEqual(
            rules("alter table public.members\n  drop column device_id;"),
            ["drop column"],
        )
        self.assertEqual(
            rules("alter table t add column a int, drop column if exists b;"),
            ["drop column"],
        )

    def test_truncate(self):
        self.assertEqual(rules("truncate public.positions;"), ["truncate"])
        self.assertEqual(rules("TRUNCATE TABLE a, b;"), ["truncate"])

    def test_delete_without_where(self):
        self.assertEqual(rules("delete from public.messages;"), ["delete without where"])

    def test_delete_where_on_next_line_is_fine(self):
        self.assertEqual(
            rules("delete from public.messages\n  where created_at < now();"), []
        )

    def test_alter_column_type(self):
        self.assertEqual(
            rules("alter table t alter column code type bigint;"), ["alter column type"]
        )
        self.assertEqual(
            rules("alter table t alter column code set data type text using code::text;"),
            ["alter column type"],
        )

    def test_unconditional_delete_inside_do_block(self):
        sql = "do $$ begin delete from public.position_history; end $$;"
        self.assertEqual(rules(sql), ["delete without where"])

    def test_tagged_dollar_quote(self):
        sql = "create function f() returns void language sql as $fn$ truncate t $fn$;"
        self.assertEqual(rules(sql), ["truncate"])

    def test_drop_without_column_keyword(self):
        self.assertEqual(rules("alter table t drop col;"), ["drop column"])
        self.assertEqual(rules("ALTER TABLE t DROP IF EXISTS col CASCADE;"), ["drop column"])
        self.assertEqual(rules('alter table t drop "my col";'), ["drop column"])
        self.assertEqual(
            rules("alter table t alter column a drop not null, drop b;"),
            ["drop column"],
        )

    def test_alter_type_without_column_keyword(self):
        self.assertEqual(rules("alter table t alter col type bigint;"), ["alter column type"])
        self.assertEqual(
            rules('alter table t alter "my col" set data type text;'),
            ["alter column type"],
        )

    def test_escape_string_does_not_hide_later_sql(self):
        self.assertEqual(rules("select E'it\\'s'; drop table x;"), ["drop table"])
        self.assertEqual(rules("select e'a\\\\'; drop table x;"), ["drop table"])

    def test_apostrophe_in_dollar_quote_does_not_hide_later_sql(self):
        self.assertEqual(rules("select $$don't$$; drop table x;"), ["drop table"])
        self.assertEqual(
            rules("comment on table t is $c$it's$c$;\ntruncate t;"), ["truncate"]
        )

    def test_delete_in_cte_with_later_where(self):
        sql = ("with d as (delete from members) "
               "select 1 from resorts where id = 'x';")
        self.assertEqual(rules(sql), ["delete without where"])

    def test_delete_in_cte_with_own_where_is_fine(self):
        sql = ("with d as (delete from members where id = 'x' returning id) "
               "select count(*) from d;")
        self.assertEqual(rules(sql), [])

    def test_delete_where_with_subquery_is_fine(self):
        sql = "delete from t where id in (select id from u where u.x);"
        self.assertEqual(rules(sql), [])

    def test_line_number(self):
        sql = "-- header\ncreate table a (id int);\n\ndrop table b;\n"
        (f,) = cds.check_text(sql).findings
        self.assertEqual(f.line, 4)


class IgnoresSafe(unittest.TestCase):
    def test_code_objects(self):
        sql = """
        drop function if exists public.create_group(text, text);
        drop policy if exists p on public.groups;
        drop trigger if exists t on public.groups;
        drop index if exists public.position_history_member_time;
        drop view if exists v;
        alter table t drop constraint c;
        alter table t alter column a set default 1;
        alter table t alter column a drop not null;
        """
        self.assertEqual(rules(sql), [])

    def test_comments_and_strings(self):
        sql = """
        -- drop table groups; truncate everything
        /* delete from members; /* nested */ drop column x; */
        select 'drop table groups; delete from x';
        comment on table t is 'truncate t';
        """
        self.assertEqual(rules(sql), [])

    def test_baseline_function_bodies(self):
        sql = """
        create or replace function public.leave_group(p text) returns jsonb
        language plpgsql as $$
        begin
          delete from public.members where member_token = p;
          return jsonb_build_object('ok', true);
        end;
        $$;
        """
        self.assertEqual(rules(sql), [])

    def test_truncate_privilege_and_trigger_event(self):
        sql = """
        grant truncate on public.groups to service_role;
        revoke truncate on public.groups from anon;
        revoke select, truncate on public.groups from authenticated;
        create trigger t before truncate on public.groups
          for each statement execute function f();
        """
        self.assertEqual(rules(sql), [])

    def test_alter_type_statement_is_not_column_type(self):
        self.assertEqual(rules("alter type public.mood add value 'ok';"), [])

    def test_escape_string_contents_ignored(self):
        self.assertEqual(rules("select E'drop table x; it\\'s';"), [])

    def test_date_trunc_is_not_truncate(self):
        self.assertEqual(rules("select date_trunc('day', now());"), [])

    def test_committed_migrations_pass(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cds.main([str(REPO / "supabase" / "migrations")])
        self.assertEqual(code, 0, out.getvalue())


class Approval(unittest.TestCase):
    def test_header_approves(self):
        sql = (
            "-- 2027: remove legacy column\n"
            "-- destructive-approved: device_id unused since build 40\n"
            "\n"
            "alter table public.members drop column device_id;\n"
        )
        r = cds.check_text(sql)
        self.assertTrue(r.ok)
        self.assertEqual(r.approval, "device_id unused since build 40")

    def test_marker_after_first_statement_does_not_count(self):
        sql = (
            "drop table x;\n"
            "-- destructive-approved: too late\n"
        )
        r = cds.check_text(sql)
        self.assertFalse(r.ok)
        self.assertIsNone(r.approval)

    def test_empty_reason_does_not_count(self):
        sql = "-- destructive-approved:   \ndrop table x;\n"
        self.assertFalse(cds.check_text(sql).ok)

    def test_clean_file_needs_no_header(self):
        self.assertTrue(cds.check_text("create table a (id int);").ok)


class Cli(unittest.TestCase):
    def run_main(self, files):
        with tempfile.TemporaryDirectory() as d:
            for name, body in files.items():
                Path(d, name).write_text(body, encoding="utf-8")
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = cds.main([d])
            return code, out.getvalue(), err.getvalue()

    def test_fails_on_unapproved(self):
        code, out, _ = self.run_main({"20270101000000_x.sql": "truncate t;\n"})
        self.assertEqual(code, 1)
        self.assertIn("20270101000000_x.sql:1: destructive (truncate)", out)

    def test_lists_approved(self):
        code, out, _ = self.run_main({
            "20270101000000_x.sql": "-- destructive-approved: cleanup\ntruncate t;\n",
            "20270102000000_y.sql": "create table y (id int);\n",
        })
        self.assertEqual(code, 0)
        self.assertIn("APPROVED", out)
        self.assertIn("cleanup", out)

    def test_missing_path(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(cds.main(["/nonexistent/dir/x"]), 2)


if __name__ == "__main__":
    unittest.main()
