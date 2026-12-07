"""Cases for harness/okf.py, the one OKF v0.3 frontmatter reader and writer. Run by okf.test.sh."""

import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
OKF = os.path.join(HERE, "..", "harness", "okf.py")
sys.path.insert(0, os.path.join(HERE, "..", "harness"))

import okf  # noqa: E402


def doc(front: str, body: str = "# Context\nx\n") -> str:
    return "---\n" + front.strip("\n") + "\n---\n" + body


class Fixture:
    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="okf-cases.")

    def write(self, rel: str, text: str) -> str:
        path = os.path.join(self.dir, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as fh:
            fh.write(text)
        return path


def text_of(path: str) -> str:
    with open(path) as fh:
        return fh.read()


def cli(*args):
    return subprocess.run([sys.executable, OKF, *args], capture_output=True, text=True)


class ReadCases(unittest.TestCase):
    def test_scalar_forms(self):
        d = okf.parse(doc("a: plain value\nb: 'single'\nc: \"double\"\nd: \"a: b\"\ne: 'it''s'"))
        self.assertEqual(d.fields["a"], "plain value")
        self.assertEqual(d.fields["b"], "single")
        self.assertEqual(d.fields["c"], "double")
        self.assertEqual(d.fields["d"], "a: b")
        self.assertEqual(d.fields["e"], "it's")
        self.assertEqual(d.findings, [])

    def test_flow_list_multiline(self):
        d = okf.parse(doc('pr: [ "u1",\n  \'u2\' ]\nnext: x'))
        self.assertEqual(d.fields["pr"], ["u1", "u2"])
        self.assertEqual(d.fields["next"], "x")

    def test_block_list(self):
        d = okf.parse(doc("pr:\n  - u1\n  - 'u2'\nqa: approved"))
        self.assertEqual(d.fields["pr"], ["u1", "u2"])
        self.assertEqual(d.fields["qa"], "approved")
        d2 = okf.parse(doc("pr:\n- u1\n- u2"))
        self.assertEqual(d2.fields["pr"], ["u1", "u2"])

    def test_flow_map(self):
        d = okf.parse(doc(
            'generated: { by: lead-dev/opus, at: "2026-12-05T10:00:00Z" }\n'
            'verified:\n  - { by: "human:ram", at: "2026-12-06T09:00:00Z" }'))
        self.assertEqual(d.fields["generated"], {"by": "lead-dev/opus", "at": "2026-12-05T10:00:00Z"})
        self.assertEqual(d.fields["verified"], [{"by": "human:ram", "at": "2026-12-06T09:00:00Z"}])

    def test_nested_block_mapping_one_level(self):
        d = okf.parse(doc("name: x\nmetadata:\n  type: finding\n  repo: r"))
        self.assertEqual(d.fields["metadata"], {"type": "finding", "repo": "r"})
        self.assertEqual(d.findings, [])

    def test_answered_question_with_triple_dash(self):
        d = okf.parse(doc('open_questions:\n  - "Q1: why? --- because"\ntitle: T', body="body\n---\nmore\n"))
        self.assertEqual(d.fields["open_questions"], ["Q1: why? --- because"])
        self.assertEqual(d.fields["title"], "T")
        self.assertEqual(d.body, "body\n---\nmore\n")

    def test_out_of_subset_is_a_finding_not_empty(self):
        d = okf.parse(doc("type: Task\ntitle: a: b"), path="t.md")
        self.assertEqual(d.fields["title"], "a: b")
        self.assertEqual([(f.line, f.key) for f in d.findings], [(3, "title")])
        fx = Fixture()
        p = fx.write("t.md", doc("type: Task\ntitle: a: b"))
        r = cli("get", p, "title")
        self.assertEqual((r.returncode, r.stdout), (0, "a: b\n"))
        self.assertIn("t.md:3", r.stderr)

    def test_comments_are_ignored(self):
        d = okf.parse(doc("# a comment\ntype: Task  # trailing\nqa: 'x # not a comment'"))
        self.assertEqual(d.fields["type"], "Task")
        self.assertEqual(d.fields["qa"], "x # not a comment")


class WriteCases(unittest.TestCase):
    def test_set_key_preserves_other_lines(self):
        fx = Fixture()
        before = doc("type: Task\nx-workflow: ready\npr:\n  - u1\ntitle: \"keep: me\"", body="body\n")
        p = fx.write("t.md", before)
        okf.set_key(p, "x-workflow", "in-review")
        after = text_of(p)
        self.assertEqual(after, before.replace("x-workflow: ready", "x-workflow: in-review"))
        okf.set_key(p, "risk", "low")
        self.assertTrue(text_of(p).endswith('title: "keep: me"\nrisk: low\n---\nbody\n'))

    def test_set_key_replaces_a_multiline_value(self):
        fx = Fixture()
        p = fx.write("t.md", doc("pr:\n  - u1\n  - u2\nqa: x"))
        okf.set_key(p, "pr", ["u3"])
        self.assertEqual(okf.read(p).fields["pr"], ["u3"])
        self.assertEqual(okf.read(p).fields["qa"], "x")

    def test_set_key_quotes_what_needs_it(self):
        fx = Fixture()
        p = fx.write("t.md", doc("type: Task"))
        okf.set_key(p, "okf_version", "0.3")
        okf.set_key(p, "note", "a: b")
        okf.set_key(p, "generated", {"by": "lead-dev/opus", "at": "2026-12-05T10:00:00Z"})
        d = okf.read(p)
        self.assertEqual((d.fields["okf_version"], d.fields["note"]), ("0.3", "a: b"))
        self.assertEqual(d.fields["generated"]["at"], "2026-12-05T10:00:00Z")
        self.assertIn('okf_version: "0.3"', text_of(p))
        self.assertEqual(d.findings, [])

    def test_fix_quotes_unambiguous(self):
        fx = Fixture()
        p = fx.write("t.md", doc("type: Task\ntitle: a: b\ndesc: `code` first"))
        left = okf.fix(p)
        self.assertEqual(left, [])
        text = text_of(p)
        self.assertIn('title: "a: b"', text)
        self.assertIn('desc: "`code` first"', text)
        self.assertEqual(okf.read(p).findings, [])


class RenderFrontmatterCases(unittest.TestCase):
    def test_render_frontmatter_round_trips(self):
        fields = {
            "type": "Task",
            "title": 'He said "go": now #3085\nnext',
            "number": "3085",
            "empty": [],
            "items": ["a: b", 'q"uote', "plain"],
            "generated": {"by": "process:claude-graph", "at": "2026-12-05T10:00:00Z"},
        }
        text = okf.render_frontmatter(fields)
        self.assertTrue(text.startswith("---\ntype: Task\n"))
        self.assertTrue(text.endswith("---\n"))
        self.assertEqual(okf.parse(text + "body\n").fields, fields)


class LogCases(unittest.TestCase):
    def test_log_entry_lands_under_todays_heading_newest_first(self):
        fx = Fixture()
        p = fx.write("log.md", "# Activity log\n\nNewest first.\n\n## 2026-12-01\n\n* old\n")
        okf.add_log_entry(p, "**Update**: new", "2026-12-05")
        okf.add_log_entry(p, "**Update**: newer", "2026-12-05")
        text = text_of(p)
        self.assertLess(text.index("## 2026-12-05"), text.index("## 2026-12-01"))
        self.assertLess(text.index("newer"), text.index("* **Update**: new\n"))
        self.assertEqual(text.count("## 2026-12-05"), 1)
        self.assertFalse(text.startswith("---"))


class LifecycleCases(unittest.TestCase):
    def test_derive_status(self):
        table = [
            ("Task", "draft", "draft"), ("Task", "ready", "draft"), ("Task", "in-progress", "draft"),
            ("Task", "in-review", "draft"), ("Task", "blocked", "draft"), ("Task", "done", "stable"),
            ("Task", "cancelled", "deprecated"),
            ("Project", "active", "stable"), ("Project", "paused", "stable"), ("Project", "done", "stable"),
            ("Objective", "active", "stable"), ("Objective", "met", "stable"),
            ("Objective", "abandoned", "deprecated"),
            ("Service", "stub", "draft"), ("Service", "documented", "stable"),
            ("Finding", "current", "stable"), ("Finding", "superseded", "deprecated"),
        ]
        for doc_type, workflow, want in table:
            self.assertEqual(okf.derive_status(doc_type, workflow), want, (doc_type, workflow))


class CheckCases(unittest.TestCase):
    def test_check_skips_excluded_and_reports_bad_yaml(self):
        fx = Fixture()
        fx.write("index.md", doc('okf_version: "0.3"', body="# Panel\n"))
        fx.write("_wt/repo/README.md", doc("title: a: b"))
        fx.write(".harness/x.md", doc("title: a: b"))
        fx.write("projects/p/tasks/t1.md", doc("type: Task\ntitle: a: b"))
        fx.write("projects/p/index.md", "# P\n")
        found = okf.check(fx.dir)
        paths = sorted({os.path.relpath(f.path, fx.dir) for f in found})
        self.assertEqual(paths, ["projects/p/tasks/t1.md"])
        self.assertEqual(found[0].line, 3)

    def test_check_flags_frontmatter_in_a_subdirectory_index_and_in_log(self):
        fx = Fixture()
        fx.write("projects/p/index.md", doc("type: X"))
        fx.write("log.md", doc("title: log"))
        paths = sorted(os.path.relpath(f.path, fx.dir) for f in okf.check(fx.dir))
        self.assertEqual(paths, ["log.md", "projects/p/index.md"])

    def test_check_warns_on_a_status_that_is_not_lifecycle(self):
        fx = Fixture()
        fx.write("knowledge/d.md", doc("type: Decision\nstatus: accepted"))
        found = okf.check(fx.dir)
        self.assertEqual([f.key for f in found], ["status"])
        self.assertTrue(found[0].message.startswith("warning:"))


class QuoteCases(unittest.TestCase):
    def test_an_apostrophe_inside_a_plain_flow_item_is_text(self):
        d = okf.parse(doc("tags: [Login doesn't break, works]\nqa: approved\nx-workflow: ready"))
        self.assertEqual(d.fields["tags"], ["Login doesn't break", "works"])
        self.assertEqual((d.fields["qa"], d.fields["x-workflow"]), ("approved", "ready"))
        self.assertEqual(d.findings, [])

    def test_set_key_on_a_list_with_an_apostrophe_keeps_later_keys(self):
        fx = Fixture()
        p = fx.write("t.md", doc("tags: [don't-merge]\nqa: approved\nx-workflow: ready"))
        okf.set_key(p, "tags", ["a"])
        d = okf.read(p)
        self.assertEqual((d.fields["tags"], d.fields["qa"], d.fields["x-workflow"]), (["a"], "approved", "ready"))

    def test_escapes_inside_quoted_scalars(self):
        d = okf.parse(doc('a: "x \\" # y"\nb: \'it\'\'s # z\'\nc: [ "p \\" q", r ]'))
        self.assertEqual((d.fields["a"], d.fields["b"]), ('x " # y', "it's # z"))
        self.assertEqual(d.fields["c"], ['p " q', "r"])
        self.assertEqual(d.findings, [])


class HashCases(unittest.TestCase):
    def test_a_hash_reference_in_a_plain_value_is_kept_and_flagged(self):
        d = okf.parse(doc("evidence: see PR #3085 for the fix\nnote: plain  # a real comment"), path="m.md")
        self.assertEqual(d.fields["evidence"], "see PR #3085 for the fix")
        self.assertEqual(d.fields["note"], "plain")
        self.assertEqual([f.key for f in d.findings], ["evidence"])

    def test_fix_quotes_the_whole_value_and_keeps_a_real_comment(self):
        fx = Fixture()
        p = fx.write("m.md", doc("evidence: note: see PR #3085 for the fix\ntier: repo   # required\n"
                                 "title: a: b  # keep me"))
        self.assertEqual(okf.fix(p), [])
        text = text_of(p)
        self.assertIn('evidence: "note: see PR #3085 for the fix"\n', text)
        self.assertIn("tier: repo   # required\n", text)
        self.assertIn('title: "a: b"  # keep me\n', text)
        self.assertEqual(okf.get(p, "evidence"), "note: see PR #3085 for the fix")

    def test_a_commented_item_in_a_multiline_flow_list_keeps_the_rest(self):
        d = okf.parse(doc('pr: [ "a",  # first\n  "b" ]\nqa: x'))
        self.assertEqual((d.fields["pr"], d.fields["qa"]), (["a", "b"], "x"))


class BlockScalarCases(unittest.TestCase):
    def test_block_scalars_read(self):
        d = okf.parse(doc("blocked_reason: |\n  line one\n  line two\nnext: x\nfolded: >-\n  a\n  b"))
        self.assertEqual(d.fields["blocked_reason"], "line one\nline two\n")
        self.assertEqual((d.fields["next"], d.fields["folded"]), ("x", "a b"))
        self.assertEqual(d.findings, [])

    def test_fix_leaves_block_scalars_alone(self):
        fx = Fixture()
        text = doc("blocked_reason: |\n  a: b\nitems:\n  - |\n    x")
        p = fx.write("t.md", text)
        okf.fix(p)
        self.assertEqual(text_of(p), text)


class TempFileCases(unittest.TestCase):
    def test_a_write_does_not_depend_on_a_fixed_temp_name(self):
        fx = Fixture()
        p = fx.write("t.md", doc("type: Task\nx-workflow: draft"))
        os.chmod(p, 0o640)
        os.mkdir(p + ".okf-tmp")
        okf.set_key(p, "x-workflow", "ready")
        self.assertEqual(okf.get(p, "x-workflow"), "ready")
        self.assertEqual(os.stat(p).st_mode & 0o777, 0o640)
        self.assertEqual([n for n in os.listdir(fx.dir) if n not in ("t.md", "t.md.okf-tmp")], [])

    def test_dump_writes_a_cache_file(self):
        fx = Fixture()
        p = fx.write("t.md", doc("type: Task\nx-workflow: ready"))
        cache = os.path.join(fx.dir, "cache")
        r = cli("dump", p, cache)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("S\tx-workflow\tready", text_of(cache))
        self.assertLessEqual(os.stat(cache).st_mtime, os.stat(p).st_mtime + 5)


class NormaliseCases(unittest.TestCase):
    def norm(self, front: str):
        fx = Fixture()
        p = fx.write("t.md", doc(front))
        moved, left = okf.normalise(p)
        d = okf.read(p)
        return moved, left, d.fields.get("x-workflow"), d.fields.get("status")

    def test_a_board_value_in_status_moves_even_when_x_workflow_exists(self):
        moved, _, workflow, status = self.norm("type: Task\nx-workflow: in-progress\nstatus: in-review")
        self.assertEqual((moved, workflow, status), ("in-review", "in-review", "draft"))
        self.assertEqual(self.norm("type: Task\nx-workflow: draft\nstatus: cancelled")[2:], ("cancelled", "deprecated"))
        self.assertEqual(self.norm("type: Task\nx-workflow: in-progress\nstatus: blocked")[2:], ("blocked", "draft"))
        self.assertEqual(self.norm("type: Project\nx-workflow: active\nstatus: done")[2:], ("done", "stable"))

    def test_draft_in_status_is_lifecycle_once_the_board_has_a_column(self):
        moved, _, workflow, status = self.norm("type: Task\nx-workflow: in-progress\nstatus: draft")
        self.assertEqual((moved, workflow, status), (None, "in-progress", "draft"))

    def test_an_unknown_status_on_a_board_document_is_kept_and_reported(self):
        moved, left, workflow, status = self.norm("type: Task\nx-workflow: ready\nstatus: wip")
        self.assertEqual((moved, workflow, status), (None, "ready", "wip"))
        self.assertEqual([f.key for f in left], ["status"])


class MigrateCases(unittest.TestCase):
    def test_an_unknown_knowledge_status_is_kept(self):
        fx = Fixture()
        fx.write("index.md", doc('okf_version: "0.3"\ntitle: P\ndescription: D', body="# P\n"))
        p = fx.write("knowledge/d.md", doc("type: Decision\nstatus: accepted"))
        okf.migrate(fx.dir, False, "2026-12-05")
        self.assertEqual(okf.get(p, "status"), "accepted")

    def test_a_root_index_without_frontmatter_is_migrated(self):
        fx = Fixture()
        p = fx.write("index.md", "# My panel\n\nnotes\n")
        changed = okf.migrate(fx.dir, False, "2026-12-05")
        self.assertIn("index.md", [rel for rel, _ in changed])
        self.assertEqual(okf.get(p, "okf_version"), "0.3")
        self.assertTrue(text_of(p).endswith("# My panel\n\nnotes\n"))

    def test_an_old_shape_knowledge_doc_is_lifted(self):
        fx = Fixture()
        fx.write("index.md", doc('okf_version: "0.3"\ntitle: P\ndescription: D', body="# P\n"))
        p = fx.write("knowledge/findings/f.md", doc(
            "name: f\ndescription: d\nmetadata:\n  type: Finding\n  repo: r\n  timestamp: 2026-08-21T12:00:00Z"))
        okf.migrate(fx.dir, False, "2026-12-05")
        d = okf.read(p)
        self.assertEqual((d.fields.get("type"), d.fields.get("repo"), d.fields.get("name"), d.fields.get("description")),
                         ("Finding", "r", "f", "d"))
        self.assertEqual(d.fields.get("generated"), {"by": okf.MIGRATED_BY, "at": "2026-08-21T12:00:00Z"})
        self.assertNotIn("metadata", d.fields)
        self.assertEqual([f for f in okf.check(fx.dir) if f.path == p], [])

    def test_a_memory_note_gets_a_type(self):
        fx = Fixture()
        fx.write("index.md", doc('okf_version: "0.3"\ntitle: P\ndescription: D', body="# P\n"))
        p = fx.write("memory/repos/r/m.md", doc("tier: repo\nrepo: r\nevidence: x", body="Rule.\n"))
        okf.migrate(fx.dir, False, "2026-12-05")
        self.assertTrue(text_of(p).startswith("---\ntype: Learning\ntier: repo\nrepo: r\nevidence: x\n---\n"))
        self.assertEqual(okf.migrate(fx.dir, True, "2026-12-05"), [])

    def test_a_missing_root_index_is_created(self):
        fx = Fixture()
        fx.write("projects/p/tasks/t.md", doc("type: Task\nstatus: ready"))
        self.assertIn("index.md", [rel for rel, _ in okf.migrate(fx.dir, True, "2026-12-05")])
        self.assertFalse(os.path.exists(os.path.join(fx.dir, "index.md")))
        okf.migrate(fx.dir, False, "2026-12-05")
        self.assertEqual(okf.get(os.path.join(fx.dir, "index.md"), "okf_version"), "0.3")


if __name__ == "__main__":
    unittest.main(verbosity=2)
