"""Prepare and package a Local SEO Brain vault for a Searchdesk download."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile

UPSTREAM = Path(sys.argv[1])
sys.path.insert(0, str(UPSTREAM / "scripts"))
from searchdesk_import import import_bundle, NoStructuredEvidence
from validate_vault import InvalidVault, validate_vault

DEMO_INTRO = """## Searchdesk demo

Harbour Bikes is a fictional workshop. All example business measurements and reports are synthetic.

- [[wiki/reports/_index|Read the weekly and monthly reports]]
- [[Searchdesk Health Scorecard|Review the scorecard]]
- [[Searchdesk Action Roadmap|Review the roadmap]]
- [[Searchdesk Next Action|Review the next action]]
- [[wiki/sources/_index|Inspect the example evidence]]

## Start here"""


def pack_vault(upstream, evidence, site_host, searchdesk_url, as_of, output, *, demo=False):
    slug = "searchdesk-demo-vault" if demo else "searchdesk-vault"
    owner = "Fictional workshop owner" if demo else "Workspace owner"
    with tempfile.TemporaryDirectory(prefix="searchdesk-vault-") as temporary:
        subprocess.run(
            [sys.executable, "-E", "-s", "-B", str(upstream / "scripts" / "scaffold_vault.py"),
             "--client", slug, "--owner", owner, "--out-dir", temporary, "--as-of", as_of],
            stdout=subprocess.DEVNULL, check=True,
        )
        vault = Path(temporary) / slug
        import_bundle(vault_path=vault, data=evidence, site_host=site_host, searchdesk_url=searchdesk_url, as_of=as_of, demo=demo)
        if demo:
            welcome = vault / "wiki" / "index.md"
            contents = welcome.read_text(encoding="utf-8").replace("## Start here", DEMO_INTRO, 1)
            welcome.write_text(contents, encoding="utf-8")

        validate_vault(upstream, vault)
        with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
            for path in sorted(vault.rglob("*")):
                if path.is_file() and path.name != "ingest.lock":
                    archive.write(path, path.relative_to(vault.parent))
            for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
                archive.write(upstream / name, vault.name + "/" + name)


if __name__ == "__main__":
    try:
        demo = sys.argv[-1] == "--demo"
        arguments = sys.argv[2:-1] if demo else sys.argv[2:]
        pack_vault(UPSTREAM, sys.stdin.buffer.read(), *arguments, sys.stdout.buffer, demo=demo)
    except NoStructuredEvidence:
        sys.exit(3)
    except InvalidVault as error:
        print(json.dumps({"issues": error.issues[:50], "total": len(error.issues)}))
        sys.exit(4)
