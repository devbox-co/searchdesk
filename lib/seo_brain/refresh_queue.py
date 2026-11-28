"""Project the pinned freshness evaluation for Searchdesk's owner page."""

import json
import re
import sys
from datetime import date
from pathlib import Path
from urllib.parse import urlsplit

from ledger_checks import (
    SOURCE_LEDGER, CLAIM_LEDGER, OVERLAYS, COVERAGE, TEMPLATE, INVALID_DATA,
    reference, diagnostic, ledger_errors, coverage_errors,
)


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def evidence_url(value):
    if any(ord(character) <= 32 or ord(character) == 127 or character == "\\" for character in value):
        return None
    try:
        parts = urlsplit(value)
        if parts.scheme in {"https", "http"} and parts.hostname and parts.username is None:
            return value
    except ValueError:
        pass
    return None


def evidence(source, role, *, sets_deadline=False):
    return {
        "title": source["title"], "url": evidence_url(source["url"]), "role": role,
        "inactive": source["review_state"] != "active", "sets_deadline": sets_deadline,
    }


def claim_reason(row, claim):
    if row["state"] == "needs_input":
        return "One or more evidence sources are no longer active."
    if row["refresh_due"] < claim["refresh_due"]:
        return "An evidence source is due before the claim's own review deadline."
    return "The claim has reached its scheduled review deadline."


def build_queue(result, source_data, claim_data, overlays):
    sources = {source["id"]: source for source in source_data["sources"]}
    claims = {claim["id"]: claim for claim in claim_data["claims"]}
    groups = {"source": [], "claim": [], "overlay": []}
    claim_rows = {row["id"]: row for row in result["records"] if row["kind"] == "claim"}
    for row in sorted(result["actionable"], key=lambda item: (item["refresh_due"], item["id"])):
        kind = row["kind"]
        if kind == "source":
            source = sources[row["id"]]
            groups[kind].append({
                **row, "title": source["title"],
                "reason": "The source has reached its scheduled review deadline.",
                "evidence": [evidence(source, "Source")],
            })
        elif kind == "claim":
            claim = claims[row["id"]]
            references = [
                evidence(
                    sources[source_id], role,
                    sets_deadline=row["refresh_due"] == sources[source_id]["refresh_due"],
                )
                for field, role in (("source_ids", "Supporting evidence"),
                                    ("contradicting_source_ids", "Contradicting evidence"))
                for source_id in claim[field]
            ]
            groups[kind].append({
                **row, "title": claim["statement"],
                "reason": claim_reason(row, claim), "evidence": references,
            })
        elif kind == "overlay":
            path = row["id"]
            note = overlays["notes"][path]
            groups[kind].append({
                **row,
                "note": note_reference(path),
                "claims": [claim_reference(claim_id, claim_rows) for claim_id in note["claim_ids"]],
                "reason": note_reason(row, note),
            })
    return groups


def note_reference(path):
    return reference(f"{TEMPLATE}/{path}", path) or reference(OVERLAYS, "Open overlay registry")


def note_reason(row, note):
    if row["state"] == "needs_input":
        return "At least one claim is deprecated or depends on inactive evidence."
    if row["refresh_due"] < note["refresh_due"]:
        return "A claim or its source evidence is due before the note’s own deadline."
    return "The note has reached its scheduled review deadline."


def claim_reference(claim_id, rows):
    row = rows.get(claim_id, {})
    if row.get("state", "fresh") != "fresh" and re.fullmatch(r"[a-z0-9][a-z0-9.-]*", claim_id):
        return {"title": claim_id, "url": f"#claim-{claim_id}"}
    return reference(CLAIM_LEDGER, claim_id)


def evidence_gaps(result, claim_data, overlays):
    claims = {claim["id"]: claim for claim in claim_data["claims"]}
    rows = {row["id"]: row for row in result["records"] if row["kind"] == "claim"}
    gaps = []
    for path, note in sorted(overlays["notes"].items()):
        missing = [
            claim_id for claim_id in note["claim_ids"]
            if claim_id not in rows or rows[claim_id]["state"] == "needs_input"
            or claims[claim_id]["assessment"] == "unsupported" or not claims[claim_id]["source_ids"]
        ]
        if missing:
            gaps.append({
                "note": note_reference(path),
                "claims": [claim_reference(claim_id, rows) for claim_id in missing],
            })
    return gaps


def main():
    upstream = Path(sys.argv[1])
    sys.path.insert(0, str(upstream / "scripts"))
    from freshness import evaluate

    as_of = date.fromisoformat(sys.argv[2])
    queue = {"as_of": as_of.isoformat(), "coverage_reference": reference(COVERAGE),
             "ledger_errors": [], "coverage_errors": coverage_errors(upstream), "evidence_gaps": []}

    data = {}
    for path in (SOURCE_LEDGER, CLAIM_LEDGER, OVERLAYS):
        try:
            data[path] = read_json(upstream / path)
        except INVALID_DATA as error:
            queue["ledger_errors"].append(diagnostic(error, upstream, path))
    try:
        snapshot = date.fromisoformat(data[SOURCE_LEDGER]["as_of"])
    except INVALID_DATA as error:
        if SOURCE_LEDGER in data:
            queue["ledger_errors"].append(diagnostic(error, upstream, SOURCE_LEDGER))
        snapshot = None
    queue["snapshot_as_of"] = snapshot.isoformat() if snapshot else None

    if snapshot and not queue["ledger_errors"]:
        queue["ledger_errors"] = ledger_errors(upstream, snapshot)
    if len(data) == 3 and snapshot and as_of >= snapshot:
        try:
            result = evaluate(data[SOURCE_LEDGER], data[CLAIM_LEDGER], data[OVERLAYS], as_of)
            groups = build_queue(result, data[SOURCE_LEDGER], data[CLAIM_LEDGER], data[OVERLAYS])
            queue["evidence_gaps"] = evidence_gaps(result, data[CLAIM_LEDGER], data[OVERLAYS])
            queue.update(groups)
        except INVALID_DATA:
            pass
    print(json.dumps(queue))


if __name__ == "__main__":
    main()
