#!/usr/bin/env bash
set -euo pipefail
: "${AWS_REGION:?}" "${OUTCOME:?}"
INSTANCE_ID="${INSTANCE_ID:-}"
HOST_ID="${HOST_ID:-}"
if [[ -z "$INSTANCE_ID" && -z "$HOST_ID" ]]; then
  echo "ERROR: INSTANCE_ID or HOST_ID is required" >&2
  exit 1
fi
FAILURE_TTL_HOURS="${FAILURE_TTL_HOURS:-24}"
if ! [[ "$FAILURE_TTL_HOURS" =~ ^[0-9]+$ ]]; then
  echo "warn: invalid FAILURE_TTL_HOURS='$FAILURE_TTL_HOURS'; using 24" >&2
  FAILURE_TTL_HOURS=24
fi
PIPELINE_RUN_NAME="${PIPELINE_RUN_NAME:-unknown}"

ttl_stamp() {
  local hours="$1"
  date -u -d "+${hours} hours" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -v+"${hours}"H +%Y-%m-%dT%H:%M:%SZ
}

# Mac hosts stay allocated. The next Darwin lane reuses the host and launches
# a new instance. Releasing the host would force another 24-hour allocation.
keep_host_for_reuse() {
  [[ -z "$HOST_ID" ]] && return 0
  echo "Left dedicated host $HOST_ID allocated for reuse"
}

if [[ "$OUTCOME" == "PASSED" ]]; then
  if [[ -n "$INSTANCE_ID" ]]; then
    aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "$INSTANCE_ID"
    echo "Terminated $INSTANCE_ID"
  fi
  keep_host_for_reuse
  exit 0
fi

# A failed Mac lane keeps the instance, so the host has to stay with it.
if [[ -n "$INSTANCE_ID" ]]; then
  TTL="$(ttl_stamp "$FAILURE_TTL_HOURS")"
  # Prefer TTL tags for debug; if IAM lacks ec2:CreateTags, terminate so VMs do not leak.
  if aws ec2 create-tags --region "$AWS_REGION" --resources "$INSTANCE_ID" --tags \
    "Key=mta-cli-e2e,Value=true" \
    "Key=mta-cli-e2e-pipeline-run,Value=${PIPELINE_RUN_NAME}" \
    "Key=ttl-delete-after,Value=${TTL}"; then
    echo "Left $INSTANCE_ID running; ttl-delete-after=$TTL"
    keep_host_for_reuse
    exit 0
  fi
  echo "warn: CreateTags denied; terminating $INSTANCE_ID instead (grant ec2:CreateTags to keep failed VMs)" >&2
  aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "$INSTANCE_ID"
  echo "Terminated $INSTANCE_ID"
fi
keep_host_for_reuse
