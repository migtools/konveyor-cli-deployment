#!/usr/bin/env bash
# upload_rootcoz.sh stores JUnit XML via POST /submit (no AI) and never fails the lane.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/.tekton/integration-tests/scripts/upload_rootcoz.sh"
TASK="$ROOT/.tekton/tasks/run-os-e2e.yaml"

test -x "$SCRIPT"
grep -q 'name: ROOTCOZ_SERVER' "$TASK"
grep -q 'name: ROOTCOZ_API_KEY' "$TASK"
grep -q 'name: ROOTCOZ_USERNAME' "$TASK"
grep -q 'value: "mta-bot"' "$TASK"
grep -q 'name: ROOTCOZ_NO_VERIFY_SSL' "$TASK"
grep -q 'name: rootcoz-credentials' "$TASK"
grep -q 'key: url' "$TASK"
grep -q 'key: api_key' "$TASK"
grep -q 'optional: true' "$TASK"
grep -q 'upload_rootcoz.sh' "$TASK"
grep -q '/submit' "$SCRIPT"
if grep -q '/analyze' "$SCRIPT"; then
  echo "upload must not call /analyze" >&2
  exit 1
fi

skip_out="$(ROOTCOZ_SERVER= ROOTCOZ_API_KEY= RESULT_DIR=/tmp "$SCRIPT")"
[[ "$skip_out" == *"RootCoz upload skipped"* ]] || {
  echo "unset credentials must skip, got: $skip_out" >&2
  exit 1
}

empty="$(mktemp -d)"
mkdir -p "$empty/reports"
no_xml="$(ROOTCOZ_SERVER=https://rootcoz.example ROOTCOZ_API_KEY=secret RESULT_DIR="$empty" "$SCRIPT")"
[[ "$no_xml" == *"no junit.xml"* ]] || {
  echo "missing xml must skip, got: $no_xml" >&2
  exit 1
}

work="$(mktemp -d)"
mkdir -p "$work/reports"
printf '<testsuite name="lane"><testcase name="t"/></testsuite>' > "$work/reports/junit.xml"
req="$work/request.txt"
portf="$work/port"
python3 - "$req" "$portf" <<'PY' &
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

req_path, port_path = sys.argv[1], sys.argv[2]

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(size)
        with open(req_path, "w", encoding="utf-8") as fh:
            fh.write(self.path + "\n")
            fh.write(self.headers.get("Authorization", "") + "\n")
            fh.write(self.headers.get("Cookie", "") + "\n")
            fh.write(body.decode())
        if self.headers.get("Authorization") == "Bearer fail-key":
            payload = b"nope"
            self.send_response(500)
        else:
            payload = b'{"job_id":"job-1","status":"pending"}'
            self.send_response(202)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, fmt, *args):
        return

server = HTTPServer(("127.0.0.1", 0), Handler)
with open(port_path, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
server_pid=$!
cleanup() {
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
  rm -rf "$work" "$empty" "${LANE_HARNESS_DIR:-}"
}
trap cleanup EXIT

for _ in 1 2 3 4 5 6 7 8 9 10; do
  [[ -s "$portf" ]] && break
  sleep 0.1
done
port="$(cat "$portf")"
[[ -n "$port" ]]

posted="$(
  ROOTCOZ_SERVER="http://127.0.0.1:${port}" \
  ROOTCOZ_API_KEY='test-key' \
  ROOTCOZ_NO_VERIFY_SSL=true \
  RESULT_DIR="$work" \
  TARGET_OS=linux \
  PLATFORM=amd64 \
  MTA_VERSION=8.3.1 \
  PIPELINE_RUN_NAME=cli-e2e-1 \
  "$SCRIPT"
)"
[[ "$posted" == *"RootCoz upload successful: http://127.0.0.1:${port}/results/job-1"* ]] || {
  echo "expected results link, got: $posted" >&2
  exit 1
}
python3 - "$req" <<'PY'
import json, sys
path, auth, cookie, raw = open(sys.argv[1], encoding="utf-8").read().split("\n", 3)
assert path == "/submit", path
assert auth == "Bearer test-key", auth
assert cookie == "rootcoz_username=mta-bot", cookie
body = json.loads(raw)
assert body["type"] == "file"
assert body["name"] == "mta-cli-e2e-8.3.1-linux-amd64"
assert body["raw_xml"].startswith("<testsuite")
assert body["tags"] == [
    "MTA_VERSION=8.3.1",
    "TARGET_OS=linux",
    "PLATFORM=amd64",
    "PIPELINE_RUN=cli-e2e-1",
]
assert body["labels"] == ["mta-cli", "mta-8.3.1", "os-linux", "arch-amd64"]
assert body["tests_repo_url"] == "https://github.com/konveyor/kantra-cli-tests"
assert "ai_provider" not in body
PY

rm -f "$req"
fail_out="$(
  ROOTCOZ_SERVER="http://127.0.0.1:${port}" \
  ROOTCOZ_API_KEY='fail-key' \
  RESULT_DIR="$work" \
  TARGET_OS=windows \
  PLATFORM=amd64 \
  MTA_VERSION= \
  PIPELINE_RUN_NAME=unknown \
  "$SCRIPT" 2>&1
)" || {
  echo "HTTP error must not fail the script" >&2
  exit 1
}
[[ "$fail_out" == *"RootCoz upload failed"* ]] || {
  echo "HTTP error must log failure, got: $fail_out" >&2
  exit 1
}

# Passing and failing lanes must both reach upload. set +e does not disable
# ERR, and the trap exits the step, so a bare non-zero run_os_e2e.sh skips it.
# htmlcov must be a separate scp: one missing directory drops junit.xml too.
RUN_OS="$ROOT/.tekton/integration-tests/scripts/run_os_e2e.sh"
LANE_HARNESS_DIR="$(mktemp -d)"
export LANE_HARNESS_DIR
python3 - "$TASK" "$RUN_OS" <<'PY'
import os
import pathlib
import stat
import subprocess
import sys

task_path, run_os_path = sys.argv[1], sys.argv[2]
task_lines = pathlib.Path(task_path).read_text().splitlines()
start = next(i for i, line in enumerate(task_lines) if line.strip() == "script: |") + 1
body = []
for line in task_lines[start:]:
    if line.strip() and not line.startswith("        "):
        break
    body.append(line[8:] if line.startswith("        ") else "")

trap = next(
    (line for line in body if line.startswith("trap ") and "run-os-e2e failed" in line),
    None,
)
tail_at = next((i for i, line in enumerate(body) if line.strip() == "set +e"), None)
if trap is None or tail_at is None:
    print("task script has no ERR trap or set +e lane block", file=sys.stderr)
    sys.exit(1)
tail = "\n".join(body[tail_at:])
replacements = {
    "/workspace/konveyor-cli-deployment/.tekton/integration-tests/scripts/run_os_e2e.sh": '"$LANE"',
    "/workspace/konveyor-cli-deployment/.tekton/integration-tests/scripts/upload_rootcoz.sh": '"$UPLOAD"',
    "$(results.testStatus.path)": '"$RESULT_PATH"',
}
for old, new in replacements.items():
    trap = trap.replace(old, new)
    tail = tail.replace(old, new)

root = pathlib.Path(os.environ["LANE_HARNESS_DIR"])

def run_lane(rc: int) -> None:
    case = root / f"rc{rc}"
    case.mkdir()
    result_dir = case / "results"
    result_dir.mkdir()
    marker = case / "uploaded"
    lane = case / "lane.sh"
    upload = case / "upload.sh"
    harness = case / "harness.sh"
    lane.write_text(
        "#!/bin/bash\n"
        "echo -n \"${LANE_WORD}\" > \"$RESULT_DIR/testStatus\"\n"
        "exit \"${LANE_RC}\"\n"
    )
    upload.write_text("#!/bin/bash\necho uploaded > \"$MARKER\"\nexit 0\n")
    harness.write_text(
        "#!/bin/bash\n"
        "set -euo pipefail\n"
        "export RESULT_DIR LANE UPLOAD MARKER RESULT_PATH LANE_RC LANE_WORD\n"
        "write_failed() {\n"
        "  echo -n \"FAILED\" > \"$RESULT_DIR/testStatus\"\n"
        "  cp \"$RESULT_DIR/testStatus\" \"$RESULT_PATH\" || true\n"
        "}\n"
        f"{trap}\n"
        f"{tail}\n"
    )
    for path in (lane, upload, harness):
        path.chmod(path.stat().st_mode | stat.S_IEXEC)
    env = os.environ.copy()
    env.update(
        RESULT_DIR=str(result_dir),
        RESULT_PATH=str(case / "task-result"),
        LANE=str(lane),
        UPLOAD=str(upload),
        MARKER=str(marker),
        LANE_RC=str(rc),
        LANE_WORD="PASSED" if rc == 0 else "FAILED",
    )
    proc = subprocess.run(
        ["bash", str(harness)],
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    label = "passing" if rc == 0 else "failing"
    if proc.returncode != 0:
        print(
            f"{label} lane step exited {proc.returncode}; upload must not fail the step\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}",
            file=sys.stderr,
        )
        sys.exit(1)
    if not marker.is_file():
        print(
            f"{label} lane did not upload to RootCoz\nstdout:\n{proc.stdout}\nstderr:\n{proc.stderr}",
            file=sys.stderr,
        )
        sys.exit(1)

run_lane(0)
run_lane(1)

text = pathlib.Path(run_os_path).read_text().splitlines()
commands = []
buf = []
for line in text:
    stripped = line.strip()
    if buf or stripped.startswith("scp "):
        buf.append(line)
        if not line.rstrip().endswith("\\"):
            commands.append("\n".join(buf))
            buf = []
junit = [cmd for cmd in commands if "junit.xml" in cmd]
htmlcov = [cmd for cmd in commands if "htmlcov" in cmd]
if not junit or not htmlcov or junit[0] == htmlcov[0]:
    print(
        "junit.xml must be copied with its own scp; a missing htmlcov drops the report",
        file=sys.stderr,
    )
    sys.exit(1)
PY

echo "OK"
