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
# What remains of a macOS per-user temporary root after MACOS_TMP, such as a sibling of T (C) or a
# root cut short. Its first two components identify the machine's user; only their identifier
# characters are matched, so a closing backtick or shell punctuation after them is kept.
MACOS_TMP_FRAGMENT = re.compile(r"(?:/private)?/var/folders/[\w+-]*(?:/[\w+-]*)?")
# A runner that streams a tool call sends its path in JSON deltas, so a root's identifying
# components can sit in records after the one that names /var/folders/. Matched on the deltas
# joined in order: a raw root, or one an earlier scrub cut short, followed by its leftover
# components and its /T.
DELTA = re.compile(r'"delta":"((?:[^"\\]|\\.)*)"')
STREAMED_TMP = re.compile(
    r"(?:/private)?/var/folders/[\w+-]*(?:/[\w+-]*)?(?:/T(?=/|\b))?"
    # $TMPDIR followed by a slash is already whole; only leftovers fused to it, or a second
    # component that still leads to /T, belong to the root.
    r"|(?:/private)?\$TMPDIR[\w+-]*(?:/[\w+-]+(?=/T(?:/|\b)))?(?:/T(?=/|\b))?"
)


def scrub_streamed(text):
    """Redact temporary roots that span consecutive "delta" strings, in every piece they cover."""
    spans = [m.span(1) for m in DELTA.finditer(text)]
    joined = "".join(text[a:b] for a, b in spans)
    starts, at = [], 0
    for a, b in spans:
        starts.append(at)
        at += b - a
    edits = {}
    for m in STREAMED_TMP.finditer(joined):
        if m.group() == "$TMPDIR":
            continue
        first = True
        for (a, b), base in zip(spans, starts, strict=True):
            lo, hi = max(m.start(), base), min(m.end(), base + b - a)
            if lo < hi:
                edits.setdefault((a, b), []).append(
                    (lo - base, hi - base, "$TMPDIR" if first else "")
                )
                first = False
    for (a, b), cuts in sorted(edits.items(), reverse=True):
        body = text[a:b]
        for lo, hi, new in sorted(cuts, reverse=True):
            body = body[:lo] + new + body[hi:]
        text = text[:a] + body + text[b:]
    return text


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
    text = scrub_streamed(text)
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
