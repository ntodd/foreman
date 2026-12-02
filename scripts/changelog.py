"""Print one release's entry from CHANGELOG.md, for its GitHub release notes.

Usage: changelog.py VERSION [CHANGELOG]

Fails when the changelog has no entry for VERSION, an empty one, or more
than one, so a release can't go out without saying what changed.
"""

import re
import sys
from pathlib import Path

HEADING = re.compile(r"^## \[?(\d+\.\d+\.\d+)\]?(?:\s|$)")


def versions(text):
    return [m.group(1) for m in map(HEADING.match, text.splitlines()) if m]


def section(text, version):
    found = []
    current = None
    for line in text.splitlines():
        if line.startswith("## "):
            match = HEADING.match(line)
            current = [] if match and match.group(1) == version else None
            if current is not None:
                found.append(current)
        elif current is not None:
            current.append(line)
    if not found:
        raise ValueError(f"CHANGELOG.md has no entry for {version}")
    if len(found) > 1:
        raise ValueError(f"CHANGELOG.md has {len(found)} entries for {version}")
    body = "\n".join(found[0]).strip()
    if not body:
        raise ValueError(f"CHANGELOG.md's entry for {version} is empty")
    return body + "\n"


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__.strip().splitlines()[2])
    path = Path(sys.argv[2]) if len(sys.argv) == 3 else Path(__file__).parent.parent / "CHANGELOG.md"
    try:
        sys.stdout.write(section(path.read_text(), sys.argv[1]))
    except (ValueError, OSError) as error:
        sys.exit(str(error))
