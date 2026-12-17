#!/usr/bin/env python3
"""FBC CLI extract helpers: platform binary mapping and zip naming."""
import os
import sys
import unittest
from unittest.mock import patch

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, ROOT)

from utils.fbc_cli_extract import (  # noqa: E402
    BINARY_PATHS,
    CLI_DEPENDENCIES,
    cli_zip_name,
    extract_cli_zip,
    platform_binary_path,
    provider_paths,
)


class _FakeTransport:
    def __init__(self, remote_version):
        self.remote_version = remote_version


class _FakeClient:
    def __init__(self, remote_version):
        self._transport = _FakeTransport(remote_version)

    def get_transport(self):
        return self._transport


class FbcCliExtractTests(unittest.TestCase):
    def test_platform_binary_paths(self):
        self.assertEqual(platform_binary_path("linux"), "/usr/local/bin/mta-cli")
        self.assertEqual(platform_binary_path("windows"), "/usr/local/bin/windows-mta-cli.exe")
        self.assertEqual(platform_binary_path("darwin"), "/usr/local/bin/darwin-mta-cli")

    def test_unknown_platform(self):
        with self.assertRaises(SystemExit):
            platform_binary_path("solaris")

    def test_cli_zip_name(self):
        self.assertEqual(cli_zip_name("8.3.4", "linux", "amd64"), "mta-8.3.4-cli-linux-amd64.zip")
        self.assertEqual(cli_zip_name("8.3.4", "windows", "amd64"), "mta-8.3.4-cli-windows-amd64.zip")

    def test_provider_paths(self):
        self.assertEqual(
            provider_paths("linux"),
            ("/usr/local/bin/java-external-provider", "java-external-provider"),
        )
        self.assertEqual(
            provider_paths("windows"),
            ("/usr/local/bin/windows-java-external-provider", "java-external-provider.exe"),
        )

    def test_binary_paths_cover_all_platforms(self):
        self.assertEqual(set(BINARY_PATHS), {"linux", "windows", "darwin"})

    def test_dependencies_non_empty(self):
        self.assertTrue(any("/jdtls" == d or d.endswith("jdtls") or d == "/jdtls" for d in CLI_DEPENDENCIES))


class WindowsZipMustExistTests(unittest.TestCase):
    def test_stops_when_tar_leaves_no_zip(self):
        zip_path = (
            "C:/Users/Administrator/AppData/Local/Temp/"
            "mta-fbc-cli-windows-amd64/mta-8.2.4-cli-windows-amd64.zip"
        )
        client = _FakeClient("SSH-2.0-OpenSSH_for_Windows_8.1")

        def fake_run(command, fail_on_failure=True, client=None):
            if command.startswith("podman create"):
                return "container123\n", ""
            if "tar.exe" in command:
                return "", "tar: Cannot archive the 8.2 ruleset tree"
            if "Test-Path" in command:
                return "missing\n", ""
            return "", ""

        with patch("utils.fbc_cli_extract.run_command", side_effect=fake_run):
            with self.assertRaises(SystemExit) as caught:
                extract_cli_zip(
                    cli_image="registry.example/mta-cli@sha256:abc",
                    version="8.2.4",
                    platform="windows",
                    arch="amd64",
                    output_dir="C:/Users/Administrator/AppData/Local/Temp/mta-fbc-cli-windows-amd64",
                    client=client,
                )

        message = str(caught.exception)
        self.assertIn(zip_path, message)
        self.assertIn("was not created", message)
        self.assertIn("tar: Cannot archive the 8.2 ruleset tree", message)
        self.assertNotIn("FBC CLI zip ready", message)

    def test_stops_when_zip_is_empty(self):
        client = _FakeClient("SSH-2.0-OpenSSH_for_Windows_8.1")

        def fake_run(command, fail_on_failure=True, client=None):
            if command.startswith("podman create"):
                return "container123\n", ""
            if "tar.exe" in command:
                return "", "tar produced an empty archive"
            if "Test-Path" in command:
                return "exists 0\n", ""
            return "", ""

        with patch("utils.fbc_cli_extract.run_command", side_effect=fake_run):
            with self.assertRaises(SystemExit) as caught:
                extract_cli_zip(
                    cli_image="registry.example/mta-cli@sha256:abc",
                    version="8.2.4",
                    platform="windows",
                    arch="amd64",
                    output_dir="C:/Users/Administrator/AppData/Local/Temp/mta-fbc-cli-windows-amd64",
                    client=client,
                )

        message = str(caught.exception)
        self.assertIn("empty (0 bytes)", message)
        self.assertIn("mta-8.2.4-cli-windows-amd64.zip", message)
        self.assertIn("tar produced an empty archive", message)

    def test_returns_zip_path_when_archive_has_bytes(self):
        zip_path = (
            "C:/Users/Administrator/AppData/Local/Temp/"
            "mta-fbc-cli-windows-amd64/mta-8.3.4-cli-windows-amd64.zip"
        )
        client = _FakeClient("SSH-2.0-OpenSSH_for_Windows_8.1")
        commands = []

        def fake_run(command, fail_on_failure=True, client=None):
            commands.append(command)
            if command.startswith("podman create"):
                return "container123\n", ""
            if "Test-Path" in command:
                return "exists 4096\n", ""
            return "", ""

        with patch("utils.fbc_cli_extract.run_command", side_effect=fake_run):
            created = extract_cli_zip(
                cli_image="registry.example/mta-cli@sha256:abc",
                version="8.3.4",
                platform="windows",
                arch="amd64",
                output_dir="C:/Users/Administrator/AppData/Local/Temp/mta-fbc-cli-windows-amd64",
                client=client,
            )

        self.assertEqual(created, zip_path)
        tar_cmds = [command for command in commands if "tar.exe" in command]
        self.assertEqual(len(tar_cmds), 1)
        self.assertIn("-a -cf", tar_cmds[0])
        self.assertIn(zip_path, tar_cmds[0])
        self.assertIn(
            "-C C:/Users/Administrator/AppData/Local/Temp/"
            "mta-fbc-cli-windows-amd64/fbc-cli-extract-windows-amd64",
            tar_cmds[0],
        )
        self.assertNotIn("Compress-Archive", tar_cmds[0])

    def test_windows_zip_size_check_is_one_command_line(self):
        # cmd.exe /c executes only the first line and exits 0. A newline in the
        # size check made a 730MB zip look missing.
        client = _FakeClient("SSH-2.0-OpenSSH_for_Windows_8.1")
        commands = []

        def fake_run(command, fail_on_failure=True, client=None):
            commands.append(command)
            if command.startswith("podman create"):
                return "container123\n", ""
            if "Test-Path" in command:
                return "exists 4096\n", ""
            return "", ""

        with patch("utils.fbc_cli_extract.run_command", side_effect=fake_run):
            extract_cli_zip(
                cli_image="registry.example/mta-cli@sha256:abc",
                version="8.3.5",
                platform="windows",
                arch="amd64",
                output_dir="C:/Users/Administrator/AppData/Local/Temp/mta-fbc-cli-windows-amd64",
                client=client,
            )

        size_cmds = [command for command in commands if "Test-Path" in command]
        self.assertEqual(len(size_cmds), 1)
        self.assertNotIn("\n", size_cmds[0])
        self.assertNotIn("\r", size_cmds[0])
        self.assertIn("mta-8.3.5-cli-windows-amd64.zip", size_cmds[0])


if __name__ == "__main__":
    unittest.main()
