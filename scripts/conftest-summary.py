#!/usr/bin/env python3
"""Turn a Conftest JUnit report into a Markdown table grouped by rule.

`conftest test -o junit` emits one `<testcase>` per input document; failing
cases carry the rule message in the testcase `name` and the `<failure>` body.
The message is what classifies a finding, because conftest does not name the
Rego rule in the JUnit output.

Output goes to stdout, optionally to `$GITHUB_STEP_SUMMARY`, and optionally to a
file used as a sticky pull-request comment.
"""

from __future__ import annotations

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET

MARKER = "<!-- conftest-advisory -->"

# Order matters only for the table. A message can match more than one pattern
# only if the rules overlap, which they do not.
RULES = [
    ("images", re.compile(r"unpinned image")),
    ("privilege", re.compile(r"is privileged|runs as uid 0|allows privilege escalation")),
    ("netpol", re.compile(r"no NetworkPolicy")),
    ("secret", re.compile(r"populated (?:data|stringData) block")),
    ("httproute", re.compile(r"sectionName websecure|backendRef must state")),
]
PATH_RE = re.compile(r"(manifests/\S+?\.yaml)")


def classify(text: str) -> str:
    for name, pattern in RULES:
        if pattern.search(text):
            return name
    return "other"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("junit")
    parser.add_argument("--markdown", help="write the comment body here")
    parser.add_argument("--github-summary", action="store_true")
    args = parser.parse_args()

    root = ET.parse(args.junit).getroot()
    failures = []
    for case in root.iter("testcase"):
        failure = case.find("failure")
        if failure is None:
            continue
        failures.append(case.get("name", "") + " " + (failure.text or ""))

    counts: dict[str, int] = {}
    examples: dict[str, list[str]] = {}
    for text in failures:
        rule = classify(text)
        counts[rule] = counts.get(rule, 0) + 1
        match = PATH_RE.search(text)
        path = match.group(1) if match else "(unknown)"
        bucket = examples.setdefault(rule, [])
        if path not in bucket and len(bucket) < 3:
            bucket.append(path)

    lines = [MARKER, "## Conftest advisory", ""]
    if not failures:
        lines.append("No findings in the rendered tree.")
    else:
        lines += [
            f"**{len(failures)} finding(s)** in `manifests/dist/`. "
            "Advisory — not a merge gate.",
            "",
            "| Rule | Findings | Example paths |",
            "|---|---|---|",
        ]
        for rule, _ in RULES:
            if rule not in counts:
                continue
            joined = "<br>".join(f"`{p}`" for p in examples[rule])
            lines.append(f"| `{rule}` | {counts[rule]} | {joined} |")
        if counts.get("other"):
            joined = "<br>".join(f"`{p}`" for p in examples["other"])
            lines.append(f"| `other` | {counts['other']} | {joined} |")
        lines += [
            "",
            "Triage: fix it, adopt a component, or record an exemption. "
            "Promotion to a blocking check needs two clean weeks.",
        ]

    markdown = "\n".join(lines) + "\n"
    if args.markdown:
        with open(args.markdown, "w", encoding="utf-8") as fh:
            fh.write(markdown)
    if args.github_summary and os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as fh:
            fh.write(markdown)
    sys.stdout.write(markdown)
    return 0


if __name__ == "__main__":
    sys.exit(main())
