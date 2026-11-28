"""Validate the generated vault and return diagnostics safe for the download page."""

from pathlib import Path
import re
import subprocess
import sys

REQUIRED_FIELDS = ("type", "title", "created", "updated", "status", "tags")
EMPTY_VALUES = {"", '""', "''", "null", "~"}
LINT_ERRORS = (
    ("metadata", re.compile(r"ERROR: missing frontmatter: (wiki/.+\.md)")),
    ("wikilink", re.compile(r"ERROR: dead wikilink in (wiki/.+?\.md): (.+)")),
    ("markdown_link", re.compile(r"ERROR: non-wikilink markdown link in (wiki/.+?\.md): .+")),
    ("incoming", re.compile(r"ERROR: zero incoming wiki notes: (wiki/.+)")),
    ("outgoing", re.compile(r"ERROR: zero outgoing wiki notes: (wiki/.+)")),
)


class InvalidVault(ValueError):
    def __init__(self, issues):
        self.issues = issues


def lint_issues(linter, vault):
    process = subprocess.run(
        [sys.executable, "-E", "-s", "-B", str(linter), "--vault", str(vault)],
        capture_output=True, text=True,
    )
    if process.returncode == 0:
        return []

    issues = []
    for line in process.stderr.splitlines():
        for kind, pattern in LINT_ERRORS:
            if match := pattern.fullmatch(line):
                issues.append({"kind": kind, "note": match[1], "detail": match[2][:180] if match.lastindex == 2 else None})
                break
    if process.returncode != 1 or not issues:
        raise RuntimeError("Local SEO Brain lint could not run")
    return issues


def metadata_issues(vault):
    issues = []
    for note in sorted((vault / "wiki").rglob("*.md")):
        if ".raw" in note.relative_to(vault).parts:
            continue
        body = note.read_text(encoding="utf-8")
        if not body.startswith("---\n"):
            continue  # The upstream linter reports missing frontmatter.
        metadata, delimiter, _ = body[4:].partition("\n---\n")
        name = note.relative_to(vault).as_posix()
        if not delimiter:
            issues.append({"kind": "metadata", "note": name})
            continue
        fields = dict(re.findall(r"^([a-z_]+):[ \t]*(.*)$", metadata, flags=re.MULTILINE))
        missing = [field for field in REQUIRED_FIELDS if fields.get(field, "").strip() in EMPTY_VALUES]
        if missing:
            issues.append({"kind": "metadata_fields", "note": name, "detail": ", ".join(missing)})
    return issues


def validate_vault(upstream: Path, vault: Path):
    issues = lint_issues(upstream / "scripts" / "lint_vault.py", vault)
    issues.extend(metadata_issues(vault))
    if issues:
        raise InvalidVault(issues)
