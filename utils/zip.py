import logging
import os
import re
import zipfile

import config
from utils.utils import convert_to_json, clear_folder, run_command, get_os_platform, log_stage


def get_zip_folder_name(image_list):
    """
    Gets folder name where dependency zip should be located. Name depends on version.
    :param image_list: List of images to be parsed
    :return: String containing folder name
    """
    if isinstance(image_list, str):
        image_list = convert_to_json(image_list)

    for item in image_list["related_images"]:
        for key, value in item.items():
            if "mta-cli-rhel9" in key:
                _, major, minor = value["nvr"].rsplit("-", 2)
                return f"MTA-{major}-{minor}"
    return None


def get_zip_name(version="upstream", os_name=None, machine=None):
    """
    Gets ZIP filename according to OS and CPU type
    :param os_name: Name of the OS: Linux, Windows or Darwin
    :param machine: amd64 or arm64
    :param version: MTA version, for example 7.2.0 or 7.1.1
    :return: String containing file name
    """
    if not os_name and not machine:
        os_name, machine = get_os_platform()

    if version != "upstream":
        zip_name = f"mta-{version}-cli-{os_name}-{machine}.zip"
        logging.info(f"Expecting {zip_name} to be available...")
    else:
        zip_name = f"kantra.{os_name}.{machine}.zip"
        logging.info(f"Expecting {zip_name} to be available...")

    return zip_name


EXECUTABLE_BINARIES = ("mta-cli", "kantra", "java-external-provider")


def _make_binaries_executable(target_path, client=None):
    """
    Sets the executable bit on CLI binaries after unpack on Linux/macOS,
    but only for files that actually exist.
    """
    if client:
        os_name = run_command("uname -s", client=client)[0].strip().lower()
    else:
        os_name, _ = get_os_platform()

    if os_name not in ("linux", "darwin"):
        return

    for name in EXECUTABLE_BINARIES:
        binary_path = os.path.join(target_path, name)
        if client:
            out, _ = run_command(f"test -f {binary_path} && echo exists", fail_on_failure=False, client=client)
            exists = "exists" in out
        else:
            exists = os.path.exists(binary_path)

        if not exists:
            logging.warning(f"Skipping chmod, file not found: {binary_path}")
            continue

        logging.info(f"Setting executable permissions: chmod +x {binary_path}")
        run_command(f"chmod +x {binary_path}", client=client)


def unpack_remote_zip(remote_zip, target_path, client):
    """Unpack a zip that already exists on the remote host (no sftp upload)."""
    log_stage("Unpacking CLI")
    if not client:
        raise SystemExit("unpack_remote_zip requires an SSH client")
    from utils.utils import _is_windows_ssh

    logging.info(f"Clearing target path: {target_path}")
    if _is_windows_ssh(client):
        # Expand-Archive requires an empty/missing destination differently; recreate dir.
        ps = (
            f"Remove-Item -LiteralPath '{target_path}' -Recurse -Force -ErrorAction SilentlyContinue; "
            f"New-Item -ItemType Directory -Force -Path '{target_path}' | Out-Null; "
            f"Expand-Archive -LiteralPath '{remote_zip}' -DestinationPath '{target_path}' -Force; "
            f"Remove-Item -LiteralPath '{remote_zip}' -Force -ErrorAction SilentlyContinue"
        )
        logging.info(f"Unpacking remote zip {remote_zip} to {target_path} (Expand-Archive)")
        run_command(f"powershell -NoProfile -Command \"{ps}\"", client=client)
    else:
        run_command(f"rm -rf {target_path}/*", client=client)
        logging.info(f"Unpacking remote zip {remote_zip} to {target_path}")
        run_command(f"unzip -o {remote_zip} -d {target_path}", client=client)
        run_command(f"rm -f {remote_zip}", client=client, fail_on_failure=False)
        _make_binaries_executable(target_path, client=client)
    logging.info(f"Remote zip {remote_zip} unpacked successfully to {target_path}")


def unpack_zip(zip_file, target_path, client=None):
    """
    Unpacks a ZIP file into the specified target directory.
    On Linux and macOS, also sets the executable bit on mta-cli and java-external-provider.
    :param zip_file: Path to the ZIP file to be unpacked.
    :param target_path: Directory where the contents of the ZIP file will be extracted.
    :param client: Paramiko SSH client (optional)
    """
    log_stage("Unpacking CLI")
    if not client:
        clear_folder(target_path)

        with zipfile.ZipFile(zip_file, "r") as zip_ref:
            try:
                zip_ref.extractall(target_path)
                logging.info(f"Zip {zip_file} unpacked successfully to {target_path}")
                _make_binaries_executable(target_path)
            except Exception as err:
                raise SystemExit("There was an issue with unpacking zip file: {}".format(err))
    else:
        try:
            if not os.path.isfile(zip_file):
                raise FileNotFoundError(
                    f"Local CLI zip not found: {zip_file}. "
                    f"Download likely failed earlier (check stage/GA URL for this version)."
                )
            remote_home_dir = run_command("pwd", client=client)[0].strip()
            remote_zip = os.path.join(remote_home_dir, os.path.basename(zip_file))
            logging.info(f"Local zip path: {zip_file} ({os.path.getsize(zip_file)} bytes)")
            logging.info(f"Remote zip path: {remote_zip}")
            sftp = client.open_sftp()
            sftp.put(zip_file, remote_zip)

            # Cleanup folder on remote host
            logging.info(f"Clearing target path: {target_path}")
            # run_command_ssh(client, f"rm -rf {target_path}/*")
            run_command( f"rm -rf {target_path}/*", client=client)[0]

            # Unpacking zip on remote host
            logging.info(f"Unpacking {remote_zip} to {target_path} on remote host")
            run_command(f"unzip -o {remote_zip} -d {target_path}", client=client)

            logging.info(f"Zip {zip_file} unpacked successfully to {target_path} on remote host")
            _make_binaries_executable(target_path, client=client)

            # Cleaning up archive
            run_command(f"rm -f {remote_zip}", client)

        except Exception as err:
            logging.error("Remote unpack failed:")
            raise SystemExit("{}".format(err))


def generate_zip(version, build):
    """Generates zip with dependencies for local run"""
    log_stage("Assembling binary")
    extract_binary_command = f"{config.MISC_DOWNSTREAM_PATH}{config.EXTRACT_BINARY} {config.BUNDLE}{version}-{build} {config.NO_BREW}"
    run_command(extract_binary_command)


def generate_konflux_zip(image_url):
    """Generates zip with dependencies for local run and returns the output path.
    Runs from MISC_DOWNSTREAM_PATH so mta-cli-extracted is created there, not in CWD."""
    log_stage("Assembling binary")
    # Use os.path.join for safety; run from misc-downstream so output dir is created there
    binary_path = os.path.join(config.MISC_DOWNSTREAM_PATH, config.EXTRACT_BINARY_KONFLUX)
    extract_binary_command = f"cd {config.MISC_DOWNSTREAM_PATH} && {binary_path} {image_url}"

    stdout, stderr = run_command(extract_binary_command)

    # Check for success marker in stdout
    if "success" in stdout.lower():
        match = re.search(r"Success! Output in:\s*(.*)", stdout)
        if match:
            # .group(1) extracts the actual path string, .strip() removes \n
            output_path = match.group(1).strip()
            logging.info(f"Binary extraction successful. Path: {output_path}")
            return output_path
        else:
            logging.error("Success marker found, but failed to parse output path.")

    # Log stderr if it exists, even if we don't return None immediately
    if stderr:
        logging.warning(f"Extraction command generated stderr: {stderr}")

    return None