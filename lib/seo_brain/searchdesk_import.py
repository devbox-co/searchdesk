"""Project a private Searchdesk export into evidence-linked Local SEO Brain notes."""

from datetime import date, datetime, timezone
import hashlib
import html
import json
from pathlib import Path
import re
import tempfile
from urllib.parse import urlsplit

from runtime import (
    install_immutable_raw, json_text, parse_as_of, reject_symlink_components,
    require_vault, update_raw_manifest, vault_mutation, write_text,
)

SCHEMA = "searchdesk-seo-evidence-v1"
DIGEST = re.compile(r"[a-f0-9]{64}")
HOST = re.compile(r"(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}")
SOURCE_PATH = re.compile(
    r"/(?:seo_workflows/(?:[1-9]\d*|citation_checklist|competitor_capture/[1-9]\d*|profile_edits/[1-9]\d*|setup(?:#M[25])?)"
    r"|source_snapshots/[1-9]\d*(?:#directory-[a-z0-9.-]+)?|keywords/[1-9]\d*(?:\?device=(?:desktop|mobile))?"
    r"|site_audit\?run=[1-9]\d*"
    r"|rankings(?:\?(?:source=local&day=\d{4}-\d{2}-\d{2}|day=\d{4}-\d{2}-\d{2}(?:&device=(?:desktop|mobile))?&source=local))?"
    r"|local_falcon_connection(?:#maps-scans)?)"
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def text(value):
    if value is None or value == "":
        return "Unknown"
    if not isinstance(value, (str, int, float)) or isinstance(value, bool):
        raise ValueError("invalid measurement or text")
    # Keep data inside the generated prose and out of Obsidian links or markup.
    return html.escape(" ".join(str(value).split())).replace("[", "&#91;").replace("]", "&#93;").replace("`", "&#96;")


def link(origin, path, label="Searchdesk evidence"):
    if isinstance(origin, dict):
        target = origin.get(path) if isinstance(path, str) else None
        return f"[[{target}|{label}]]" if target else "No linked fictional reading"
    if isinstance(path, str) and SOURCE_PATH.fullmatch(path):
        return f"[{label}]({origin}{path})"
    return "Source link unavailable"


def readings(lines, origin, title, section, metrics):
    lines.extend(("", f"## {title}"))
    for field in ("keyword", "market", "device"):
        if field in section:
            lines.append(f"- {field.title()} · {text(section[field])}")
    for key, label in (("current", "Current week"), ("previous", "Previous week")):
        reading = section.get(key)
        if reading is None:
            lines.append(f"- {label} · Unknown")
            continue
        measures = " · ".join(f"{name} {text(reading.get(field))}" for field, name in metrics)
        lines.append(f"- {label} · {text(reading.get('date'))} · {measures} · {link(origin, reading.get('source_path'))}")


def weekly(entry, origin, grid_links):
    report = entry["weekly_performance"]
    organic = report.get("organic", {})
    counts = organic.get("counts", {})
    action = report.get("next_action", {})
    lines = [
        f"- Reporting week · {text(report.get('start'))} to {text(report.get('end'))}",
        f"- Comparison week · {text(report.get('previous_start'))} to {text(report.get('previous_end'))}",
        f"- Coverage · {text(report.get('coverage'))}",
        f"- Searchdesk status · {text(entry['status'])}",
        *([] if isinstance(origin, dict) else [f"- {link(origin, entry.get('report_path'), 'Open weekly report in Searchdesk')}"]),
        "", text(report.get("status")), "", "## Organic rankings",
        f"- Comparable keyword and device pairs · {text(organic.get('pairs'))}",
    ]
    for direction in ("improved", "declined", "steady", "outside"):
        lines.append(f"- {direction.title()} · {text(counts.get(direction))}")
    for change in organic.get("changes", []):
        before, after = change["previous"], change["current"]
        previous = "Outside tracked results" if before.get("status") == "outside" else text(before.get("position"))
        current = "Outside tracked results" if after.get("status") == "outside" else text(after.get("position"))
        lines.append(f"- {text(change.get('term'))} · {text(change.get('device'))} · "
                     f"{previous} ({text(before.get('date'))}) → {current} ({text(after.get('date'))}) · "
                     f"{link(origin, change.get('source_path'))}")

    maps = report.get("maps", {})
    readings(lines, origin, "Maps grids", maps, (("share", "SoLV (%)"), ("average_rank", "Average rank")))
    for key in ("current", "previous"):
        if grid_note := grid_links.get(maps.get(key, {}).get("source_path")):
            lines.append(f"- [[{grid_note}|{key.title()} week’s imported grid]]")
    readings(lines, origin, "Local pack", report.get("local_pack", {}),
             (("position", "Top-three position"), ("rating", "Rating")))
    readings(lines, origin, "Google review activity", report.get("reviews", {}),
             (("new_reviews", "New reviews"), ("average_rating", "Average rating"),
              ("unanswered_low_rating", "Unanswered low ratings"), ("new_one_star", "New one-star reviews")))
    lines.extend(("", "## Finding", text(report.get("finding")), "", "## Next action",
                  f"- {text(action.get('text'))} · {link(origin, action.get('source_path'))}"))
    return "\n".join(lines)


def evidence_lines(entries, origin):
    lines = []
    for row in entries:
        parts = [text(row.get("source")), text(row.get("text"))]
        for field, label in (("source_path", "Current evidence"), ("comparison_path", "Comparison evidence")):
            if row.get(field):
                parts.append(link(origin, row[field], label))
        lines.append("- " + " · ".join(parts))
    return lines or ["- No saved evidence for this section."]


def rollup_lines(rollup, origin):
    lines = [
        f"- Coverage · {text(rollup.get('coverage'))}",
        f"- Location reports · {text(rollup.get('reported_locations'))} of {text(rollup.get('total_locations'))}",
    ]
    issue_labels = {
        "reviews_unanswered": "Unanswered low-rated reviews", "new_one_star": "New one-star reviews",
        "review_velocity": "Review volume declined", "visibility": "Maps visibility or rank declined",
        "citation_conflict": "Critical directory listing conflicts",
    }
    for key, title in (("brand_patterns", "Brand-wide patterns"), ("local_patterns", "Location patterns")):
        lines.extend(("", f"## {title}"))
        lines.extend([f"- {text(issue_labels.get(issue, issue))} · {text(count)} locations"
                      for issue, count in rollup.get(key, {}).items()] or ["- No recurring issues recorded."])
    lines.extend(("", "## Locations"))
    for item in rollup["locations"]:
        maps, reviews = item.get("maps", {}), item.get("reviews", {})
        lines.extend((
            "", f"### {text(item.get('name'))} · {text(item.get('host'))}",
            f"- Status · {text(item.get('status'))} · Critical issues {text(item.get('critical_issues'))}",
            f"- Maps · {text(maps.get('observed_on'))} · SoLV (%) {text(maps.get('solv'))} · "
            f"Average rank {text(maps.get('average_rank'))} · Rank change {text(maps.get('arp_change'))} · "
            f"SoLV change (points) {text(maps.get('solv_change'))}",
            f"- Reviews · {text(reviews.get('covered_weeks'))} of {text(reviews.get('expected_weeks'))} weeks · "
            f"New reviews {text(reviews.get('count'))} · Average rating {text(reviews.get('rating'))}",
            "- " + (link(origin, item["report_path"], "Open R2 in this location’s Searchdesk workspace")
                   if item.get("report_path") else "Monthly report missing"),
        ))
        if issues := item.get("issues"):
            lines.append("- Issues · " + ", ".join(text(issue_labels.get(issue, issue)) for issue in issues))
    return lines


def quarterly_lines(review, origin):
    lines = [
        f"- 90-day period · {text(review.get('start'))} to {text(review.get('end'))}",
        "", "## Organic rankings",
    ]
    counts = review.get("ranking_counts", {})
    for direction in ("improved", "declined", "steady"):
        lines.append(f"- {direction.title()} · {text(counts.get(direction))}")
    for row in review.get("rankings", []):
        lines.append(f"- {text(row.get('term'))} · {text(row.get('device'))} · "
                     f"{text(row.get('first'))} ({text(row.get('first_on'))}) → "
                     f"{text(row.get('last'))} ({text(row.get('last_on'))}) · {link(origin, row.get('source_path'))}")
    maps = review.get("maps", {})
    lines.extend(("", "## Maps grids", f"- Search term · {text(maps.get('keyword'))}"))
    for key in ("baseline", "current"):
        reading = maps.get(key, {})
        lines.append(f"- {key.title()} · {text(reading.get('date'))} · SoLV (%) {text(reading.get('solv'))} · "
                     f"Average rank {text(reading.get('arp'))} · {link(origin, reading.get('source_path'))}")
    if changes := maps.get("pin_changes"):
        lines.append("- Matched pins · " + " · ".join(f"{label.title()} {text(changes.get(label, 0))}"
                                                      for label in ("improved", "declined", "unchanged")))
    reviews = review.get("reviews", {})
    lines.extend(("", "## Google reviews", f"- Coverage · {text(reviews.get('covered'))} of {len(reviews.get('weeks', []))} weeks",
                  f"- New reviews · {text(reviews.get('new_reviews'))} · Unanswered low ratings {text(reviews.get('unanswered'))}"))
    for row in reviews.get("weeks", []):
        source = f" · {link(origin, row['source_path'])}" if row.get("source_path") else ""
        lines.append(f"- Week ending {text(row.get('week_ending'))} · New reviews {text(row.get('new_reviews'))} · "
                     f"Average rating {text(row.get('average_rating'))}{source}")
    lines.extend(("", "## Competitors", *evidence_lines(review.get("competitors", []), origin),
                  "", "## AI visibility", *evidence_lines(review.get("ai_evidence", []), origin)))
    for reading in review.get("ai_trends", []):
        labels = {True: "Yes", False: "No", None: "Unknown"}
        lines.append(f"- {text(reading.get('engine'))} · {text(reading.get('model'))} · {text(reading.get('market'))} · "
                     f"Cited {labels[reading.get('first_cited')]} ({text(reading.get('first_on'))}) → "
                     f"{labels[reading.get('last_cited')]} ({text(reading.get('last_on'))}) · "
                     f"{link(origin, reading.get('source_path'))} · {link(origin, reading.get('comparison_path'), 'Comparison')}")
    lines.extend(("", "## Next-quarter priorities"))
    lines.extend(f"- {text(priority.get('action'))} · Measure {text(priority.get('measure'))} · "
                 f"{link(origin, priority.get('source_path'))}" for priority in review.get("priorities", []))
    return lines


def monthly_lines(report, origin):
    lines = [
        "", "## Month-over-month performance",
        f"- {text(report['start'])} to {text(report['end'])} compared with "
        f"{text(report['previous_start'])} to {text(report['previous_end'])}",
        f"- Coverage · {text(report['coverage'])}",
    ]
    lines.extend(f"- {text(summary)}" for summary in report.get("summary", []))
    maps = report.get("maps", {})
    reviews = report.get("reviews", {})
    for key, label in (("previous", "Prior period"), ("current", "Current period")):
        if maps.get(key):
            lines.append(f"- {link(origin, maps[key].get('source_path'), label + ' Maps grid')}")
        lines.extend(f"- {link(origin, path, label + ' review evidence')}"
                     for path in reviews.get(key, {}).get("sources", []))
    if report.get("gaps"):
        lines.extend(("", "## Coverage gaps", *(f"- {text(gap)}" for gap in report["gaps"])))
    lines.extend(("", "## Next month’s priorities"))
    lines.extend(f"- {text(priority.get('action'))} {text(priority.get('measure'))} · "
                 f"{link(origin, priority.get('source_path'))}" for priority in report.get("priorities", []))
    return lines


def periodic_report(entry, origin):
    label = {"R2": "Monthly client report", "R3": "Multi-location rollup", "R4": "Quarterly business review"}
    template = entry["template"]
    lines = [
        f"## {label[template]}", "",
        f"- Period ending · {text(entry['period_on'])}", f"- Searchdesk status · {text(entry['status'])}",
        *([] if isinstance(origin, dict) else ["- " + link(origin, entry.get("report_path"), "Open report in Searchdesk")]),
    ]
    if template == "R2" and "monthly_performance" in entry:
        lines.extend(monthly_lines(entry["monthly_performance"], origin))
    if template == "R3":
        lines.extend(rollup_lines(entry["rollup"], origin))
    if template == "R4":
        lines.extend(quarterly_lines(entry["quarterly_review"], origin))
    if template in ("R2", "R4"):
        lines.extend(("", "## Saved report evidence", *evidence_lines(entry.get("evidence", []), origin)))
    return "\n".join(lines)


def geogrid(grid, origin):
    points = grid["points"]
    if not isinstance(points, list) or not points:
        raise ValueError("a Maps scan must include its saved grid points")
    lines = [
        f"- Search term · {text(grid['keyword'])}",
        f"- Collected on · {text(grid['observed_on'])}",
        f"- Provider reference · {text(grid['reference'])}",
        f"- Grid size · {text(grid.get('grid_size'))}",
        f"- Radius · {text(grid.get('radius'))} {text(grid.get('unit'))}",
        f"- Share of local voice (%) · {text(grid.get('share_of_local_voice'))}",
        f"- Average rank · {text(grid.get('average_rank'))}",
        f"- {link(origin, grid.get('source_path'), 'Open saved grid in Searchdesk')}",
        "", "## Saved grid points",
    ]
    for point in points:
        lines.append(f"- {text(point['lat'])}, {text(point['lng'])} · Rank {text(point.get('rank'))}")
    return "\n".join(lines)


def saved_source_title(entry):
    label = entry["label"]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 -]{0,79}", label):
        raise ValueError("invalid saved source label")
    day = date.fromisoformat(entry["date"]).isoformat()
    return f"Searchdesk {label} {day} {int(entry['id'])}"


def demo_links(bundle):
    targets = {entry["source_path"]: saved_source_title(entry) for entry in bundle["source_notes"]}
    for entry in bundle["reports"]:
        day = date.fromisoformat(entry["period_on"]).isoformat()
        targets[entry["report_path"]] = f"Searchdesk {entry['template']} {day}"
    targets["/rankings"] = targets["/source_snapshots/1"]
    return targets


def saved_source_notes(entries, origin):
    notes = {}
    for entry in entries:
        day = date.fromisoformat(entry["date"]).isoformat()
        title = saved_source_title(entry)
        receipt = "Fictional Searchdesk receipt" if isinstance(origin, dict) else link(origin, entry["source_path"], "Open saved Searchdesk receipt")
        lines = [receipt, "", "## What was captured", ""]
        lines.extend(f"- {text(fact)}" for fact in (entry["captured"] or ["No supported measurements were saved."]))
        lines.extend(("", "## Coverage gaps", ""))
        lines.extend(f"- {text(gap)}" for gap in (entry["gaps"] or ["No coverage gaps were recorded in this receipt."]))
        if title in notes:
            raise ValueError("duplicate saved source note")
        notes[title] = (day, "\n".join(lines))
    return notes


def citation_audit_notes(bundle, origin):
    tracking_title = "Searchdesk E3 Citation fix tracking"
    today = date.fromisoformat(bundle["as_of"]).isoformat()
    notes = {}
    for audit in bundle["audits"]:
        day = date.fromisoformat(audit["date"]).isoformat()
        title = f"Searchdesk E3 Citation audit {day} {int(audit['id'])}"
        lines = [text(audit["source"]), "", link(origin, audit["source_path"], "Open original audit"),
                 f"[[{tracking_title}]]"]
        if audit.get("scope"):
            lines.append(f"Comparison scope · {text(audit['scope'])}")
        if audit.get("unavailable"):
            lines.append(f"Unavailable directory checks · {text(audit['unavailable'])}")
        lines.extend(("", "## Directory findings", ""))
        for directory in audit["directories"]:
            coverage = text(directory["coverage"])
            issues = ", ".join(text(issue) for issue in directory["issues"])
            if not issues:
                issues = "No issues recorded" if coverage == "Checked" else "No confirmed finding"
            if directory["unverified_fields"]:
                coverage += " · Unverified fields " + ", ".join(text(field) for field in directory["unverified_fields"])
            lines.append(f"- {text(directory['directory'])} · {coverage} · {issues} · "
                         f"{link(origin, directory['source_path'], 'Open saved directory evidence')}")
        if not audit["directories"]:
            lines.append("No directory readings were saved for this audit.")
        notes[title] = (day, "\n".join(lines))

    lines = [f"Fix status as of {today}. Inconclusive follow-ups leave fixes open.", "",
             link(origin, bundle["checklist_path"], "Open citation fix checklist")]
    for fix in bundle["fixes"]:
        lines.extend(("", f"## {text(fix['directory'])} · {text(fix['issue'])}",
                      "", f"- {text(fix['priority'])} · {text(fix['status'])}",
                      f"- {text(fix['action'])}",
                      f"- {link(origin, fix['source_path'], 'Original evidence')} · {text(fix['date'])}"))
        if fix.get("marked_on"):
            lines.append(f"- Fix marked on {text(fix['marked_on'])}.")
        if followup := fix.get("followup"):
            lines.append(f"- {link(origin, followup['source_path'], text(followup['label']))} · {text(followup['date'])}")
    if not bundle["fixes"]:
        lines.extend(("", "No citation fixes to track."))
    notes[tracking_title] = (today, "\n".join(lines))
    return notes


def profile_change_notes(reports, origin):
    notes = {}
    for report in reports:
        day = date.fromisoformat(report["period_on"]).isoformat()
        lines = [link(origin, report["report_path"], "Open saved M3 report")]
        for comparison in report["comparisons"]:
            lines.extend(("", f"## {text(comparison['provider'])}", ""))
            for key, label in (("current", "Current reading"), ("previous", "Prior reading")):
                if reading := comparison.get(key):
                    observed = date.fromisoformat(reading["date"]).isoformat()
                    lines.append(f"- {link(origin, reading['source_path'], label)} · {observed}")
            if not comparison.get("previous"):
                message = "The recorded prior reading is unavailable or no longer comparable."
                if not comparison["prior_unavailable"]:
                    message = "This sample establishes a baseline for the fields it covered."
                lines.extend(("", message))

            lines.extend(("", "### Changed fields", ""))
            for change in comparison["changes"]:
                body = f"- {text(change['field'])} {text(change['change'])}. {text(change['approval_status'])}."
                if approval_path := change.get("approval_path"):
                    body += f" {link(origin, approval_path, 'View approval record')}."
                lines.append(body)
            if not comparison["changes"]:
                message = "No changes observed in comparable fields." if comparison["compared_fields"] else "No fields could be compared."
                lines.append(message)

            lines.extend(("", "### Coverage gaps", ""))
            for gap in comparison["gaps"]:
                lines.append(f"- {text(gap['field'])} · {text(gap['reason'])}.")
            if not comparison["gaps"]:
                lines.append("Both readings covered all monitored fields.")

        title = f"Searchdesk M3 Business Profile changes {day}"
        if title in notes:
            raise ValueError("duplicate M3 report date")
        notes[title] = (day, "\n".join(lines))
    return notes


def review_summary_notes(summary, origin):
    ending = date.fromisoformat(summary["week_ending"]).isoformat()
    notes = {}
    for key, platform in (("google", "Google"), ("trustpilot", "Trustpilot")):
        lines = [f"Five completed weeks ending {ending}. A partial sample shows only the supplied reviews. A missing week has no saved reading."]
        for feed in summary[key]:
            lines.extend((
                "", f"## {text(feed['label'])}", "",
                "| Week ending | New reviews | Average new-review rating | Coverage | Evidence |",
                "| --- | ---: | ---: | --- | --- |",
            ))
            for week in feed["weeks"]:
                day = date.fromisoformat(week["week_ending"]).isoformat()
                coverage = {"complete": "Complete", "partial": "Partial sample", "missing": "Coverage gap"}[week["coverage"]]
                count = text(week["new_reviews"]) if "new_reviews" in week else "Unavailable"
                average = text(week["average_rating"]) + " / 5" if week.get("average_rating") is not None else "Unavailable"
                source = link(origin, week["source_path"], "Open saved evidence") if "source_path" in week else "No saved reading"
                lines.append(f"| {day} | {count} | {average} | {coverage} | {source} |")
        notes[f"Searchdesk M2 {platform} reviews {ending}"] = (ending, "\n".join(lines))
    return notes


def action_plan_notes(plan, origin):
    reviewed_on = date.fromisoformat(plan["as_of"]).isoformat()
    report = plan.get("report")
    if report:
        period = date.fromisoformat(plan["report_period"]).isoformat()
        context = f"Performance period ending {period} · {link(origin, report['path'], text(report['label']))}"
    else:
        context = "No eligible weekly or approved monthly performance report is saved."

    def details(item, *, include_action=False):
        lines = []
        if include_action:
            lines.append(text(item["action"]))
        if item["attention"]:
            lines.append("**Needs attention**")
        if item.get("finding"):
            lines.append(text(item["finding"]))
        if item.get("gap"):
            lines.append("**Coverage gap** · " + text(item["gap"]))
        lines.extend(f"- {link(origin, entry['path'], text(entry['label']))}" for entry in item["links"])
        return "\n\n".join(lines)

    scorecard = [context]
    for item in plan["checks"]:
        scorecard.extend((f"## {text(item['area'])}", details(item)))
    roadmap = [context]
    for index, item in enumerate(plan["roadmap"], start=1):
        roadmap.extend((f"## {index}. {text(item['area'])}", details(item, include_action=True)))

    return {
        "Searchdesk Health Scorecard": (reviewed_on, "\n\n".join(scorecard)),
        "Searchdesk Action Roadmap": (reviewed_on, "\n\n".join(roadmap)),
        "Searchdesk Next Action": (reviewed_on, context + "\n\n" + details(plan["next_action"], include_action=True)),
    }


def note(kind, title, observed_on, today, generated, body, source):
    return f"""---
type: "{kind}"
title: "{title}"
created: "{observed_on}"
updated: "{today}"
status: "draft"
tags: ["type/{kind}", "domain/local-seo", "provenance/searchdesk"]
searchdesk_generated_at: "{generated}"
---

# {title}

{body}

## Provenance

- [[{source}]]
"""


def add_hub_links(vault, writes, directory, names):
    hub = vault / "wiki" / directory / "_index.md"
    reject_symlink_components(vault, hub)
    contents = hub.read_text(encoding="utf-8")
    added = [f"- [[{name}]]" for name in sorted(names) if f"[[{name}]]" not in contents]
    if added:
        heading = "\n## Searchdesk imports\n"
        separator = "\n" if heading in contents else "\n" + heading
        writes[hub] = contents.rstrip() + separator + "\n".join(added)


class NoStructuredEvidence(ValueError):
    pass


def import_bundle(*, vault_path, data, site_host, searchdesk_url, as_of, dry_run=False, demo=False):
    origin = urlsplit(searchdesk_url)
    if (origin.scheme not in ("http", "https") or not origin.hostname or origin.username is not None
            or origin.path not in ("", "/") or origin.query or origin.fragment
            or not re.fullmatch(r"[a-zA-Z0-9.\-\[\]:]+", origin.netloc)):
        raise ValueError("--searchdesk-url must be a Searchdesk origin")
    origin = origin.geturl().rstrip("/")
    today = parse_as_of(as_of)
    vault = require_vault(str(vault_path))
    bundle = json.loads(data)
    if demo:
        origin = demo_links(bundle)
    scope = bundle.get("site_scope")
    if bundle.get("schema") != SCHEMA or not isinstance(scope, str) or not DIGEST.fullmatch(scope):
        raise ValueError("download a fresh, site-scoped Searchdesk evidence export")
    if not HOST.fullmatch(site_host) or bundle.get("site_host") != site_host:
        raise ValueError("export host does not match --site-host")
    timestamp = datetime.fromisoformat(bundle["generated_at"])
    if timestamp.utcoffset() is None:
        raise ValueError("export timestamp must include a time zone")
    generated = timestamp.astimezone(timezone.utc).isoformat(timespec="microseconds")
    raw_hash = digest(data)
    source = "Searchdesk export " + raw_hash
    raw = vault / ".raw" / "sources" / "searchdesk" / f"{raw_hash}.json"
    binding = vault / ".vault-meta" / "searchdesk-site.json"
    identity = {"site_host": site_host, "site_scope": scope}

    with vault_mutation(vault, dry_run=dry_run):
        reject_symlink_components(vault, binding)
        if binding.exists() and json.loads(binding.read_text(encoding="utf-8")) != identity:
            raise ValueError("vault is bound to a different Searchdesk site or workspace")
        names = {"reports": {}, "sources": {}}
        grid_links = {}
        for grid in bundle["maps_grids"]:
            if (grid["provider"], grid["platform"]) != ("Local Falcon", "Google Maps"):
                raise ValueError("unsupported Maps grid provider or platform")
            observed = date.fromisoformat(grid["observed_on"]).isoformat()
            name = f"Searchdesk M1 {observed} {digest(grid['reference'].encode())[:16]}"
            if name in names["sources"]:
                raise ValueError("duplicate Maps scan identity")
            names["sources"][name] = (observed, geogrid(grid, origin))
            grid_links[grid.get("source_path")] = name
        for entry in bundle["reports"]:
            template = entry["template"]
            status = entry["status"]
            if template == "R1" and "weekly_performance" in entry and status in ("complete", "approved", "delivered"):
                body = weekly(entry, origin, grid_links)
            elif template == "R3" and "rollup" in entry and status == "complete":
                body = periodic_report(entry, origin)
            elif status in ("approved", "delivered") and (
                (template == "R2" and entry.get("evidence")) or (template == "R4" and "quarterly_review" in entry)
            ):
                body = periodic_report(entry, origin)
            else:
                continue
            observed = date.fromisoformat(entry["period_on"]).isoformat()
            name = f"Searchdesk {template} {observed}"
            if name in names["reports"]:
                raise ValueError("duplicate report for the same template and date")
            names["reports"][name] = (observed, body)
        if reviews := bundle.get("review_summaries"):
            names["reviews"] = review_summary_notes(reviews, origin)
        if profiles := bundle.get("profile_changes"):
            names["gbp"] = profile_change_notes(profiles, origin)
        if profile_imports := bundle.get("profile_imports"):
            names.setdefault("gbp", {}).update(saved_source_notes(profile_imports, origin))
        if citations := bundle.get("citation_audits"):
            names["citations"] = citation_audit_notes(citations, origin)
        if source_notes := bundle.get("source_notes"):
            names["sources"].update(saved_source_notes(source_notes, origin))
        if not any(names.values()):
            raise NoStructuredEvidence("export contains no eligible Searchdesk reports or saved evidence")

        if action_plan := bundle.get("action_plan"):
            names["deliverables"] = action_plan_notes(action_plan, origin)

        writes = {}
        for folder, entries in names.items():
            for name, (observed, body) in entries.items():
                target = vault / "wiki" / folder / f"{name}.md"
                reject_symlink_components(vault, target)
                if target.exists():
                    existing = re.search(r'^searchdesk_generated_at: "([^"]+)"$', target.read_text(encoding="utf-8"), re.M)
                    if not existing:
                        raise ValueError("generated filename conflicts with an existing note")
                    if existing.group(1) >= generated:
                        continue
                kind = {"reports": "report", "sources": "source", "deliverables": "deliverable",
                        "reviews": "review-summary", "gbp": "report", "citations": "citation"}[folder]
                writes[target] = note(kind, name, observed, today, generated, body, source)
        raw_note = vault / "wiki" / "sources" / f"{source}.md"
        provenance = (f"- Site · {text(site_host)}\n- Exported at · {generated}\n"
                      f"- Raw file · `{raw.relative_to(vault)}`\n- SHA-256 · `{raw_hash}`")
        writes[raw_note] = note("source", source, timestamp.date().isoformat(), timestamp.date().isoformat(),
                                generated, provenance, "wiki/sources/_index|Sources Hub")
        for folder, entries in names.items():
            add_hub_links(vault, writes, folder, list(entries) + ([source] if folder == "sources" else []))
        for target in [raw, *writes]:
            reject_symlink_components(vault, target)
        if not dry_run:
            write_text(binding, json_text(identity))
            with tempfile.TemporaryDirectory(prefix="searchdesk-evidence-") as private:
                copy = Path(private) / "evidence.json"
                copy.write_bytes(data)
                install_immutable_raw(copy, raw, raw_hash)
            update_raw_manifest(vault, raw_path=raw, digest=raw_hash, kind="searchdesk",
                                as_of=timestamp.date().isoformat(), client=site_host)
            for target, contents in writes.items():
                write_text(target, contents)
        return len(names["reports"]), len(names["sources"])
