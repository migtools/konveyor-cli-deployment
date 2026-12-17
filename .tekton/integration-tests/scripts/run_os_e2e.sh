#!/usr/bin/env bash
set -euo pipefail
: "${WORK_DIR:?}" "${RESULT_DIR:?}" "${TARGET_OS:?}" "${INSTANCE_TYPE:?}"
: "${AWS_REGION:?}" "${SSH_USER:?}" "${SSH_KEY:?}" "${MTA_VERSION:?}"
AMI_ID="${AMI_ID:-}"
KEY_NAME="${KEY_NAME:-}"
if [[ -z "$AMI_ID" || -z "$KEY_NAME" ]]; then
  echo "ERROR: AMI_ID and KEY_NAME must be non-empty (IntegrationTestScenario params AMI_* / KEY_NAME)" >&2
  echo "TARGET_OS=${TARGET_OS} AMI_ID='${AMI_ID}' KEY_NAME='${KEY_NAME}'" >&2
  exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Full suite by default; ART known failures appended via art_pytest_excludes.sh.
TEST_COMMAND="${TEST_COMMAND:-pytest -s -v --junitxml=junit.xml}"
FAILURE_TTL_HOURS="${FAILURE_TTL_HOURS:-6}"
PLATFORM="${PLATFORM:-amd64}"
OUTCOME="FAILED"
INSTANCE_ID=""
PUBLIC_IP=""
KNOWN_HOSTS="$RESULT_DIR/known_hosts"
SSH_OPTS=(-o "UserKnownHostsFile=${KNOWN_HOSTS}" -o StrictHostKeyChecking=yes -i "$SSH_KEY")

cleanup() {
  # Recover ids written by provision_ec2.sh even if that script failed mid-way.
  if [[ -z "${INSTANCE_ID}" && -s "$RESULT_DIR/ec2/instance-id" ]]; then
    INSTANCE_ID="$(cat "$RESULT_DIR/ec2/instance-id")"
  fi
  if [[ -z "${HOST_ID:-}" && -s "$RESULT_DIR/ec2/host-id" ]]; then
    HOST_ID="$(cat "$RESULT_DIR/ec2/host-id")"
  fi
  if [[ -z "${PUBLIC_IP}" && -s "$RESULT_DIR/ec2/public-ip" ]]; then
    PUBLIC_IP="$(cat "$RESULT_DIR/ec2/public-ip")"
  fi
  # Best-effort report collection (even when pytest failed). Do not change OUTCOME on scp failure.
  if [[ -n "${PUBLIC_IP}" && -n "${SSH_USER}" && -n "${SSH_KEY}" && -s "${KNOWN_HOSTS}" ]]; then
    mkdir -p "$RESULT_DIR/reports"
    # Copy junit on its own. A missing htmlcov must not drop the report:
    # one scp of both sources fails the whole copy when htmlcov is absent.
    scp "${SSH_OPTS[@]}" \
      "${SSH_USER}@${PUBLIC_IP}:kantra-cli-tests/junit.xml" \
      "$RESULT_DIR/reports/junit.xml" \
      || echo "warn: junit.xml scp failed" >&2
    scp "${SSH_OPTS[@]}" -r \
      "${SSH_USER}@${PUBLIC_IP}:kantra-cli-tests/htmlcov" \
      "$RESULT_DIR/reports/" \
      || echo "warn: htmlcov scp failed" >&2
  fi
  if [[ -n "${INSTANCE_ID}" || -n "${HOST_ID:-}" ]]; then
    OUTCOME="$OUTCOME" INSTANCE_ID="${INSTANCE_ID}" HOST_ID="${HOST_ID:-}" AWS_REGION="$AWS_REGION" \
      FAILURE_TTL_HOURS="$FAILURE_TTL_HOURS" PIPELINE_RUN_NAME="${PIPELINE_RUN_NAME:-unknown}" \
      "$SCRIPT_DIR/cleanup_ec2.sh" || true
  fi
  echo -n "$OUTCOME" > "$RESULT_DIR/testStatus"
}
trap cleanup EXIT

# Linux RHEL AMIs can pull registry.stage.redhat.io. The macOS Podman machine
# cannot until registry-pull-secrets is installed. Check before allocating a host.
if [[ "$TARGET_OS" == "darwin" ]]; then
  # shellcheck source=darwin_registry_auth.sh
  source "$SCRIPT_DIR/darwin_registry_auth.sh"
  require_darwin_stage_registry_auth
fi

mkdir -p "$RESULT_DIR/reports" "$RESULT_DIR/ec2"
echo "Calling provision_ec2.sh for TARGET_OS=${TARGET_OS}..."
RESULT_DIR="$RESULT_DIR/ec2" AWS_REGION="$AWS_REGION" AMI_ID="$AMI_ID" INSTANCE_TYPE="$INSTANCE_TYPE" \
  KEY_NAME="$KEY_NAME" SECURITY_GROUP_ID="${SECURITY_GROUP_ID:-}" SUBNET_ID="${SUBNET_ID:-}" \
  TARGET_OS="$TARGET_OS" PIPELINE_RUN_NAME="${PIPELINE_RUN_NAME:-unknown}" \
  "$SCRIPT_DIR/provision_ec2.sh"
INSTANCE_ID="$(cat "$RESULT_DIR/ec2/instance-id")"
PUBLIC_IP="$(cat "$RESULT_DIR/ec2/public-ip")"
echo "Provisioned INSTANCE_ID=${INSTANCE_ID} PUBLIC_IP=${PUBLIC_IP}"

echo "Waiting for SSH on ${PUBLIC_IP} as ${SSH_USER}..."
PUBLIC_IP="$PUBLIC_IP" SSH_USER="$SSH_USER" SSH_KEY="$SSH_KEY" \
  KNOWN_HOSTS="$KNOWN_HOSTS" SSH_RETRIES="${SSH_RETRIES:-60}" SSH_RETRY_SLEEP="${SSH_RETRY_SLEEP:-10}" \
  "$SCRIPT_DIR/wait_for_ssh.sh"
echo "SSH is up; deploying CLI and running tests..."

# Lane-private deploy tree — avoid parallel lanes clobbering shared config.json ssh_user.
CLI_DEPLOY_DIR="$RESULT_DIR/cli-deploy"
rm -rf "$CLI_DEPLOY_DIR"
mkdir -p "$CLI_DEPLOY_DIR"
cp -a "$WORK_DIR/konveyor-cli-deployment/." "$CLI_DEPLOY_DIR/"
export CLI_DEPLOY_DIR
python3 - <<'PY'
import json, os
path = os.path.join(os.environ["CLI_DEPLOY_DIR"], "config.json")
with open(path) as f:
    cfg = json.load(f)
cfg["ssh_user"] = os.environ["SSH_USER"]
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PY

cd "$CLI_DEPLOY_DIR"
# Invoke via python3: Task image has no /usr/bin/python (ubi9/python-311).
# Pipeline uses FBC-native install (--build fbc): related-images from SNAPSHOT +
# CLI zip assembled on the VM from mta-cli image (no download.devel stage zip).
: "${FBC_IMAGE:?FBC_IMAGE required for --build fbc}"
mkdir -p "$RESULT_DIR/fbc"
RELATED_IMAGES="$RESULT_DIR/fbc/related-images.json"
"$SCRIPT_DIR/fetch_fbc_related_images.sh" "$FBC_IMAGE" "$RELATED_IMAGES"
python3 ./install_cli.py \
  --mta_version "$MTA_VERSION" \
  --build fbc \
  --image_output_file "$RELATED_IMAGES" \
  --os "$TARGET_OS" \
  --platform "$PLATFORM" \
  --ip_address "$PUBLIC_IP"

python3 ./prepare_remote_host.py --ip_address "$PUBLIC_IP" --os "$TARGET_OS"

ART_EXCLUDES="$(TARGET_OS="$TARGET_OS" "$SCRIPT_DIR/art_pytest_excludes.sh")"
# TEST_COMMAND is intentionally unquoted (pipeline-provided pytest argv).
# ART_EXCLUDES is pre-quoted by art_pytest_excludes.sh (printf %q).
# shellcheck disable=SC2086
test_cmd="cd kantra-cli-tests && ${TEST_COMMAND} ${ART_EXCLUDES}"
if [[ "$TARGET_OS" == "darwin" ]]; then
  test_cmd="$(darwin_user_shell "$test_cmd")"
fi
echo "Running tests: ${test_cmd}"
ssh "${SSH_OPTS[@]}" \
  "${SSH_USER}@${PUBLIC_IP}" "$test_cmd"

OUTCOME="PASSED"
