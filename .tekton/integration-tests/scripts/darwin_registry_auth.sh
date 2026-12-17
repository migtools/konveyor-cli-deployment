#!/usr/bin/env bash
# Darwin Podman machine auth precheck.
#
# Linux RHEL AMIs can already pull registry.stage.redhat.io. The macOS Podman
# machine has no Red Hat registry credentials, so the Darwin lane must mount
# secret registry-pull-secrets (key .dockerconfigjson) before a Mac host is
# allocated. This function does not print credential material.

require_darwin_stage_registry_auth() {
  local auth
  auth="${STAGE_REGISTRY_AUTH_FILE:-/stage-pull-secret/.dockerconfigjson}"
  if [[ ! -s "$auth" ]]; then
    echo "ERROR: Darwin lane cannot pull registry.stage.redhat.io images." >&2
    echo "Secret registry-pull-secrets (key .dockerconfigjson) is not mounted at ${auth}." >&2
    echo "The macOS Podman machine has no Red Hat registry credentials. Linux RHEL AMIs already do." >&2
    return 1
  fi
  if ! grep -q 'registry.stage.redhat.io' "$auth"; then
    echo "ERROR: ${auth} has no registry.stage.redhat.io entry." >&2
    echo "Secret registry-pull-secrets must authorize pulls from registry.stage.redhat.io." >&2
    return 1
  fi
  export STAGE_REGISTRY_AUTH_FILE="$auth"
}

# Run a command in interactive bash, the same shell as typing `bash` in an
# SSH session. bash -lc does not read ~/.bashrc, so pip3 there is /usr/bin/pip3
# and rejects --break-system-packages.
darwin_user_shell() {
  printf 'bash -ic %q' "$1"
}
