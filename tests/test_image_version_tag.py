#!/usr/bin/env python3
"""Image refs use ART's v-prefixed version tag (8.2.4 -> v8.2.4)."""
import os
import sys
import unittest
from unittest import mock

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, ROOT)

from utils.images import pull_images_by_list, pull_stage_ga_images, pull_tag_images  # noqa: E402


def _commands(mock_run):
    return [call.args[0] for call in mock_run.call_args_list]


class ImageVersionTagTests(unittest.TestCase):
    def test_pull_images_by_list_tags_with_v_prefix(self):
        image = "registry.stage.redhat.io/mta/mta-cli-rhel9@sha256:abc"
        with mock.patch("utils.images.run_command", return_value=("", "")) as run:
            pull_images_by_list("8.2.4", [image])
        self.assertIn(
            "podman tag registry.stage.redhat.io/mta/mta-cli-rhel9@sha256:abc "
            "registry.redhat.io/mta/mta-cli-rhel9:v8.2.4",
            _commands(run),
        )

    def test_pull_stage_ga_images_use_v_prefix_for_every_version(self):
        with mock.patch("utils.images.run_command", return_value=("", "")) as run:
            pull_stage_ga_images("7.1.0", "stage")
        cmds = _commands(run)
        self.assertIn(
            "podman pull registry.stage.redhat.io/mta/mta-cli-rhel9:v7.1.0 --tls-verify=false",
            cmds,
        )
        self.assertIn(
            "podman tag registry.stage.redhat.io/mta/mta-cli-rhel9:v7.1.0 "
            "registry.redhat.io/mta/mta-cli-rhel9:v7.1.0",
            cmds,
        )

    def test_pull_tag_images_tags_with_v_prefix(self):
        listing = (
            '{"related_images_pullspecs": '
            '["registry.redhat.io/mta/mta-cli-rhel9@sha256:abc"]}'
        )
        with mock.patch("utils.images.run_command", return_value=("", "")) as run:
            pull_tag_images("8.2.4", listing)
        self.assertIn(
            "podman tag brew.registry.redhat.io/rh-osbs/mta-mta-cli-rhel9@sha256:abc "
            "registry.redhat.io/mta/mta-cli-rhel9:v8.2.4",
            _commands(run),
        )
