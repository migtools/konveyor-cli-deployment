#!/usr/bin/env python3
import argparse
import json
import os
import shlex

from config import set_config
from utils.utils import connect_ssh, run_command, get_repo_folder_name, get_home_dir, write_env_file, log_stage

CONFIG_FILE = "config.json"

def load_config():
    """Loads config from JSON-file."""
    with open(CONFIG_FILE, "r") as f:
        configuration = json.load(f)
    set_config(configuration)


def prepare_testing_repo_commands(repo, repo_folder_name, host_os=""):
    """Shell commands to clone kantra-cli-tests and install deps (OS-specific)."""
    is_windows = (host_os or "").strip().lower() == "windows"
    if is_windows:
        # OpenSSH wraps via cmd.exe — no rm/pip3; use rmdir + python -m pip.
        return [
            f"if exist {repo_folder_name} rmdir /s /q {repo_folder_name}",
            f"git clone --recurse-submodules {repo}",
            f"cd /d {repo_folder_name} && python -m pip install -r requirements.txt",
        ]
    # Linux: RHEL pip does not accept --break-system-packages.
    pip_cmd = f"cd {repo_folder_name}; pip3 install -r requirements.txt"
    if (host_os or "").strip().lower() == "darwin":
        # Deploy commands run under bash -lc, which does not read ~/.bashrc.
        # A manual session starts interactive bash, which does, and that pip3
        # accepts --break-system-packages. /usr/bin/pip3 rejects the flag.
        pip_cmd = "bash -ic " + shlex.quote(
            f"cd {repo_folder_name} && command -v pip3 && pip3 --version && "
            "pip3 install --break-system-packages -r requirements.txt"
        )
    return [
        f"rm -rf {repo_folder_name}",
        f"git clone --recurse-submodules {repo} ",
        pip_cmd,
    ]


def prepare_host(data):
    ip_address = data["args_ip_address"]
    host_os = data["args_os"]

    try:
        client = connect_ssh(ip_address, host_os=host_os)
    except Exception as err:
        raise SystemExit("There was an issue connecting to remote host: {}".format(err))

    prepare_testing_repo("https://github.com/konveyor/kantra-cli-tests", host_os, client=client)


def prepare_testing_repo(repo="", host_os="", client=None):
    log_stage("Cloning test repository")
    repo_folder_name = get_repo_folder_name(repo)
    for cmd in prepare_testing_repo_commands(repo, repo_folder_name, host_os):
        run_command(cmd, client=client)
    home_dir = get_home_dir(client=client)
    env_file = assemble_env_file(home_dir, repo_folder_name, host_os)

    log_stage("Writing environment file")
    write_env_file(os.path.join(home_dir, repo_folder_name, '.env'), env_file, client=client)

def assemble_env_file(user_home, repo_folder_name, os_type):
    def get(key, default=""):
        return os.environ.get(key) or default

    binary_name = "mta-cli"
    os_key = (os_type or "").strip().lower()
    if os_key == "darwin":
        binary_name = "darwin-mta-cli"
    elif os_key == "windows":
        binary_name = "windows-mta-cli.exe"
    env = {
        "KANTRA_CLI_PATH": f"{user_home}/.kantra/{binary_name}",
        "REPORT_OUTPUT_PATH": f"{user_home}/reports",
        "PROJECT_PATH": f"{user_home}/{repo_folder_name}",
        "GIT_USERNAME": get("GIT_USERNAME", ""),
        "GIT_PASSWORD": get("GIT_PASSWORD", ""),
    }
    return env


if __name__ == "__main__":
    load_config()
    parser = argparse.ArgumentParser(
        description="Deploys and prepares MTA CLI either locally or remotely.")
    parser.add_argument('--ip_address', required=False,
                        help='Optional, IP address of target server where MTA CLI will be deployed')
    parser.add_argument('--os', required=False, help='Optional for remote deployment, OS of remote host (windows/linux/darwin)')

    args = parser.parse_args()
    prepare_host({"args_ip_address": args.ip_address,
                  "args_os": args.os})
