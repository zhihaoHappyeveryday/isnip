#!/usr/bin/env python3
"""Measure iSnip source size against a fixed Git snapshot (macOS)."""

import argparse
import io
import json
import os
import pathlib
import platform
import re
import subprocess
import tokenize


ROOT = pathlib.Path(__file__).resolve().parents[1]
BASELINE = "ba740d6"
DIRECTORIES = ("Sources", "Tests", "scripts")
GROUPS = ("Sources", "Sources/AirSnipApp", "Sources/AirSnipCore", "Tests", "scripts")
SWIFT_STRING = re.compile(r'(#+)?("""|")')


def git(*arguments):
    return subprocess.check_output(["git", *arguments], cwd=ROOT)


def swift_sloc(lines):
    block_depth = 0
    multiline_end = None
    count = 0
    for line in lines:
        index = 0
        has_code = False
        while index < len(line):
            if multiline_end:
                has_code |= bool(line[index:].strip())
                end = line.find(multiline_end, index)
                if end < 0:
                    break
                index = end + len(multiline_end)
                multiline_end = None
            elif line.startswith("/*", index):
                block_depth += 1
                index += 2
            elif block_depth:
                if line.startswith("*/", index):
                    block_depth -= 1
                    index += 2
                else:
                    index += 1
            elif line.startswith("//", index):
                break
            elif opening := SWIFT_STRING.match(line, index):
                has_code = True
                hashes, quotes = opening.groups()
                hashes = hashes or ""
                closing = quotes + hashes
                index = opening.end()
                if quotes == '"""':
                    multiline_end = closing
                    continue
                while index < len(line):
                    if line.startswith(closing, index):
                        index += len(closing)
                        break
                    if line.startswith("\\" + hashes, index):
                        index += len(hashes) + 1
                    index += 1
            else:
                has_code |= not line[index].isspace()
                index += 1
        count += has_code
    return count


def count_file(path, source):
    # Match the initial audit: string literals are code; only blank and comment-only lines are excluded.
    lines = source.splitlines()
    if path.endswith(".swift"):
        sloc = swift_sloc(lines)
    elif path.endswith(".sh"):
        sloc = sum(bool(line.strip()) and not line.lstrip().startswith("#") for line in lines)
    elif path.endswith(".py"):
        comments = {
            token.start[0] for token in tokenize.generate_tokens(io.StringIO(source).readline)
            if token.type == tokenize.COMMENT and not token.line[:token.start[1]].strip()
        }
        sloc = sum(bool(line.strip()) and number not in comments for number, line in enumerate(lines, 1))
    else:
        raise ValueError(f"No SLOC rule for {path}")
    return {"lines": len(lines), "sloc": sloc}


def snapshot(ref=None):
    if ref is None:
        paths = git("ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *DIRECTORIES)
    else:
        paths = git("ls-tree", "-rz", "--name-only", ref, "--", *DIRECTORIES)
    files = {}
    for path in sorted(set(paths.decode().split("\0")) - {""}):
        if "/__pycache__/" in path or not path.endswith((".swift", ".sh", ".py")):
            continue
        if ref is not None:
            files[path] = count_file(path, git("show", f"{ref}:{path}").decode())
        elif (ROOT / path).is_file():
            files[path] = count_file(path, (ROOT / path).read_bytes().decode())
    totals = {}
    for group in GROUPS:
        rows = [row for path, row in files.items() if path.startswith(group + "/")]
        totals[group] = {"files": len(rows), "lines": sum(row["lines"] for row in rows),
                         "sloc": sum(row["sloc"] for row in rows)}
    return {"totals": totals, "files": files}


def host_snapshot():
    def sysctl(key):
        return subprocess.check_output(["/usr/sbin/sysctl", "-n", key], text=True).strip()

    version = subprocess.check_output(["/usr/bin/sw_vers"], text=True)
    return {
        "sw_vers": dict(line.split(":", 1) for line in version.replace("\t", "").splitlines()),
        "arch": platform.machine(),
        "cpu": sysctl("machdep.cpu.brand_string"),
        "physical_cores": int(sysctl("hw.physicalcpu")),
        "logical_cores": int(sysctl("hw.logicalcpu")),
        "memory_bytes": int(sysctl("hw.memsize")),
        "page_bytes": os.sysconf("SC_PAGE_SIZE"),
    }


def print_markdown(report):
    host = report["host"]
    os_version = host["sw_vers"]
    print(f'# Baseline: `{report["branch"] or "detached HEAD"}` @ `{report["head"]}`\n')
    print(f'{os_version["ProductName"]} {os_version["ProductVersion"]} ({os_version["BuildVersion"]}); '
          f'{host["cpu"]} ({host["arch"]}, {host["physical_cores"]} physical / {host["logical_cores"]} logical cores); '
          f'{host["memory_bytes"]:,} B RAM; {host["page_bytes"]:,} B pages.\n')
    print(f'Sources SLOC target: **≤ {report["sources_target_sloc"]:,}** '
          f'(fixed baseline `{report["baseline_commit"][:7]}`: {report["baseline"]["totals"]["Sources"]["sloc"]:,} SLOC).\n')
    print('| Directory | Files | Physical lines | SLOC | Baseline SLOC | Δ SLOC |')
    print('| --- | ---: | ---: | ---: | ---: | ---: |')
    for name, row in report["current"]["totals"].items():
        baseline = report["baseline"]["totals"][name]["sloc"]
        print(f'| `{name}/` | {row["files"]:,} | {row["lines"]:,} | {row["sloc"]:,} | '
              f'{baseline:,} | {row["sloc"] - baseline:+,} |')
    print('\n| Source file | Physical lines | SLOC |')
    print('| --- | ---: | ---: |')
    for name, row in report["current"]["files"].items():
        if name.startswith("Sources/"):
            print(f'| `{name}` | {row["lines"]:,} | {row["sloc"]:,} |')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="output JSON instead of Markdown")
    parser.add_argument("--baseline-ref", default=BASELINE, help=f"Git baseline (default: {BASELINE})")
    args = parser.parse_args()
    baseline_commit = git("rev-parse", "--verify", f"{args.baseline_ref}^{{commit}}").decode().strip()
    baseline = snapshot(baseline_commit)
    report = {
        "head": git("rev-parse", "--short", "HEAD").decode().strip(),
        "branch": git("branch", "--show-current").decode().strip(),
        "host": host_snapshot(),
        "baseline_commit": baseline_commit,
        "sources_target_sloc": baseline["totals"]["Sources"]["sloc"] // 2 - 1,
        "baseline": baseline,
        "current": snapshot(),
    }
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print_markdown(report)


if __name__ == "__main__":
    main()
