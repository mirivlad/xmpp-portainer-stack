#!/usr/bin/env python3
"""Static checks for self-contained Docker Compose and its shell boot scripts."""
import json
import os
import subprocess
from pathlib import Path

root = Path(__file__).resolve().parents[1]
result = subprocess.run(
    ["docker", "compose", "config", "--format", "json"],
    check=True,
    capture_output=True,
    text=True,
    cwd=root,
)
services = json.loads(result.stdout)["services"]
assert {"bootstrap", "db", "caddy", "prosody", "turn"} <= set(services)
for name, service in services.items():
    for volume in service.get("volumes", []):
        assert volume["type"] == "volume", (name, volume)

for name in ("bootstrap", "caddy", "prosody"):
    command = services[name]["command"]
    assert isinstance(command, list) and len(command) == 1, name
    shell = "bash" if name == "prosody" else "sh"
    subprocess.run([shell, "-n"], input=command[0], text=True, check=True)

assert {p["published"] for p in services["caddy"]["ports"]} == {"80", "443"}
assert {p["published"] for p in services["prosody"]["ports"]} == {"5222", "5269"}
assert "register_web_template" in services["prosody"]["command"][0]
assert "sync_certs()" in services["prosody"]["command"][0]
version = (root / "VERSION").read_text().strip()
assert services["bootstrap"]["network_mode"] == "none"
assert "raw.githubusercontent.com" not in services["bootstrap"]["command"][0]
assert "/opt/xmpp/VERSION" in services["bootstrap"]["command"][0]
assert "ASSETS_REF" not in (root / "docker-compose.yml").read_text()
for name in ("bootstrap", "caddy", "prosody", "turn", "mail"):
    assert services[name]["environment"]["STACK_RELEASE"] == version
assert (root / "docker-compose.yml").read_text().count(
    f"ghcr.io/mirivlad/xmpp-portainer-stack-bootstrap:v{version}"
) == 1
assert not services["mail"].get("ports")
assert set(services["mail"]["networks"]) == {"mail_control", "mail_egress"}
assert services["mail"]["environment"]["ALLOW_EMAIL_NOTIFY"] == "0"
assert "mail_control" in services["prosody"]["networks"]
assert "mail_control" not in services["caddy"]["networks"]
assert "caddy_data" in [v["source"] for v in services["prosody"]["volumes"]]

for filename in ("register", "success", "simplecaptcha", "hcaptcha", "recaptcha"):
    assert (root / "register-templates" / f"{filename}.html").stat().st_size > 0
assert (root / "deploy/Caddyfile").read_text().count("{$XMPP_DOMAIN}") >= 2
proxy = subprocess.run(
    ["docker", "compose", "-p", "xmpp-proxy-config-test", "config", "--format", "json"],
    check=True, capture_output=True, text=True, cwd=root,
    env={**os.environ, "BEHIND_REVERSE_PROXY": "true", "CADDY_HTTP_BIND": "127.0.0.1:18092",
         "CADDY_HTTPS_BIND": "127.0.0.1:18443", "EXTERNAL_CERTS_SOURCE": "/etc/letsencrypt",
         "EXTERNAL_CERT_LINEAGE": "live/xmpp.example.org", "TURN_DATA_VOLUME": "existing_turn_data",
         "TURN_DATA_VOLUME_EXTERNAL": "true", "XMPP_NETWORK_NAME": "existing_xmpp_net",
         "XMPP_NETWORK_EXTERNAL": "true"},
)
config = json.loads(proxy.stdout)
services = config["services"]
assert {p["published"] for p in services["caddy"]["ports"]} == {"18092", "18443"}
assert all(p["host_ip"] == "127.0.0.1" for p in services["caddy"]["ports"])
assert services["caddy"]["environment"]["BEHIND_REVERSE_PROXY"] == "true"
assert services["prosody"]["environment"]["BEHIND_REVERSE_PROXY"] == "true"
cert_mount = next(v for v in services["prosody"]["volumes"] if v["target"] == "/external-certs")
assert cert_mount["type"] == "bind" and cert_mount["read_only"]
assert config["volumes"]["turn_data"]["name"] == "existing_turn_data"
assert config["volumes"]["turn_data"]["external"] is True
assert config["networks"]["default"]["name"] == "existing_xmpp_net"
assert config["networks"]["default"]["external"] is True
assert config["volumes"]["xmpp_db"]["name"] == "xmpp-proxy-config-test_xmpp_db"
assert config["volumes"]["xmpp_data"]["name"] == "xmpp-proxy-config-test_xmpp_data"

print("Standalone Compose config, bootstrap shells, ports and assets: OK")
