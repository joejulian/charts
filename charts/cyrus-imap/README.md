# Cyrus IMAP health checks

Startup, readiness, and liveness probes check IMAP NOOP and LMTP LHLO responses on IPv4 loopback.
When `tls.enabled` is true, they also check a TLS handshake and IMAP NOOP and LOGOUT responses on port 993.
The checks use Bash, OpenSSL, and GNU timeout from the Cyrus image.
They require no mailbox credentials or external services.
They check the database socket mount when `mainContainer.mountGuard.enabled` is true.

Each probe command has an eight-second deadline.
Startup allows 30 attempts at ten-second intervals before restarting the container.
Readiness fails after two consecutive failures at ten-second intervals.
Liveness restarts the container after three consecutive failures at 30-second intervals.
Configure these intervals and thresholds through `probes.startup`, `probes.readiness`, and `probes.liveness`.
Keep `timeoutSeconds` above the command deadline.

The TLS check verifies server operation with the configured certificate, without checking certificate trust or expiration.
Certificate monitoring must handle renewal failures separately.
