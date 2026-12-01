#!/usr/bin/env bash
# GitHub release redirects carry a short-lived JWT. HTTP 618 (jwt:expired)
# must be retried from the original release URL, not the expired asset URL.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HELPER="$ROOT/.tekton/integration-tests/scripts/install_oras.sh"
test -x "$HELPER"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
mkdir -p "$BIN"
ATTEMPTS="$TMP/attempts"
printf '0' > "$ATTEMPTS"

# A real tar member named "oras" so a successful attempt can be unpacked.
mkdir -p "$TMP/payload"
printf '#!/bin/sh\necho oras\n' > "$TMP/payload/oras"
chmod +x "$TMP/payload/oras"
tar -czf "$TMP/oras.tgz" -C "$TMP/payload" oras

cat > "$BIN/curl" <<EOF
#!/bin/bash
set -euo pipefail
n=\$(( \$(cat "$ATTEMPTS") + 1 ))
printf '%s' "\$n" > "$ATTEMPTS"
# Fail the first two downloads the way curl -f reports HTTP 618.
if (( n < 3 )); then
  echo "curl: (22) The requested URL returned error: 618" >&2
  exit 22
fi
cat "$TMP/oras.tgz"
EOF
chmod +x "$BIN/curl"

TOOL="$TMP/tools"
PATH="$BIN:$PATH" TOOL_DIR="$TOOL" ORAS_RETRY_SLEEP=0 "$HELPER"
test -x "$TOOL/oras"
[[ "$(cat "$ATTEMPTS")" == "3" ]] || {
  echo "expected 3 download attempts, got $(cat "$ATTEMPTS")" >&2
  exit 1
}

# Already installed: no further downloads.
PATH="$BIN:$PATH" TOOL_DIR="$TOOL" ORAS_RETRY_SLEEP=0 "$HELPER"
[[ "$(cat "$ATTEMPTS")" == "3" ]] || {
  echo "second install should reuse the binary" >&2
  exit 1
}

echo "OK"
