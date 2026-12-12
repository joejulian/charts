#!/usr/bin/env python3
"""Exercise Cyrus probes against protocol failures and an IPv6-only TLS listener."""

import contextlib
import os
from pathlib import Path
import socket
import socketserver
import ssl
import subprocess
import tempfile
import threading
import unittest

import yaml

ROOT = Path(__file__).resolve().parent.parent
CHART = ROOT / "charts/cyrus-imap"
SCRIPT = CHART / "files/healthcheck.sh"


class Server(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


class IPv6Server(Server):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        super().server_bind()


@contextlib.contextmanager
def listener(protocol, tls=None, ipv6=False, broken=False, silent=False):
    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            self.connection.settimeout(3)
            try:
                if silent:
                    self.rfile.read(1)
                    return
                if broken:
                    self.wfile.write(b"* BYE unavailable\r\n")
                    return
                if protocol == "imap":
                    self.wfile.write(b"* OK fixture ready\r\n")
                    if self.rfile.readline() != b"a NOOP\r\n":
                        return
                    self.wfile.write(b"a OK Completed\r\n")
                    if self.rfile.readline() == b"b LOGOUT\r\n":
                        self.wfile.write(b"* BYE logout\r\nb OK Completed\r\n")
                else:
                    self.wfile.write(b"220 fixture LMTP\r\n")
                    if self.rfile.readline() == b"LHLO localhost\r\n":
                        self.wfile.write(b"250-fixture\r\n250 PIPELINING\r\n")
                        self.rfile.readline()
            except (OSError, ssl.SSLError):
                pass

    server_class = IPv6Server if ipv6 else Server
    with server_class(("::1" if ipv6 else "127.0.0.1", 0), Handler) as server:
        if tls:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield str(server.server_address[1])
        finally:
            server.shutdown()
            thread.join()


class ProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        private_dir = Path("/tmp/jjulian")
        private_dir.mkdir(mode=0o700, exist_ok=True)
        private_dir.chmod(0o700)
        cls.temp = tempfile.TemporaryDirectory(prefix="cyrus-probes-", dir=private_dir)
        cls.addClassCleanup(cls.temp.cleanup)
        cert = Path(cls.temp.name) / "cert.pem"
        key = Path(cls.temp.name) / "key.pem"
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(key), "-out", str(cert), "-days", "1",
            "-subj", "/CN=example.invalid",
        ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        key.chmod(0o600)
        cls.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        cls.tls.load_cert_chain(cert, key)

    def probe(self, imap, lmtp, imaps=None):
        env = dict(os.environ, PROBE_IMAP_PORT=imap, PROBE_LMTP_PORT=lmtp)
        if imaps:
            env["PROBE_IMAPS_PORT"] = imaps
        return subprocess.run([
            "timeout", "8s", "bash", str(SCRIPT),
            "true" if imaps else "false", "false",
        ], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10).returncode

    def test_plaintext(self):
        with listener("imap") as imap, listener("lmtp") as lmtp:
            self.assertEqual(self.probe(imap, lmtp), 0)

    def test_tls(self):
        with listener("imap") as imap, listener("lmtp") as lmtp, \
                listener("imap", tls=self.tls) as imaps:
            self.assertEqual(self.probe(imap, lmtp, imaps), 0)

    def test_ipv6_tls_does_not_hide_missing_ipv4(self):
        with listener("imap") as imap, listener("lmtp") as lmtp, \
                listener("imap", tls=self.tls, ipv6=True) as imaps:
            self.assertNotEqual(self.probe(imap, lmtp, imaps), 0)

    def test_wrong_imap_greeting(self):
        with listener("imap", broken=True) as imap, listener("lmtp") as lmtp:
            self.assertNotEqual(self.probe(imap, lmtp), 0)

    def test_wrong_lmtp_greeting(self):
        with listener("imap") as imap, listener("lmtp", broken=True) as lmtp:
            self.assertNotEqual(self.probe(imap, lmtp), 0)

    def test_connected_but_unresponsive_imap(self):
        with listener("imap", silent=True) as imap, listener("lmtp") as lmtp:
            self.assertNotEqual(self.probe(imap, lmtp), 0)

    def test_plaintext_imaps_listener(self):
        with listener("imap") as imap, listener("lmtp") as lmtp, \
                listener("imap") as imaps:
            self.assertNotEqual(self.probe(imap, lmtp, imaps), 0)

    def test_rendered_probes(self):
        for tls in (False, True):
            for guard in (False, True):
                with self.subTest(tls=tls, guard=guard):
                    output = subprocess.check_output([
                        "helm", "template", "fixture", str(CHART),
                        "--set", f"tls.enabled={str(tls).lower()}",
                        "--set", f"mainContainer.mountGuard.enabled={str(guard).lower()}",
                        "--set", "tls.existingSecret=fixture-tls",
                        "--set", "probes.liveness.failureThreshold=5",
                    ], text=True)
                    docs = list(yaml.safe_load_all(output))
                    deployment = next(d for d in docs if d and d["kind"] == "Deployment")
                    config = next(d for d in docs if d and d["kind"] == "ConfigMap")
                    container = deployment["spec"]["template"]["spec"]["containers"][0]
                    self.assertEqual(config["data"]["healthcheck.sh"].rstrip(), SCRIPT.read_text().rstrip())
                    for name in ("startup", "liveness", "readiness"):
                        probe = container[name + "Probe"]
                        self.assertEqual(probe["exec"]["command"], [
                            "/usr/bin/timeout", "8s", "/bin/bash", "/config/healthcheck.sh",
                            str(tls).lower(), str(guard).lower(),
                        ])
                        self.assertGreater(probe["timeoutSeconds"], 8)
                        self.assertNotIn("tcpSocket", probe)
                    self.assertEqual(container["livenessProbe"]["failureThreshold"], 5)
                    self.assertEqual(container["startupProbe"]["failureThreshold"], 30)


if __name__ == "__main__":
    unittest.main()
