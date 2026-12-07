#!/usr/bin/env python3
"""plan-sections.py <plan.md> [--since -]

Fingerprints of a plan's parts, so the main session can tell which parts changed
between gate rounds without writing anything: Plan Mode lets the session edit only
the plan file, so a snapshot copy in a temp folder is not an option there.

  plan-sections.py <plan>             one line per part: "<hash>\t<part>"
                                      (keep this output in the conversation)
  plan-sections.py <plan> --since -   reads the earlier output from stdin and prints
                                      the parts changed since then, one per line

A part is a "## " section, and inside it a numbered step ("1. **…"). The text
before the first "## " heading is not a part. A part that disappeared counts as
changed, and so does a new one. Read-only: the script writes no files.
"""
import hashlib
import re
import sys

STEP = re.compile(r"^(\d+)\. \*\*")


def parts(text):
    """Ordered {part name: hash of its lines}."""
    lines, sec, step = {}, "", None
    for line in text.splitlines():
        if line.startswith("## "):
            sec, step = line.rstrip(), None
        else:
            m = STEP.match(line)
            if m and sec:
                step = m.group(1)
        if not sec:
            continue
        name = sec + (f" step {step}" if step else "")
        lines.setdefault(name, []).append(line)
    return {k: hashlib.sha256("\n".join(v).encode("utf-8")).hexdigest()[:12]
            for k, v in lines.items()}


def parse_listing(text):
    out = {}
    for line in text.splitlines():
        if "\t" in line:
            h, name = line.split("\t", 1)
            out[name] = h.strip()
    return out


def main(argv):
    if len(argv) == 2:
        since = None
    elif len(argv) == 4 and argv[2] == "--since" and argv[3] == "-":
        since = parse_listing(sys.stdin.read())
        if not since:
            print("plan-sections: no earlier fingerprints on stdin", file=sys.stderr)
            return 2
    else:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as f:
        now = parts(f.read())
    if since is None:
        for name, h in now.items():
            print(f"{h}\t{name}")
        return 0
    changed = [n for n, h in now.items() if since.get(n) != h]
    changed += [n for n in since if n not in now]
    print("\n".join(changed) if changed else "(no changes)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
