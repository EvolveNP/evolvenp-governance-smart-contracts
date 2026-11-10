#!/usr/bin/env python3
"""Require complete Foundry line, statement, branch, and function coverage for src/."""

import re
import sys
from pathlib import Path


def main() -> int:
    report_path = Path(sys.argv[1] if len(sys.argv) > 1 else ".coverage/summary.txt")
    report = re.sub(r"\x1b\[[0-9;]*m", "", report_path.read_text())
    source_files = 0
    failures = []
    metrics = ("lines", "statements", "branches", "functions")
    for row in report.splitlines():
        columns = row.split("|")
        if len(columns) < 3 or not columns[1].strip().startswith("src/"):
            continue
        source_files += 1
        source_path = columns[1].strip()
        counts = re.findall(r"\((\d+)/(\d+)\)", row)
        if len(counts) != len(metrics):
            failures.append(f"{source_path}: incomplete coverage metrics")
            continue
        for metric, (covered, total) in zip(metrics, counts):
            if int(covered) != int(total):
                failures.append(f"{source_path}: {metric} {covered}/{total}, expected 100%")
    if source_files == 0:
        failures.append("No production source files found in coverage summary")
    if failures:
        print("Coverage check failed:\n" + "\n".join(failures), file=sys.stderr)
        return 1
    print(f"100% lines, statements, branches, and functions across {source_files} production source files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
