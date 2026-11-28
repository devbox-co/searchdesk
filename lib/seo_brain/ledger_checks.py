"""Run the pinned ledger and coverage checks without changing packaged evidence."""

import re
from pathlib import Path
from urllib.parse import quote

REVISION = Path(__file__).with_name("upstream-revision").read_text(encoding="utf-8").strip()
REPOSITORY = f"https://github.com/AI-Marketing-Hub/local-seo-brain/blob/{REVISION}"
SOURCE_LEDGER = "references/source-ledger.json"
CLAIM_LEDGER = "references/claim-ledger.json"
OVERLAYS = "data/knowledge-overlays.json"
COVERAGE = "references/claim-coverage-matrix.md"
TEMPLATE = "assets/template-brain"
INVALID_DATA = (ValueError, KeyError, TypeError, OSError, AttributeError)
INVALID_COVERAGE = INVALID_DATA + (SystemExit,)


def reference(path, label=None):
    file = Path(path)
    if file.is_absolute() or ".." in file.parts or not file.parts:
        return None
    return {"title": label or path, "url": f"{REPOSITORY}/{quote(file.as_posix())}"}


def finding(message, path, label=None):
    return {"message": message, "reference": reference(path, label)}


def error_location(message):
    overlay = re.match(r"(wiki/[^:]+\.md):", message)
    canon = re.match(r"([^/:]+\.md):", message)
    if overlay:
        return f"{TEMPLATE}/{overlay[1]}"
    if canon:
        return f"references/canon/{canon[1]}"
    if "overlay" in message:
        return OVERLAYS
    if "freshness policy" in message:
        return "references/freshness-policy.json"
    if "historical seed" in message:
        return "references/historical-seed-outline.json"
    if message.startswith(("source ", "stale active sources")):
        return SOURCE_LEDGER
    return CLAIM_LEDGER


def diagnostic(error, upstream, default):
    if isinstance(error, OSError):
        file = Path(error.filename) if error.filename else None
        if file and file.is_relative_to(upstream):
            path = file.relative_to(upstream).as_posix()
            return finding(f"Could not read {path}.", path)
        return finding("A packaged evidence file could not be read.", default)
    message = str(error).removeprefix("ERROR: ").replace(f"{upstream}/", "")
    return finding(" ".join(message.split())[:400], default)


def ledger_errors(upstream, snapshot):
    import evidence_contract as evidence

    vault = upstream / TEMPLATE
    try:
        source_data, claim_data, _, _ = evidence.validate_all(snapshot, vault=vault)
    except INVALID_DATA as error:
        location = error_location(str(error))
        if isinstance(error, evidence.ContractError) and str(error).startswith("missing "):
            location = str(error).removeprefix("missing ")
        return [diagnostic(error, upstream, location)]

    errors = []
    try:
        for path, expected in evidence.expected_outputs(source_data, claim_data, vault, snapshot).items():
            if not path.is_file() or path.read_text(encoding="utf-8") != expected:
                relative = path.relative_to(upstream).as_posix()
                errors.append(finding("This generated evidence file differs from the canonical ledgers.", relative))
    except INVALID_DATA as error:
        errors.append(diagnostic(error, upstream, CLAIM_LEDGER))
    return errors


def coverage_errors(upstream):
    import coverage_matrix as coverage

    try:
        expected = coverage.matrix_text()
        if not coverage.OUTPUT.is_file() or coverage.OUTPUT.read_text(encoding="utf-8") != expected:
            return [finding("The pinned coverage matrix differs from its ledger and behaviour inputs.", COVERAGE)]
    except INVALID_COVERAGE as error:
        return [diagnostic(error, upstream, COVERAGE)]
    return []
