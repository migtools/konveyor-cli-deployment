#!/usr/bin/env bash
# Store this lane's JUnit XML in RootCoz without running AI.
#
# Same contract as `rootcoz --json submit --source file` (POST /submit,
# type=file, name, tags, labels). The task image is Python 3.11 and the
# rootcoz package needs Python 3.14, so this calls the API directly.
#
# Always exits 0. A missing secret, missing report, or RootCoz error must
# not change the lane's testStatus.
set -u

XML="${RESULT_DIR:-}/reports/junit.xml"
SERVER="${ROOTCOZ_SERVER:-}"
API_KEY="${ROOTCOZ_API_KEY:-}"

if [[ -z "$SERVER" || -z "$API_KEY" ]]; then
  echo "WARN: RootCoz upload skipped (set secret rootcoz-credentials keys url and api_key)"
  exit 0
fi
if [[ ! -s "$XML" ]]; then
  echo "WARN: RootCoz upload skipped (no junit.xml at ${XML})"
  exit 0
fi

export XML_PATH="$XML"
export ROOTCOZ_SERVER="$SERVER"
set +e
python3 - <<'PY'
import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.request

def token(value: str) -> str:
    text = re.sub(r"[^A-Za-z0-9_.-]+", "-", (value or "").strip())
    text = re.sub(r"-+", "-", text).strip("-").lower()
    return text or "unknown"

def present(value: str) -> str:
    return value.strip()

version = os.environ.get("MTA_VERSION", "")
target_os = os.environ.get("TARGET_OS", "")
platform = os.environ.get("PLATFORM", "")
pipeline_run = os.environ.get("PIPELINE_RUN_NAME", "")

name = "-".join(
    [
        "mta-cli-e2e",
        token(version),
        token(target_os),
        token(platform),
    ]
)
tags = [
    f"MTA_VERSION={present(version) or 'unknown'}",
    f"TARGET_OS={present(target_os) or 'unknown'}",
    f"PLATFORM={present(platform) or 'unknown'}",
    f"PIPELINE_RUN={present(pipeline_run) or 'unknown'}",
]
labels = ["mta-cli"]
if present(version):
    labels.append(f"mta-{token(version)}")
if present(target_os):
    labels.append(f"os-{token(target_os)}")
if present(platform):
    labels.append(f"arch-{token(platform)}")

server = os.environ["ROOTCOZ_SERVER"].rstrip("/")
body = {
    "type": "file",
    "name": name,
    "raw_xml": open(os.environ["XML_PATH"], encoding="utf-8").read(),
    "tags": tags,
    "labels": labels,
    "tests_repo_url": "https://github.com/konveyor/kantra-cli-tests",
}
headers = {
    "Authorization": "Bearer " + os.environ["ROOTCOZ_API_KEY"],
    "Content-Type": "application/json",
}
username = os.environ.get("ROOTCOZ_USERNAME", "mta-bot").strip()
if username:
    headers["Cookie"] = f"rootcoz_username={username}"

req = urllib.request.Request(
    server + "/submit",
    data=json.dumps(body).encode(),
    headers=headers,
    method="POST",
)
context = None
if os.environ.get("ROOTCOZ_NO_VERIFY_SSL", "true").strip().lower() in ("1", "true", "yes"):
    context = ssl._create_unverified_context()

try:
    with urllib.request.urlopen(req, timeout=120, context=context) as resp:
        raw = resp.read().decode()
        status = resp.status
except urllib.error.HTTPError as exc:
    detail = exc.read().decode(errors="replace")
    print(f"ERROR: RootCoz POST /submit returned HTTP {exc.code}: {detail}", file=sys.stderr)
    sys.exit(1)
except urllib.error.URLError as exc:
    print(f"ERROR: RootCoz POST /submit failed: {exc.reason}", file=sys.stderr)
    sys.exit(1)

if status < 200 or status >= 300:
    print(f"ERROR: RootCoz POST /submit returned HTTP {status}: {raw}", file=sys.stderr)
    sys.exit(1)

try:
    data = json.loads(raw)
except json.JSONDecodeError:
    print(f"ERROR: RootCoz POST /submit returned non-JSON: {raw[:500]}", file=sys.stderr)
    sys.exit(1)

job_id = str(data.get("job_id") or "").strip()
if not job_id:
    print("ERROR: RootCoz upload returned no job_id", file=sys.stderr)
    sys.exit(1)

print(f"RootCoz upload successful: {server}/results/{job_id}", flush=True)
PY
status=$?
set -e
if [[ "$status" -ne 0 ]]; then
  echo "RootCoz upload failed (exit ${status}); lane status unchanged" >&2
fi
exit 0
