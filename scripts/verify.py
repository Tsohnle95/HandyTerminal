#!/usr/bin/env python3
"""Check repository Markdown routes, routed Lua symbols, shell, and profile plist."""

from pathlib import Path
from urllib.parse import unquote, urlsplit
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "hammerspoon" / "handy_terminal.lua"
SKIP_PARTS = {
    ".git", ".build", "build", "DerivedData", "dist", "target",
    "vendor", "node_modules", ".venv", ".cache", ".agents", ".codex",
}
errors = []
source_text = SOURCE.read_text()

# A fresh HandyKitty process must keep HandyTerminal's centered built-in tab
# bar even when the shared kitty.conf selects a custom renderer.
spawn_match = re.search(r"function M\.spawn\(\)(.*?)\nfunction M\.kill\(\)", source_text, re.S)
tab_options_match = re.search(
    r"for _, o in ipairs\(\{(.*?)\}\) do", spawn_match.group(1), re.S
) if spawn_match else None
if not tab_options_match:
    errors.append("handy_terminal.lua: cannot locate Kitty tab-bar launch options")
else:
    tab_options = tab_options_match.group(1)
    for option in ("tab_bar_edge=top", "tab_bar_align=center", "tab_bar_style=fade", "tab_bar_min_tabs=1"):
        if f'"{option}"' not in tab_options:
            errors.append(f"handy_terminal.lua: Kitty tab-bar options must include {option!r}")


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


markdown_files = [
    path for path in ROOT.rglob("*.md")
    if not any(part in SKIP_PARTS for part in path.relative_to(ROOT).parts)
]
for source_doc in markdown_files:
    content = source_doc.read_text()
    for match in re.finditer(r"(?<!!)\[[^\]]*\]\(([^)]+)\)", content):
        destination = match.group(1).strip()
        if destination.startswith("<") and destination.endswith(">"):
            destination = destination[1:-1]
        parsed = urlsplit(destination)
        if parsed.scheme or parsed.netloc:
            continue
        target = (source_doc.parent / unquote(parsed.path)).resolve() if parsed.path else source_doc
        if not target.exists():
            errors.append(f"{source_doc.relative_to(ROOT)}: missing link target {parsed.path!r}")
            continue
        if parsed.fragment and target.suffix.lower() == ".md":
            target_ids = heading_ids(target.read_text())
            fragment = unquote(parsed.fragment)
            if fragment not in target_ids:
                errors.append(
                    f"{source_doc.relative_to(ROOT)}: missing #{fragment} in "
                    f"{target.relative_to(ROOT)}"
                )


# The root route table is intentionally concise. Check that its non-path code
# identifiers still occur in the single authoritative runtime module.
instructions = (ROOT / "AGENTS.md").read_text()
route_table = instructions.split("## Symptom and change router", 1)[-1].split(
    "## Execution and safety summary", 1
)[0]
for line in route_table.splitlines():
    if not line.startswith("|") or line.startswith("| Symptom") or line.startswith("|---"):
        continue
    cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
    if len(cells) < 3:
        continue
    for identifier in re.findall(r"`([^`]+)`", cells[2]):
        if identifier.endswith((".lua", ".sh", ".md", ".terminal")):
            continue
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_.]*", identifier):
            continue
        if identifier.startswith("M."):
            member = re.escape(identifier[2:])
            defined = re.search(
                r"^\s*function\s+M\." + member + r"\b|^\s*M\." + member + r"\s*=",
                source_text,
                re.M,
            )
        else:
            name = re.escape(identifier)
            defined = re.search(
                r"^\s*(?:local\s+)?function\s+" + name + r"\b|^\s*local\s+" + name + r"\b",
                source_text,
                re.M,
            )
        if not defined:
            errors.append(f"AGENTS.md: routed symbol {identifier!r} is absent from {SOURCE.relative_to(ROOT)}")


def run_check(argv):
    try:
        result = subprocess.run(argv, cwd=ROOT, text=True, capture_output=True, check=False)
    except OSError as error:
        errors.append(f"cannot run {argv[0]}: {error}")
        return
    if result.stdout.strip():
        print(result.stdout.strip())
    if result.stderr.strip():
        print(result.stderr.strip(), file=sys.stderr)
    if result.returncode:
        errors.append(f"command failed ({result.returncode}): {' '.join(argv)}")


run_check(["sh", "-n", "install.sh"])
run_check(["plutil", "-lint", "hammerspoon/HandyTerminal.terminal"])

if errors:
    print("Repository verification failed:", file=sys.stderr)
    for error in errors:
        print(f"- {error}", file=sys.stderr)
    raise SystemExit(1)

print(f"Verified {len(markdown_files)} Markdown files, routed Lua symbols, installer syntax, and Terminal profile.")
