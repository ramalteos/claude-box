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


if __name__ == "__main__":
    unittest.main(verbosity=2)
