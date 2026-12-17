#!/usr/bin/env python3
"""Darwin installs stage registry credentials without putting them on the command line."""
import base64
import json
import os
import sys
import unittest
from unittest import mock

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, ROOT)

from utils.darwin_registry_auth import (  # noqa: E402
    maybe_install_darwin_registry_auth,
    stage_registry_configured,
)


PASSWORD = "super-secret-stage-password"


class _FakeSFTP:
    def __init__(self):
        self.puts = []
        self.modes = []

    def put(self, local, remote):
        with open(local, "rb") as handle:
            data = handle.read()
        self.puts.append((remote, data))

    def chmod(self, path, mode):
        self.modes.append((path, mode))

    def close(self):
        return None


class _FakeClient:
    def __init__(self):
        self.sftp = _FakeSFTP()

    def open_sftp(self):
        return self.sftp


def _auth_file(directory, registry="registry.stage.redhat.io"):
    token = base64.b64encode(f"robot:{PASSWORD}".encode("utf-8")).decode("ascii")
    path = os.path.join(directory, "auth.json")
    with open(path, "w", encoding="utf-8") as handle:
        json.dump({"auths": {registry: {"auth": token}}}, handle)
    return path


class DarwinRegistryAuthTests(unittest.TestCase):
    def test_stage_registry_key_is_required(self):
        tmp = self._tmpdir()
        self.addCleanup(lambda: __import__("shutil").rmtree(tmp))
        self.assertTrue(stage_registry_configured(_auth_file(tmp)))
        self.assertFalse(stage_registry_configured(_auth_file(tmp, "quay.io")))

    def test_linux_skips_even_when_auth_env_is_set(self):
        with mock.patch.dict(os.environ, {"STAGE_REGISTRY_AUTH_FILE": "/stage-pull-secret/.dockerconfigjson"}):
            with mock.patch("utils.darwin_registry_auth.install_darwin_stage_registry_auth") as install:
                maybe_install_darwin_registry_auth("linux", _FakeClient())
        install.assert_not_called()

    def test_darwin_without_env_does_not_touch_an_already_logged_in_host(self):
        env = os.environ.copy()
        env.pop("STAGE_REGISTRY_AUTH_FILE", None)
        with mock.patch.dict(os.environ, env, clear=True):
            with mock.patch("utils.darwin_registry_auth.install_darwin_stage_registry_auth") as install:
                maybe_install_darwin_registry_auth("darwin", _FakeClient())
        install.assert_not_called()

    def test_install_uploads_auth_and_keeps_password_off_the_command_line(self):
        tmp = self._tmpdir()
        self.addCleanup(lambda: __import__("shutil").rmtree(tmp))
        auth_path = _auth_file(tmp)
        client = _FakeClient()
        commands = []

        def fake_run(command, fail_on_failure=True, client=None):
            commands.append(command)
            if "HOME" in command:
                return "/Users/ec2-user", ""
            return "", ""

        with mock.patch("utils.darwin_registry_auth.run_command", side_effect=fake_run):
            from utils.darwin_registry_auth import install_darwin_stage_registry_auth
            install_darwin_stage_registry_auth(client, auth_path)

        remotes = [remote for remote, _data in client.sftp.puts]
        self.assertIn("/Users/ec2-user/.config/containers/auth.json", remotes)
        script = next(data for remote, data in client.sftp.puts if remote.endswith(".sh"))
        script_text = script.decode("utf-8")
        self.assertIn("podman machine ssh", script_text)
        self.assertIn("REGISTRY_AUTH_FILE", script_text)
        self.assertIn('. "$HOME/.profile"', script_text)
        self.assertNotIn(PASSWORD, script_text)
        joined = "\n".join(commands)
        self.assertNotIn(PASSWORD, joined)
        self.assertIn("install-darwin-podman-auth.sh", joined)
        self.assertTrue(any(mode == 0o600 for _path, mode in client.sftp.modes))

    def _tmpdir(self):
        import tempfile
        return tempfile.mkdtemp()


if __name__ == "__main__":
    unittest.main()
