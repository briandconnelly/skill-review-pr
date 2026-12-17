#!/usr/bin/env python3
"""Replace machine-local path prefixes in lens evidence files with placeholders.

Usage: scrub-evidence-paths.py [--repo PATH]... FILE...

Evidence is committed to a public repository, so the collector rewrites the
repository root to $REPO, the temporary directory to $TMPDIR, and the home
directory to $HOME, longest prefix first (--repo adds another checkout that also
counts as the repository, for evidence collected elsewhere), keeping the path suffix that makes a
record readable. It also rewrites the user in `ls -l` owner columns to $USER, and
any fragment of a macOS per-user temporary root, such as one streamed in pieces, to $TMPDIR.
Files are rewritten in place only when they change.
"""

import argparse
import getpass
import os
import re
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]


def spellings(path):
    """A path as given and resolved, plus macOS's /private alias, longest first."""
    out = set()
    for p in {str(path).rstrip("/"), os.path.realpath(path).rstrip("/")}:
        if not p or p == "/":
            continue
        out.add(p)
        if p.startswith("/private/"):
            out.add(p[len("/private") :])
        elif p.startswith(("/var/", "/tmp/")) or p == "/tmp":
            out.add("/private" + p)
    return sorted(out, key=len, reverse=True)


def replacements(repos):
    pairs = [(s, "$REPO") for r in [REPO, *repos] for s in spellings(r)]
    pairs += [(s, "$TMPDIR") for s in spellings(tempfile.gettempdir())]
    pairs += [(s, "$HOME") for s in spellings(Path.home())]
    return sorted(pairs, key=lambda pair: len(pair[0]), reverse=True)


# macOS per-user temporary roots from other sessions, which tempfile cannot name.
MACOS_TMP = re.compile(r"(?:/private)?/var/folders/[^/\s\"']+/[^/\s\"']+/T(?=/|\b)")
# What remains of a macOS per-user temporary root after MACOS_TMP: a fragment that a runner
# streamed in pieces (a JSON delta such as "/var/folders/4_/s6f"), or a sibling of T such as C.
# Its first two components still identify the machine's user.
MACOS_TMP_FRAGMENT = re.compile(r"(?:/private)?/var/folders/[^/\s\"'\\]*(?:/[^/\s\"'\\]*)?")
# Claude Code's per-session temporary root, whose last component encodes the project path.
CLAUDE_TMP = re.compile(r"(?:/private)?/tmp/claude-\d+/-[\w.-]+")
# The owner column of an `ls -l` row that a runner's command transcript captured: a row starts a
# line (literal, or JSON-escaped as \n) or a JSON string with a file mode and a link count.
LS_OWNER = re.compile(
    r"((?:^|\n|\\n|\")[-bcdlps][-rwxsStT]{9}[@+.]? +\d+ +)"
    + re.escape(getpass.getuser())
    + r"(?= +\S+ +\d)",
    re.MULTILINE,
)


def scrub(text, pairs):
    text = CLAUDE_TMP.sub("$TMPDIR", text)
    for old, new in pairs:
        # Only a whole path component: /Users/ab must not rewrite /Users/abc.
        text = re.sub(re.escape(old) + r"(?=[/\s\"'\\:,)\]}]|$)", lambda _m, n=new: n, text)
    text = LS_OWNER.sub(lambda m: m.group(1) + "$USER", text)
    return MACOS_TMP_FRAGMENT.sub("$TMPDIR", MACOS_TMP.sub("$TMPDIR", text))


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--repo", type=Path, action="append", default=[])
    parser.add_argument("files", type=Path, nargs="+")
    args = parser.parse_args()
    pairs = replacements(args.repo)
    for path in args.files:
        text = path.read_text(encoding="utf-8", errors="surrogateescape")
        new = scrub(text, pairs)
        if new != text:
            path.write_text(new, encoding="utf-8", errors="surrogateescape")
    return 0


if __name__ == "__main__":
    sys.exit(main())
