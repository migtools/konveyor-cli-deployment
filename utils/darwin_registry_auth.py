"""Install registry.stage.redhat.io credentials on a Darwin Podman machine.

Linux RHEL AMIs already authenticate to the stage registry. The macOS Podman
machine does not, so ``podman pull`` returns unauthorized until the cluster
pull secret is installed on the host and inside the machine.
"""
import json
import logging
import os
import shlex
import tempfile

from utils.utils import run_command

# Runs on the Mac host after auth.json is in place. The secret stays in that
# file; this script only passes it through podman machine ssh.
DARWIN_PODMAN_AUTH_SCRIPT = r"""#!/bin/bash
set -euo pipefail
auth="${HOME}/.config/containers/auth.json"
test -s "$auth"
chmod 600 "$auth"
# Podman prefers $XDG_RUNTIME_DIR/containers/auth.json over the home config.
if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
  mkdir -p "${XDG_RUNTIME_DIR}/containers"
  cp "$auth" "${XDG_RUNTIME_DIR}/containers/auth.json"
  chmod 600 "${XDG_RUNTIME_DIR}/containers/auth.json"
fi
# macOS base64 wraps at 76 columns. The Linux guest decoder wants one line.
b64="$(base64 < "$auth" | tr -d '\n')"
podman machine ssh podman-machine-default "mkdir -p ~/.config/containers && printf '%s' '${b64}' | base64 -d > ~/.config/containers/auth.json && chmod 600 ~/.config/containers/auth.json"
runtime="$(podman machine ssh podman-machine-default 'printf %s "${XDG_RUNTIME_DIR:-}"' | tail -n 1 | tr -d '\r' || true)"
if [ -n "${runtime}" ]; then
  podman machine ssh podman-machine-default "mkdir -p '${runtime}/containers' && cp ~/.config/containers/auth.json '${runtime}/containers/auth.json' && chmod 600 '${runtime}/containers/auth.json'"
fi
profile="${HOME}/.bash_profile"
# Login bash reads the first of .bash_profile, .bash_login, .profile.
# A new .bash_profile must keep PATH from .profile, or later bash -lc
# commands see /usr/bin/pip3 instead of the pip a manual session uses.
if [ ! -f "$profile" ]; then
  printf '%s\n' '[ -f "$HOME/.profile" ] && . "$HOME/.profile"' > "$profile"
fi
line='export REGISTRY_AUTH_FILE="${HOME}/.config/containers/auth.json"'
if ! grep -q 'REGISTRY_AUTH_FILE=' "$profile"; then
  printf '\n%s\n' "$line" >> "$profile"
fi
"""

REMOTE_AUTH_SCRIPT = "/tmp/install-darwin-podman-auth.sh"


def stage_registry_configured(auth_file):
    """True when the docker config has an entry for registry.stage.redhat.io."""
    try:
        with open(auth_file, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, json.JSONDecodeError):
        return False
    auths = data.get("auths") if isinstance(data, dict) else None
    if not isinstance(auths, dict):
        return False
    return any("registry.stage.redhat.io" in str(key) for key in auths)


def maybe_install_darwin_registry_auth(host_os, client):
    """Install stage registry auth on Darwin when the pipeline mounted it.

    Local Darwin deploys leave STAGE_REGISTRY_AUTH_FILE unset and keep using
    whatever the host already logged in with. Linux and Windows are unchanged.
    """
    if str(host_os or "").strip().lower() != "darwin":
        return
    auth_file = os.environ.get("STAGE_REGISTRY_AUTH_FILE", "").strip()
    if not auth_file:
        return
    install_darwin_stage_registry_auth(client, auth_file)


def install_darwin_stage_registry_auth(client, auth_file):
    """Copy stage registry auth onto the Mac host and into the Podman machine."""
    if not stage_registry_configured(auth_file):
        raise SystemExit(
            "Darwin cannot pull registry.stage.redhat.io: "
            f"no usable credentials in {auth_file}. "
            "Mount secret registry-pull-secrets (key .dockerconfigjson)."
        )

    home_out, _err = run_command('printf %s "$HOME"', client=client)
    home = (home_out or "").strip()
    if not home:
        raise SystemExit("Darwin registry auth: remote HOME is empty")

    remote_dir = f"{home}/.config/containers"
    remote_auth = f"{remote_dir}/auth.json"
    run_command(
        f"mkdir -p {shlex.quote(remote_dir)} && chmod 700 {shlex.quote(remote_dir)}",
        client=client,
    )

    script_local = None
    sftp = client.open_sftp()
    try:
        sftp.put(auth_file, remote_auth)
        sftp.chmod(remote_auth, 0o600)
        fd, script_local = tempfile.mkstemp(prefix="darwin-podman-auth-", suffix=".sh")
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(DARWIN_PODMAN_AUTH_SCRIPT)
        sftp.put(script_local, REMOTE_AUTH_SCRIPT)
        sftp.chmod(REMOTE_AUTH_SCRIPT, 0o700)
    finally:
        sftp.close()
        if script_local and os.path.exists(script_local):
            os.unlink(script_local)

    run_command(f"bash {REMOTE_AUTH_SCRIPT}", client=client)
    logging.info(
        "Installed registry.stage.redhat.io credentials for Darwin podman "
        "(credentials not logged)"
    )
