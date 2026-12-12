#!/usr/bin/env python3
"""Create an ephemeral, self-signed TLS fixture for the chart installation test."""

from pathlib import Path
import subprocess
import sys
import tempfile

private_dir = Path("/tmp/jjulian")
private_dir.mkdir(mode=0o700, exist_ok=True)
private_dir.chmod(0o700)
with tempfile.TemporaryDirectory(prefix="cyrus-ci-", dir=private_dir) as directory:
    cert = Path(directory) / "cert.pem"
    key = Path(directory) / "key.pem"
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(key), "-out", str(cert), "-days", "1",
        "-subj", "/CN=example.invalid",
    ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    key.chmod(0o600)
    manifest = subprocess.check_output([
        "kubectl", "-n", sys.argv[1], "create", "secret", "tls", "fixture-cyrus-tls",
        "--cert", str(cert), "--key", str(key), "--dry-run=client", "-o", "yaml",
    ])
    subprocess.run(["kubectl", "apply", "-f", "-"], input=manifest, check=True)
