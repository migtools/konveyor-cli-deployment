#!/usr/bin/env bash
# Darwin Podman machine cannot pull registry.stage.redhat.io without the
# cluster pull secret. Linux RHEL AMIs already can. Fail before EC2 boot
# when that secret is not mounted, and do not print credential material.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/.tekton/integration-tests/scripts/darwin_registry_auth.sh"
RUN_OS="$ROOT/.tekton/integration-tests/scripts/run_os_e2e.sh"
TASK="$ROOT/.tekton/tasks/run-os-e2e.yaml"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

test -f "$SCRIPT" || fail "missing $SCRIPT"
# shellcheck source=/dev/null
source "$SCRIPT"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

secret='do-not-print-this-token'
printf '%s\n' "{\"auths\":{\"registry.stage.redhat.io\":{\"auth\":\"${secret}\"}}}" > "$TMP/good"
STAGE_REGISTRY_AUTH_FILE="$TMP/good"
require_darwin_stage_registry_auth \
  || fail "stage registry auth file must be accepted"
[[ "${STAGE_REGISTRY_AUTH_FILE}" == "$TMP/good" ]] || fail "auth path was not exported"

printf '%s\n' "{\"auths\":{\"quay.io\":{\"auth\":\"${secret}\"}}}" > "$TMP/bad"
err="$(STAGE_REGISTRY_AUTH_FILE="$TMP/bad" require_darwin_stage_registry_auth 2>&1 || true)"
[[ "$err" == *"registry.stage.redhat.io"* ]] || fail "wrong registry must be reported, got: $err"
[[ "$err" != *"$secret"* ]] || fail "precheck printed credential material"

err="$(STAGE_REGISTRY_AUTH_FILE="$TMP/missing" require_darwin_stage_registry_auth 2>&1 || true)"
[[ "$err" == *"registry-pull-secrets"* ]] || fail "missing file must name the secret, got: $err"

# Precheck runs only for Darwin, and before a Mac host is allocated.
grep -q 'require_darwin_stage_registry_auth' "$RUN_OS" \
  || fail "run_os_e2e.sh must require Darwin stage registry auth"
awk '
  /require_darwin_stage_registry_auth/ { seen_auth = NR }
  /\$SCRIPT_DIR\/provision_ec2\.sh/ { seen_prov = NR }
  END {
    if (!seen_auth || !seen_prov || seen_auth > seen_prov) exit 1
  }
' "$RUN_OS" || fail "Darwin auth precheck must run before provision_ec2.sh"

grep -q 'TARGET_OS' "$RUN_OS" || fail "run_os_e2e.sh lost TARGET_OS"
# The require call is inside the darwin branch. A linux-only path must not
# unconditionally require the file (the function itself is the gate).
awk '
  /if \[\[ "\$TARGET_OS" == "darwin" \]\]/ { darwin = 1 }
  darwin && /require_darwin_stage_registry_auth/ { found = 1 }
  END { if (!found) exit 1 }
' "$RUN_OS" || fail "stage registry auth must be required only for darwin"

python3 - "$TASK" <<'PY' || fail "run-os-e2e must mount optional secret registry-pull-secrets"
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text()
needle = """\
    - name: stage-pull-secret
      secret:
        secretName: registry-pull-secrets
        optional: true
"""
if needle not in text:
    sys.exit(1)
if "mountPath: /stage-pull-secret" not in text:
    sys.exit(1)
PY

# pytest must use interactive bash, the same shell as typing `bash` in an SSH
# session. bash -lc does not read ~/.bashrc, so pip3 is /usr/bin/pip3 and
# rejects --break-system-packages.
grep -q 'darwin_user_shell' "$RUN_OS" \
  || fail "Darwin pytest must run via darwin_user_shell"
wrapped="$(darwin_user_shell 'cd kantra-cli-tests && pip3 install --break-system-packages -r requirements.txt')"
[[ "$wrapped" == bash\ -ic\ * ]] || fail "darwin_user_shell must use interactive bash, got: $wrapped"
[[ "$wrapped" == *--break-system-packages* ]] || fail "wrapper dropped the pip flag: $wrapped"

echo "OK"
