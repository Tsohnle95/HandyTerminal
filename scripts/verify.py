#!/usr/bin/env python3
"""Static gate for the native HandyTerminal repository.

Checks local Markdown links/anchors in the current docs, shell syntax for the
build/install scripts, plist syntax for the archived Terminal profile, and that
the app sources exist. It does not compile or run the app.
"""

from pathlib import Path
from urllib.parse import unquote, urlsplit
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parent.parent
SKIP_PARTS = {".git", "target", "legacy", "node_modules", ".venv", ".cache"}
REQUIRED = [
    "app/Cargo.toml",
    "app/src/main.rs",
    "app/src/panel.rs",
    "app/src/gesture.rs",
    "app/src/term.rs",
    "app/src/view.rs",
    "app/src/hotkey.rs",
    "app/scripts/bundle.sh",
    "docs/app.md",
]
errors = []


def slug(text):
    text = re.sub(r"<[^>]*>", "", text)
    text = re.sub(r"`([^`]*)`", r"\1", text).lower()
    text = "".join(char for char in text if char.isalnum() or char in " -_")
    return re.sub(r"\s+", "-", text.strip())


def heading_ids(text):
    counts = {}
    result = set()
    for match in re.finditer(r"^#{1,6}\s+(.+?)\s*#*\s*$", text, re.M):
        base = slug(match.group(1))
        count = counts.get(base, 0)
        counts[base] = count + 1
        result.add(base if count == 0 else f"{base}-{count}")
    return result


# Required files.
for relative in REQUIRED:
    if not (ROOT / relative).is_file():
        errors.append(f"missing required file: {relative}")

# Markdown links and anchors in current docs (legacy is an archive).
markdown_files = [
    path
    for path in ROOT.rglob("*.md")
    if not any(part in SKIP_PARTS for part in path.relative_to(ROOT).parts)
]
for source_doc in markdown_files:
    content = source_doc.read_text()
    for match in re.finditer(r"(?<!!)\[[^\]]*\]\(([^)]+)\)", content):
        destination = match.group(1).strip()
        if destination.startswith(("http://", "https://", "mailto:", "#")):
            continue
        path_part, _, anchor = destination.partition("#")
        target = (source_doc.parent / unquote(path_part)).resolve()
        if not target.exists():
            errors.append(f"{source_doc.relative_to(ROOT)}: broken link {destination!r}")
            continue
        if anchor and target.suffix == ".md":
            ids = heading_ids(target.read_text())
            if slug(anchor) not in ids:
                errors.append(
                    f"{source_doc.relative_to(ROOT)}: missing anchor #{anchor} in {target.name}"
                )

# Shell syntax.
for script in ["app/scripts/bundle.sh", "legacy/install.sh"]:
    path = ROOT / script
    if path.is_file():
        result = subprocess.run(
            ["sh", "-n", str(path)], capture_output=True, text=True, check=False
        )
        if result.returncode != 0:
            errors.append(f"{script}: shell syntax error: {result.stderr.strip()}")

# Terminal profile plist (archived, still validated).
profile = ROOT / "legacy/hammerspoon/HandyTerminal.terminal"
if profile.is_file():
    result = subprocess.run(
        ["plutil", "-lint", str(profile)], capture_output=True, text=True, check=False
    )
    if result.returncode != 0:
        errors.append(f"HandyTerminal.terminal: plist error: {result.stdout.strip()}")

if errors:
    for error in errors:
        print(f"FAIL {error}", file=sys.stderr)
    sys.exit(1)

print(
    f"Verified {len(markdown_files)} Markdown files, shell syntax, "
    f"Terminal profile, and required app sources."
)
