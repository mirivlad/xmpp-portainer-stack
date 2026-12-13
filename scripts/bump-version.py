#!/usr/bin/env python3
"""Update all release identifiers together; commit and tag only after CI passes."""
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
if len(sys.argv) != 2 or not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", sys.argv[1]):
    sys.exit("Usage: python3 scripts/bump-version.py X.Y.Z")
version = sys.argv[1]
old = (root / "VERSION").read_text().strip()
if tuple(map(int, version.split("."))) <= tuple(map(int, old.split("."))):
    sys.exit("New release version must be greater than current version")
compose = root / "docker-compose.yml"
text = compose.read_text()
tag = f"xmpp-portainer-stack-bootstrap:v{old}"
release = f'STACK_RELEASE: "{old}"'
if text.count(tag) != 1 or text.count(release) != 5 or text.count(f"xmpp-portainer-stack-mail:v{old}") != 1:
    sys.exit("Compose release identifiers are inconsistent; fix them first")
compose.write_text(text.replace(tag, f"xmpp-portainer-stack-bootstrap:v{version}").replace(f"xmpp-portainer-stack-mail:v{old}", f"xmpp-portainer-stack-mail:v{version}").replace(release, f'STACK_RELEASE: "{version}"'))
(root / "VERSION").write_text(version + "\n")
print(f"{old} -> {version}; run CI, merge main, then create tag v{version}")
