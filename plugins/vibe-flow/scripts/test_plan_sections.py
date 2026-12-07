#!/usr/bin/env python3
"""Cases for plan-sections.py: fingerprints of plan parts and the list of parts
changed between gate rounds."""
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "plan-sections.py")

PLAN = """# Title
Repository: ~/dev/x

## Context
Why we do it.

## Steps
1. **Migration** add a column
   detail
2. **API** new route

## 🚦 Plan gate
| Codex | — | 0 |
"""


class PlanSectionsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.plan = os.path.join(self.tmp.name, "plan.md")
        self.write(PLAN)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, text):
        with open(self.plan, "w", encoding="utf-8") as f:
            f.write(text)

    def run_script(self, *args, stdin=None):
        env = dict(os.environ, PYTHONIOENCODING="utf-8")
        p = subprocess.run([sys.executable, SCRIPT, self.plan] + list(args), env=env,
                           input=stdin, capture_output=True, text=True)
        return p.returncode, p.stdout, p.stderr

    def changed_after(self, new_text):
        rc, before, _ = self.run_script()
        self.assertEqual(rc, 0)
        self.write(new_text)
        rc, out, err = self.run_script("--since", "-", stdin=before)
        self.assertEqual(rc, 0, err)
        return out.strip().splitlines()

    def test_listing_has_sections_and_steps_not_the_header(self):
        rc, out, _ = self.run_script()
        self.assertEqual(rc, 0)
        names = [line.split("\t", 1)[1] for line in out.strip().splitlines()]
        self.assertEqual(names, ["## Context", "## Steps", "## Steps step 1",
                                 "## Steps step 2", "## 🚦 Plan gate"])

    def test_no_changes(self):
        self.assertEqual(self.changed_after(PLAN), ["(no changes)"])

    def test_edit_inside_a_step(self):
        self.assertEqual(self.changed_after(PLAN.replace("   detail", "   detail, now indexed")),
                         ["## Steps step 1"])

    def test_header_edit_is_not_a_part(self):
        self.assertEqual(self.changed_after(PLAN.replace("# Title", "# New title")),
                         ["(no changes)"])

    def test_new_and_removed_parts(self):
        text = PLAN.replace("## Context\nWhy we do it.\n\n", "") + "\n## 🧾 Review decisions\nC1\n"
        out = self.changed_after(text)
        self.assertIn("## 🧾 Review decisions", out)
        self.assertIn("## Context", out)
        self.assertIn("## 🚦 Plan gate", out)  # the appended text ends up after its last line

    def test_since_without_input_fails(self):
        rc, _, err = self.run_script("--since", "-", stdin="")
        self.assertEqual(rc, 2)
        self.assertIn("no earlier fingerprints", err)

    def test_writes_no_files(self):
        before = sorted(os.listdir(self.tmp.name))
        self.changed_after(PLAN + "\nmore\n")
        self.assertEqual(sorted(os.listdir(self.tmp.name)), before)


if __name__ == "__main__":
    unittest.main()
