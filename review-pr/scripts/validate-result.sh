#!/usr/bin/env bash
# validate-result.sh < result.md
# Checks the child result against references/review-lens.md and prints one JSON object:
#   {"schema_valid": bool, "schema_errors": [..], "diff_unavailable": bool}
# Invalid reports return exit 0 with validity as data; validator failures may exit nonzero.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
LENS="${REVIEW_PR_LENS:-$HERE/../references/review-lens.md}"
COVERAGE="$(sed -n '/^Lenses checked:/{p;q;}' "$LENS" 2>/dev/null || true)"
if [ -z "$COVERAGE" ]; then
  printf '%s\n' '{"schema_valid":false,"schema_errors":["review lens has no lenses-checked line"],"diff_unavailable":false}'
  exit 0
fi
NO_COVERAGE="$(sed -n '/^Lenses not checked:/{p;q;}' "$LENS" 2>/dev/null || true)"
if [ -z "$NO_COVERAGE" ]; then
  printf '%s\n' '{"schema_valid":false,"schema_errors":["review lens has no lenses-not-checked line"],"diff_unavailable":false}'
  exit 0
fi

awk -v coverage="$COVERAGE" -v no_coverage="$NO_COVERAGE" '
BEGIN {
  want[1]="Summary"; want[2]="Changes"; want[3]="Critical"; want[4]="Important"; want[5]="Suggestions"; want[6]="Not reviewed"
  n=0; cur=""; nerr=0; du=0; seen_text_before=0
}
function err(m) { errs[++nerr]=m }
/^## / {
  name=substr($0,4); n++
  if (n<=6 && name!=want[n]) err("heading " n " is \"" name "\", expected \"" want[n] "\"")
  if (n>6) err("extra heading \"" name "\"")
  cur=name; body[cur]=""; next
}
{
  if (n==0) { if ($0 !~ /^[[:space:]]*$/) seen_text_before=1; next }
  body[cur]=body[cur] $0 "\n"
}
END {
  if (n<6) err("only " n " of 6 headings present")
  if (seen_text_before) err("text before ## Summary")
  # Sentinel: first bullet of Not reviewed, nowhere else. It selects which coverage line ## Summary must carry.
  nr=body["Not reviewed"]; nl=split(nr, lines, "\n"); first=""
  for (i=1;i<=nl;i++) if (lines[i] !~ /^[[:space:]]*$/) { first=lines[i]; break }
  if (first ~ /^- DIFF-UNAVAILABLE: [[:space:]]*[^[:space:]]/) du=1
  # Summary: required observable coverage marker plus non-empty prose.
  if (n>=1 && body["Summary"] ~ /^[[:space:]]*$/) err("Summary is empty")
  sl=split(body["Summary"], summary_lines, "\n"); first_summary=""; checked_count=0; notchecked_count=0; summary_prose=0
  for (i=1;i<=sl;i++) {
    # Trailing blanks are a markdown line break some runners emit, not a different line.
    sub(/[ \t]+$/, "", summary_lines[i])
    if (summary_lines[i]==coverage) checked_count++
    if (summary_lines[i]==no_coverage) notchecked_count++
    if (first_summary=="" && summary_lines[i] !~ /^[[:space:]]*$/) first_summary=summary_lines[i]
    if (summary_lines[i] !~ /^[[:space:]]*$/ && summary_lines[i]!=coverage && summary_lines[i]!=no_coverage) summary_prose=1
  }
  if (du) {
    if (notchecked_count!=1 || first_summary!=no_coverage) err("Summary must begin with the exact lenses-not-checked line")
    if (checked_count) err("Summary carries the lenses-checked line with the diff-unavailable sentinel")
    if (!summary_prose) err("Summary must include prose after the lenses-not-checked line")
  } else {
    if (checked_count!=1 || first_summary!=coverage) err("Summary must begin with the exact lenses-checked line")
    if (notchecked_count) err("Summary carries the lenses-not-checked line without the diff-unavailable sentinel")
    if (!summary_prose) err("Summary must include prose after the lenses-checked line")
  }
  # Findings sections: (none) or finding bullets only
  split("Critical Important Suggestions", fs, " ")
  for (i=1;i<=3;i++) {
    check_section(fs[i], 1)
    if (du && body[fs[i]] !~ /^[[:space:]]*\(none\)[[:space:]]*$/) err(fs[i] ": (none) is required when DIFF-UNAVAILABLE is set")
  }
  # Changes: non-blank prose; (none) is not allowed
  if (n>=2 && "Changes" in body) {
    if (body["Changes"] ~ /^[[:space:]]*$/) err("Changes is empty")
    else if (body["Changes"] ~ /^[[:space:]]*\(none\)[[:space:]]*$/) err("Changes: (none) is not allowed")
  }
  check_section("Not reviewed", 0)
  # A line that opens with the sentinel token, bulleted or not; a mention inside prose is not one.
  SENT="(^|\n)[[:space:]]*(-[[:space:]]+)?DIFF-UNAVAILABLE:([[:space:]]|$)"
  for (k in body) {
    # Only a recognized sentinel, one with a reason, is exempt; a blank-reason one is reported as misplaced.
    if (k=="Not reviewed") { rest=nr; if (du) sub(/^[[:space:]]*- DIFF-UNAVAILABLE: [^\n]*\n?/, "", rest); if (rest ~ SENT) err("sentinel appears more than once or not first in Not reviewed") }
    else if (body[k] ~ SENT) err("sentinel outside Not reviewed: " k)
  }
  print (du ? "true" : "false")
  for (i=1;i<=nerr;i++) print errs[i]
}
# The location ends at the first " — ", unless it is a tagged path ("pct:" plus percent-encoded bytes),
# which ends after its line and optional " [base]"; the remaining fields split on " — ".
# Returns 0 when a tagged location is malformed.
function finding_fields(line, fields,   body, p, rest, n, j, tmp) {
  body=substr(line, 3)
  if (substr(body, 1, 4)=="pct:") {
    if (!match(body, /^pct:([-A-Za-z0-9._~\/]|%[0-9A-F][0-9A-F])+:[1-9][0-9]*( \[base\])?/)) return 0
    fields[1]=substr(body, 1, RLENGTH); rest=substr(body, RLENGTH+1)
    if (substr(rest, 1, length(" — "))!=" — ") return 0
    rest=substr(rest, length(" — ")+1)
  } else {
    p=index(body, " — ")
    if (!p) return 1
    fields[1]=substr(body, 1, p-1); rest=substr(body, p+length(" — "))
  }
  n=split(rest, tmp, " — ")
  for (j=1;j<=n;j++) fields[j+1]=tmp[j]
  return n+1
}
function valid_location(loc,   path) {
  if (loc=="PR body") return 1
  if (substr(loc, 1, 4)=="pct:") {
    path=loc; sub(/:[1-9][0-9]*( \[base\])?$/, "", path)
    # An encoded slash would hide a segment boundary, and NUL cannot occur in a git path.
    return path !~ /%00|%2F/
  }
  if (loc !~ /^.+:[1-9][0-9]*( \[base\])?$/ || loc ~ /[[:cntrl:]]/) return 0
  path=loc; sub(/:[1-9][0-9]*( \[base\])?$/, "", path)
  return path !~ /^ | $/
}
function valid_finding(line,   fields, count, j, impact_idx, last) {
  count=finding_fields(line, fields)
  if (count<5 || !valid_location(fields[1]) || fields[2] !~ /^(correctness|silent-failure|tests|comments)$/) return 0
  for (j=3;j<=count;j++) if (fields[j] ~ /^[[:space:]]*$/) return 0
  # "Fix:" may start only the last field; elsewhere it means a misplaced " — ".
  for (j=4;j<count;j++) if (fields[j] ~ /^Fix:/) return 0
  # A last field starting "Fix:" is the fix and must be exactly "Fix: <non-blank>…";
  # the field before it is the impact.
  last=fields[count]
  if (last ~ /^Fix:/) return (last ~ /^Fix: [^[:space:]]/) && count>=6
  return 1
}
function check_section(name, findings,   b, L, i, m, nonblank, none) {
  if (!(name in body)) return
  b=body[name]; m=split(b, L, "\n"); nonblank=0; none=0
  for (i=1;i<=m;i++) {
    if (L[i] ~ /^[[:space:]]*$/) continue
    nonblank++
    if (L[i]=="(none)") { none++; continue }
    if (L[i] !~ /^- /) { err(name ": line is neither (none) nor a bullet: " substr(L[i],1,40)); continue }
    if (findings && !valid_finding(L[i])) err(name ": bullet is not \"- path:line — lens — title — defect — impact[ — Fix: fix]\" (or \"- PR body — …\", or a \"pct:\" path for one holding \" — \" or a control character): " substr(L[i],1,60))
  }
  if (none && nonblank!=1) err(name ": (none) mixed with other lines")
  if (nonblank==0) err(name ": empty section")
}
' | jq -Rs '
  split("\n") as $lines
  | $lines[1:-1] as $errors
  | {schema_valid: ($errors | length == 0), schema_errors: $errors,
     diff_unavailable: ($lines[0] == "true")}
'
