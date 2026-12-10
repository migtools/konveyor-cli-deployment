#!/usr/bin/env python3
"""Deployment steps emit a stage marker that can be found in the log."""
import logging
import os
import sys
import tempfile
import unittest
import zipfile
from unittest import mock

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, ROOT)

from utils.images import pull_images_by_list, pull_stage_ga_images, remove_old_images  # noqa: E402
from utils.utils import download_file  # noqa: E402
from utils.zip import unpack_zip  # noqa: E402


class _Capture(logging.Handler):
    def __init__(self):
        super().__init__()
        self.messages = []

    def emit(self, record):
        self.messages.append(record.getMessage())


def _captured(fn):
    handler = _Capture()
    root = logging.getLogger()
    root.addHandler(handler)
    try:
        fn()
    finally:
        root.removeHandler(handler)
    return handler.messages


def _assert_stage(testcase, messages, name):
    marker = f"<<-- {name} -->>"
    testcase.assertIn(marker, messages)


class DeploymentStageLogTests(unittest.TestCase):
    def test_pull_images_by_list_marks_pulling_images(self):
        image = "registry.stage.redhat.io/mta/mta-cli-rhel9@sha256:abc"
        with mock.patch("utils.images.run_command", return_value=("", "")):
            messages = _captured(lambda: pull_images_by_list("8.2.4", [image]))
        _assert_stage(self, messages, "Pulling images")

    def test_pull_stage_ga_images_marks_pulling_images(self):
        with mock.patch("utils.images.run_command", return_value=("", "")):
            messages = _captured(lambda: pull_stage_ga_images("7.1.0", "stage"))
        _assert_stage(self, messages, "Pulling images")

    def test_remove_old_images_marks_stage(self):
        with mock.patch("utils.images.run_command", return_value=("REPOSITORY TAG\n", "")):
            messages = _captured(lambda: remove_old_images("8.2.4"))
        _assert_stage(self, messages, "Removing old images")

    def test_download_file_marks_stage(self):
        class _Response:
            status_code = 200

            def iter_content(self, chunk_size=8192):
                yield b"zip"

        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "cli.zip")
            with mock.patch("utils.utils.requests.get", return_value=_Response()):
                messages = _captured(lambda: download_file("http://example.test/cli.zip", path))
        _assert_stage(self, messages, "Downloading CLI zip")

    def test_unpack_zip_marks_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            zip_path = os.path.join(tmp, "cli.zip")
            target = os.path.join(tmp, "out")
            os.makedirs(target)
            with zipfile.ZipFile(zip_path, "w") as archive:
                archive.writestr("mta-cli", "bin")
            messages = _captured(lambda: unpack_zip(zip_path, target))
        _assert_stage(self, messages, "Unpacking CLI")
