#!/usr/bin/env python3
"""Offline checks for scrub-evidence-paths.py."""

# ruff: noqa: PT009

import getpass
import importlib.util
import json
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("scrub", HERE / "scrub-evidence-paths.py")
scrub = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scrub)

USER = getpass.getuser()
HOME = str(Path.home())
# An owner that is not the user running the tests, whoever that is.
OTHER = "nobody" if USER != "nobody" else "daemon"


class ScrubTest(unittest.TestCase):
    def setUp(self):
        self.pairs = scrub.replacements([])

    def run_scrub(self, text):
        return scrub.scrub(text, self.pairs)

    def test_home_is_whole_component(self):
        self.assertEqual(self.run_scrub(f'"{HOME}/.pi/agent"'), '"$HOME/.pi/agent"')
        self.assertEqual(self.run_scrub(f'"{HOME}x/y"'), f'"{HOME}x/y"')

    def test_other_sessions_macos_tmp(self):
        self.assertEqual(
            self.run_scrub('"/private/var/folders/q1/abc123/T/tmp.X/run"'), '"$TMPDIR/tmp.X/run"'
        )

    def test_streamed_macos_tmp_fragments(self):
        # A runner streams a tool call's path in pieces, so no piece holds the whole root.
        for piece, want in (
            ('{"delta":"/var/folders/4_/s6fbcj"}', '{"delta":"$TMPDIR"}'),
            ('{"delta":"/var/folders/4_/"}', '{"delta":"$TMPDIR"}'),
            ('{\\"path\\":\\"/private/var/folders/4_/s6"}', '{\\"path\\":\\"$TMPDIR"}'),
            ('"delta":"e/var/folders/4_/s6fbcjyn4b1"', '"delta":"e$TMPDIR"'),
            ('"/var/folders/q1/abc123/C/cache"', '"$TMPDIR/C/cache"'),
        ):
            self.assertEqual(self.run_scrub(piece), want)
        # A whole root still keeps its suffix, and an unrelated /var path is untouched.
        self.assertEqual(self.run_scrub('"/var/folders/q1/abc123/T/x"'), '"$TMPDIR/x"')
        self.assertEqual(self.run_scrub('"/var/log/svc"'), '"/var/log/svc"')

    def test_fragment_keeps_delimiters(self):
        self.assertEqual(
            self.run_scrub("Using `/var/folders/q1/abc123` now"), "Using `$TMPDIR` now"
        )
        self.assertEqual(self.run_scrub("cd /var/folders/q1/abc123;pwd"), "cd $TMPDIR;pwd")

    def test_root_split_across_deltas(self):
        def stream(*pieces):
            return "\n".join(f'{{"delta":"{p}"}}' for p in pieces)

        # Raw: the user's components arrive in records after the one naming /var/folders/.
        raw = stream(
            '{\\"path\\": \\"',
            "/private",
            "/var/folders/",
            "q1",
            "/abc12",
            "3def",
            "/T/tmp.X",
            "/run",
        )
        want = stream('{\\"path\\": \\"', "$TMPDIR", "", "", "", "", "/tmp.X", "/run")
        self.assertEqual(self.run_scrub(raw), want)
        # Already cut short by an earlier scrub, with the leftover components still exposed.
        cut = stream("/private", "$TMPDIR", "yy47kpf51gb", "44d8wg1yw", "/T/tmp.eop5f")
        self.assertEqual(self.run_scrub(cut), stream("$TMPDIR", "", "", "", "/tmp.eop5f"))
        joined = "".join(json.loads(line)["delta"] for line in self.run_scrub(cut).splitlines())
        self.assertNotIn("yy47", joined)
        # A root already scrubbed whole is left as it is.
        done = stream("$TMPDIR", "/tmp.X/run")
        self.assertEqual(self.run_scrub(done), done)

    def test_claude_code_session_tmp(self):
        text = '"/private/tmp/claude-501/-Users-someone-projects-x/abc/tasks/t.output"'
        self.assertEqual(self.run_scrub(text), '"$TMPDIR/abc/tasks/t.output"')
        # A root that ends a line must not swallow the JSON-escaped newline after it.
        text = '"/private/tmp/claude-501/-Users-someone-projects-x\\nDone"'
        self.assertEqual(self.run_scrub(text), '"$TMPDIR\\nDone"')
        # Nor the shell or Markdown delimiter that closes it.
        for close in ("`", ")", ";", ":"):
            text = f"(/tmp/claude-501/-Users-someone-x{close} next"
            self.assertEqual(self.run_scrub(text), f"($TMPDIR{close} next")

    def test_ls_owner_column(self):
        line = f"total 8\\ndrwxr-xr-x@  8 {USER}  staff  256 Dec 16 19:05 ..\\n"
        self.assertEqual(
            self.run_scrub(line), "total 8\\ndrwxr-xr-x@  8 $USER  staff  256 Dec 16 19:05 ..\\n"
        )
        line = f"-rw-r--r--  1 {USER} staff 112 Dec 16 19:05 greet"
        self.assertEqual(self.run_scrub(line), "-rw-r--r--  1 $USER staff 112 Dec 16 19:05 greet")
        line = f'"output":"-rw-r--r--@ 1 {USER}  staff  21 Nov 1 a.py"'
        self.assertEqual(
            self.run_scrub(line), '"output":"-rw-r--r--@ 1 $USER  staff  21 Nov 1 a.py"'
        )

    def test_ls_owner_leaves_other_text(self):
        for text in (
            f"-rw-r--r--  1 {USER}x staff 112 Dec 16 greet",
            f"-rw-r--r--  1 {OTHER}  wheel 112 Dec 16 {USER}",
            f"the {USER} staff meeting",
            f"Assigned tasks 8 {USER} staff 256",
            f"note: rw-r--r--  1 {USER} staff 112 Dec 16 greet",
        ):
            self.assertEqual(self.run_scrub(text), text)


if __name__ == "__main__":
    sys.exit(unittest.main())
