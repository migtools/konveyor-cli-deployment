#!/usr/bin/env bash
# Linux/Windows: run-instances with a sized root volume.
# Darwin/Mac: same dedicated-host flow as Jenkins create_vm.sh. An available
# host of this instance type is reused and the Mac VM is launched from scratch.
# A new host is allocated only when none is available. The default AWS waiter
# gives up at 10 minutes, so Mac boot is polled for 30.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
: "${AWS_REGION:?}" "${AMI_ID:?}" "${INSTANCE_TYPE:?}" "${KEY_NAME:?}"
: "${RESULT_DIR:?}"
SECURITY_GROUP_ID="${SECURITY_GROUP_ID:-}"
SUBNET_ID="${SUBNET_ID:-}"
# Root EBS size in GiB (instance type does not control disk). Never shrink below AMI snapshot.
# Unused for Mac: create_vm.sh does not override the Mac root volume.
ROOT_VOLUME_GB="${ROOT_VOLUME_GB:-100}"

if [[ -z "$AMI_ID" || -z "$KEY_NAME" ]]; then
  echo "ERROR: AMI_ID and KEY_NAME must be non-empty (set AMI_* and KEY_NAME on the IntegrationTestScenario)" >&2
  echo "AMI_ID='${AMI_ID}' KEY_NAME='${KEY_NAME}' AWS_REGION='${AWS_REGION}'" >&2
  exit 1
fi

IS_MAC=false
if [[ "${TARGET_OS:-}" == "darwin" || "$INSTANCE_TYPE" == mac* ]]; then
  IS_MAC=true
fi

# Return the host id on stdout. Logs go to stderr so callers can capture the id.
allocate_new_host() {
  local availability_zone="$1"
  local response host_id err_file
  err_file="$(mktemp)"
  if response="$(aws ec2 allocate-hosts \
      --region "$AWS_REGION" \
      --availability-zone "$availability_zone" \
      --auto-placement off \
      --host-recovery off \
      --host-maintenance off \
      --quantity 1 \
      --instance-type "$INSTANCE_TYPE" \
      --tag-specifications "ResourceType=dedicated-host,Tags=[{Key=Name,Value=mta-cli-e2e-darwin},{Key=mta-cli-e2e,Value=true},{Key=mta-cli-e2e-pipeline-run,Value=${PIPELINE_RUN_NAME:-unknown}}]" \
      --output json 2>"$err_file")"; then
    rm -f "$err_file"
    host_id="$(printf '%s' "$response" | python3 -c 'import json,sys; print((json.load(sys.stdin).get("HostIds") or [""])[0])')"
    if [[ -n "$host_id" ]]; then
      printf '%s\n' "$host_id"
      return 0
    fi
    echo "AWS returned no host ID for ${availability_zone}: ${response}" >&2
    return 2
  fi
  response="$(cat "$err_file")"
  rm -f "$err_file"
  printf '%s\n' "$response" >&2
  case "$response" in
    *InsufficientHostCapacity*)
      return 1
      ;;
    *InvalidParameterCombination*|*UnsupportedHostConfiguration*|*UnsupportedOperation*)
      return 3
      ;;
    *)
      return 2
      ;;
  esac
}

# Preferred AZ first. A pinned subnet cannot move to another AZ.
# With no subnet, start at AVAILABILITY_ZONE (Jenkins default us-east-1b),
# then every other AZ that offers this instance type.
get_candidate_availability_zones() {
  local offered_zone preferred
  if [[ -n "$SUBNET_ID" ]]; then
    preferred="$(aws ec2 describe-subnets --region "$AWS_REGION" --subnet-ids "$SUBNET_ID" \
      --query 'Subnets[0].AvailabilityZone' --output text)"
    if [[ -z "$preferred" || "$preferred" == "None" ]]; then
      echo "ERROR: could not resolve Availability Zone for subnet ${SUBNET_ID}" >&2
      return 1
    fi
    printf '%s\n' "$preferred"
    return 0
  fi
  preferred="${AVAILABILITY_ZONE:-us-east-1b}"
  printf '%s\n' "$preferred"
  while read -r offered_zone; do
    [[ -z "$offered_zone" || "$offered_zone" == "$preferred" || "$offered_zone" == "None" ]] && continue
    printf '%s\n' "$offered_zone"
  done < <(aws ec2 describe-instance-type-offerings \
    --region "$AWS_REGION" \
    --location-type availability-zone \
    --filters "Name=instance-type,Values=${INSTANCE_TYPE}" \
    --query 'InstanceTypeOfferings[].Location' \
    --output text | tr '\t' '\n' | sort -u)
}

allocate_host_with_az_fallback() {
  local availability_zone candidate_zones allocation_status host_id
  candidate_zones="$(get_candidate_availability_zones)"
  while read -r availability_zone; do
    [[ -z "$availability_zone" ]] && continue
    echo "Trying to allocate ${INSTANCE_TYPE} host in ${availability_zone}..." >&2
    if host_id="$(allocate_new_host "$availability_zone")"; then
      echo "Allocated host ID: ${host_id} in ${availability_zone}" >&2
      printf '%s\n' "$host_id"
      return 0
    else
      allocation_status=$?
      if [[ "$allocation_status" -eq 2 ]]; then
        echo "Host allocation failed with a non-retryable error; stopping AZ fallback." >&2
        return 1
      elif [[ "$allocation_status" -eq 3 ]]; then
        echo "The ${INSTANCE_TYPE} host configuration is not supported in ${availability_zone}; trying the next AZ." >&2
        continue
      fi
    fi
    echo "No capacity for ${INSTANCE_TYPE} in ${availability_zone}; trying the next AZ." >&2
  done <<< "$candidate_zones"
  echo "Unable to allocate a ${INSTANCE_TYPE} dedicated host in any candidate AZ: $(tr '\n' ' ' <<< "$candidate_zones")" >&2
  return 1
}

# stdout: host_id<TAB>ready|drain|wait<TAB>instance-ids  — empty and status 1 when none.
# A host with a pending/running VM is not selected.
find_reusable_host() {
  local azs_line hosts_json ids states_json selection
  azs_line="$(get_candidate_availability_zones)"
  hosts_json="$(aws ec2 describe-hosts \
    --region "$AWS_REGION" \
    --filter "Name=state,Values=available" "Name=instance-type,Values=${INSTANCE_TYPE}" \
    --output json)"
  ids="$(printf '%s' "$hosts_json" | python3 -c '
import json, sys
payload = json.load(sys.stdin)
ids = []
for host in payload.get("Hosts") or []:
    for inst in host.get("Instances") or []:
        iid = str(inst.get("InstanceId") or "").strip()
        if iid:
            ids.append(iid)
print(" ".join(ids))
')"
  states_json='{}'
  if [[ -n "${ids// }" ]]; then
    # shellcheck disable=SC2086
    states_json="$(aws ec2 describe-instances --region "$AWS_REGION" --instance-ids $ids --output json | python3 -c '
import json, sys
payload = json.load(sys.stdin)
out = {}
for reservation in payload.get("Reservations") or []:
    for inst in reservation.get("Instances") or []:
        iid = inst.get("InstanceId")
        if iid:
            out[iid] = ((inst.get("State") or {}).get("Name") or "")
json.dump(out, sys.stdout)
')"
  fi
  # shellcheck disable=SC2086
  selection="$(printf '%s' "$hosts_json" | INSTANCE_STATES_JSON="$states_json" EXCLUDED_HOST_IDS="${EXCLUDED_HOST_IDS:-}" \
    python3 "$SCRIPT_DIR/select_mac_host.py" "$INSTANCE_TYPE" $azs_line)"
  [[ -n "$selection" ]] || return 1
  printf '%s\n' "$selection"
}

# A stopped VM may be replaced. Anything else (running, pending, stopping) must be left alone.
instances_are_idle() {
  local ids="$1"
  local -a id_array=()
  local id state
  IFS=',' read -r -a id_array <<< "$ids"
  for id in "${id_array[@]}"; do
    [[ -z "$id" ]] && continue
    state="$(aws ec2 describe-instances \
      --region "$AWS_REGION" \
      --instance-ids "$id" \
      --query 'Reservations[0].Instances[0].State.Name' \
      --output text 2>/dev/null || true)"
    case "$state" in
      stopped|terminated|None|"") ;;
      *)
        echo "Instance ${id} on the candidate host is ${state}; not replacing it." >&2
        return 1
        ;;
    esac
  done
}

drain_mac_instances() {
  local ids="$1"
  local -a id_array=()
  local attempt state pending id
  IFS=',' read -r -a id_array <<< "$ids"
  aws ec2 terminate-instances --region "$AWS_REGION" --instance-ids "${id_array[@]}" >/dev/null
  for ((attempt = 1; attempt <= 120; attempt++)); do
    pending=0
    for id in "${id_array[@]}"; do
      [[ -z "$id" ]] && continue
      state="$(aws ec2 describe-instances \
        --region "$AWS_REGION" \
        --instance-ids "$id" \
        --query 'Reservations[0].Instances[0].State.Name' \
        --output text 2>/dev/null || true)"
      if [[ -n "$state" && "$state" != "terminated" && "$state" != "None" ]]; then
        pending=1
      fi
    done
    if [[ "$pending" -eq 0 ]]; then
      return 0
    fi
    echo "Waiting for ${ids} to terminate (${attempt}/120)..." >&2
    sleep 15
  done
  echo "Instances ${ids} did not terminate within 30 minutes." >&2
  return 1
}

wait_for_host_capacity() {
  local host_id="$1"
  local attempt slots
  for ((attempt = 1; attempt <= 40; attempt++)); do
    slots="$(aws ec2 describe-hosts \
      --region "$AWS_REGION" \
      --host-ids "$host_id" \
      --query 'Hosts[0].AvailableCapacity.AvailableInstanceCapacity[0].AvailableCapacity' \
      --output text 2>/dev/null || true)"
    if [[ "$slots" =~ ^[0-9]+$ ]] && (( slots >= 1 )); then
      return 0
    fi
    echo "Host ${host_id} available capacity is ${slots:-unknown}; waiting (${attempt}/40)..." >&2
    sleep 15
  done
  echo "Host ${host_id} did not free an instance slot." >&2
  return 1
}

# stdout: reused|allocated <TAB> host id.
# Reuse a host whose Mac VM is absent or stopped. Never replace a running one.
reuse_or_allocate_host() {
  local exclude="${EXCLUDED_HOST_IDS:-}"
  local selection host_id mode instance_ids attempt
  for ((attempt = 1; attempt <= 8; attempt++)); do
    if selection="$(EXCLUDED_HOST_IDS="$exclude" find_reusable_host)"; then
      IFS=$'\t' read -r host_id mode instance_ids <<< "$selection"
      if [[ "$mode" == "drain" && -n "$instance_ids" ]]; then
        if ! instances_are_idle "$instance_ids"; then
          echo "Host ${host_id} has a running Mac VM; leaving it in place." >&2
          exclude="${exclude},${host_id}"
          continue
        fi
        echo "Dedicated host ${host_id} Mac VM is idle (${instance_ids}); replacing it." >&2
        drain_mac_instances "$instance_ids"
        wait_for_host_capacity "$host_id"
      elif [[ "$mode" == "wait" ]]; then
        echo "Host ${host_id} VM is already gone; waiting for the slot to free." >&2
        wait_for_host_capacity "$host_id"
      fi
      aws ec2 create-tags --region "$AWS_REGION" --resources "$host_id" --tags \
        "Key=Name,Value=mta-cli-e2e-darwin" \
        "Key=mta-cli-e2e,Value=true" \
        "Key=mta-cli-e2e-pipeline-run,Value=${PIPELINE_RUN_NAME:-unknown}" \
        || echo "warn: could not tag reused host ${host_id}" >&2
      echo "Reusing dedicated host ${host_id}" >&2
      printf 'reused\t%s\n' "$host_id"
      return 0
    fi
    break
  done
  echo "No reusable ${INSTANCE_TYPE} host with an idle or absent VM; allocating a new one." >&2
  # A failing command substitution in an assignment does not trip set -e.
  if ! host_id="$(allocate_host_with_az_fallback)"; then
    return 1
  fi
  if [[ -z "$host_id" ]]; then
    echo "ERROR: host allocation returned an empty id" >&2
    return 1
  fi
  printf 'allocated\t%s\n' "$host_id"
}

# Mac instances can take up to 20 minutes to boot. The default AWS CLI
# waiter stops at 10 minutes, so poll for 30 (120 x 15s), matching create_vm.sh.
wait_for_mac_instance_running() {
  local instance_id="$1"
  local attempt state
  for ((attempt = 1; attempt <= 120; attempt++)); do
    state="$(aws ec2 describe-instances \
      --instance-ids "$instance_id" \
      --region "$AWS_REGION" \
      --query 'Reservations[0].Instances[0].State.Name' \
      --output text 2>/dev/null || true)"
    if [[ "$state" == "running" ]]; then
      return 0
    fi
    echo "Instance ${instance_id} state is ${state:-unknown}; waiting (${attempt}/120)..." >&2
    sleep 15
  done
  echo "Instance ${instance_id} did not reach running state within 30 minutes." >&2
  return 1
}

wait_for_mac_instance_status() {
  local instance_id="$1"
  local attempt status system_status
  for ((attempt = 1; attempt <= 120; attempt++)); do
    read -r status system_status <<< "$(aws ec2 describe-instance-status \
      --instance-ids "$instance_id" \
      --region "$AWS_REGION" \
      --include-all-instances \
      --query 'InstanceStatuses[0].[InstanceStatus.Status,SystemStatus.Status]' \
      --output text 2>/dev/null || true)"
    if [[ "$status" == "ok" && "$system_status" == "ok" ]]; then
      return 0
    fi
    echo "Instance ${instance_id} status is ${status:-unknown}/${system_status:-unknown}; waiting (${attempt}/120)..." >&2
    sleep 15
  done
  echo "Instance ${instance_id} did not pass status checks within 30 minutes." >&2
  return 1
}

mkdir -p "$RESULT_DIR"
HOST_ID=""
ROOT_DEVICE=""
EFFECTIVE_ROOT_GB=""
HOST_ORIGIN=""
MAC_EXCLUDE=""
if [[ "$IS_MAC" == true ]]; then
  echo "VM type is mac (${TARGET_OS:-}/${INSTANCE_TYPE}); looking for a host with no running Mac VM..."
  for ((MAC_ATTEMPT = 1; MAC_ATTEMPT <= 5; MAC_ATTEMPT++)); do
    if ! selection="$(EXCLUDED_HOST_IDS="$MAC_EXCLUDE" reuse_or_allocate_host)"; then
      echo "ERROR: no Mac dedicated host available" >&2
      exit 1
    fi
    IFS=$'\t' read -r HOST_ORIGIN HOST_ID <<< "$selection"
    if [[ -z "$HOST_ID" ]]; then
      echo "ERROR: Mac host id is empty" >&2
      exit 1
    fi
    # Persist before run-instances so cleanup can see the host if launch fails.
    echo -n "$HOST_ID" > "$RESULT_DIR/host-id"
    ARGS=(
      ec2 run-instances
      --region "$AWS_REGION"
      --image-id "$AMI_ID"
      --instance-type "$INSTANCE_TYPE"
      --key-name "$KEY_NAME"
      --count 1
      --placement "HostId=${HOST_ID}"
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=mta-cli-e2e},{Key=mta-cli-e2e,Value=true},{Key=mta-cli-e2e-pipeline-run,Value=${PIPELINE_RUN_NAME:-unknown}},{Key=instance_type,Value=${INSTANCE_TYPE}}]"
      --query 'Instances[0].InstanceId'
      --output text
    )
    [[ -n "$SECURITY_GROUP_ID" ]] && ARGS+=(--security-group-ids "$SECURITY_GROUP_ID")
    [[ -n "$SUBNET_ID" ]] && ARGS+=(--subnet-id "$SUBNET_ID")
    echo "Provisioning EC2: region=${AWS_REGION} ami=${AMI_ID} type=${INSTANCE_TYPE} key=${KEY_NAME} sg=${SECURITY_GROUP_ID:-default} subnet=${SUBNET_ID:-default} host=${HOST_ID}"
    LAUNCH_ERROR="$(mktemp)"
    set +e
    INSTANCE_ID="$(aws "${ARGS[@]}" 2>"$LAUNCH_ERROR")"
    LAUNCH_RC=$?
    set -e
    if [[ "$LAUNCH_RC" -eq 0 && -n "$INSTANCE_ID" && "$INSTANCE_ID" != "None" ]]; then
      rm -f "$LAUNCH_ERROR"
      break
    fi
    cat "$LAUNCH_ERROR" >&2
    if [[ "$HOST_ORIGIN" == "reused" ]] && grep -q 'InsufficientCapacityOnHost' "$LAUNCH_ERROR"; then
      echo "Host ${HOST_ID} was taken by another pipeline; leaving its Mac VM in place." >&2
      rm -f "$LAUNCH_ERROR"
      MAC_EXCLUDE="${MAC_EXCLUDE},${HOST_ID}"
      continue
    fi
    rm -f "$LAUNCH_ERROR"
    exit "$LAUNCH_RC"
  done
  if [[ -z "${INSTANCE_ID:-}" || "$INSTANCE_ID" == "None" ]]; then
    echo "ERROR: could not launch a Mac VM without replacing a running one." >&2
    exit 1
  fi
else
  ROOT_DEVICE="$(aws ec2 describe-images --region "$AWS_REGION" --image-ids "$AMI_ID" \
    --query 'Images[0].RootDeviceName' --output text)"
  AMI_ROOT_GB="$(aws ec2 describe-images --region "$AWS_REGION" --image-ids "$AMI_ID" \
    --query "Images[0].BlockDeviceMappings[?DeviceName=='${ROOT_DEVICE}'].Ebs.VolumeSize | [0]" \
    --output text)"
  if [[ -z "$ROOT_DEVICE" || "$ROOT_DEVICE" == "None" ]]; then
    echo "ERROR: could not resolve root device for AMI ${AMI_ID}" >&2
    exit 1
  fi
  if [[ -z "$AMI_ROOT_GB" || "$AMI_ROOT_GB" == "None" ]]; then
    AMI_ROOT_GB=0
  fi
  if (( ROOT_VOLUME_GB < AMI_ROOT_GB )); then
    EFFECTIVE_ROOT_GB="$AMI_ROOT_GB"
  else
    EFFECTIVE_ROOT_GB="$ROOT_VOLUME_GB"
  fi
  ARGS=(
    ec2 run-instances
    --region "$AWS_REGION"
    --image-id "$AMI_ID"
    --instance-type "$INSTANCE_TYPE"
    --key-name "$KEY_NAME"
    --count 1
    --block-device-mappings "DeviceName=${ROOT_DEVICE},Ebs={VolumeSize=${EFFECTIVE_ROOT_GB},VolumeType=gp3,DeleteOnTermination=true}"
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=mta-cli-e2e},{Key=mta-cli-e2e,Value=true},{Key=mta-cli-e2e-pipeline-run,Value=${PIPELINE_RUN_NAME:-unknown}}]"
    --query 'Instances[0].InstanceId'
    --output text
  )
  [[ -n "$SECURITY_GROUP_ID" ]] && ARGS+=(--security-group-ids "$SECURITY_GROUP_ID")
  [[ -n "$SUBNET_ID" ]] && ARGS+=(--subnet-id "$SUBNET_ID")
  # Windows Podman (Hyper-V/WSL2) needs nested virtualization; c4/t3 cannot provide it.
  NESTED_FLAG="false"
  if [[ "${NESTED_VIRTUALIZATION:-}" == "true" || "${TARGET_OS:-}" == "windows" ]]; then
    NESTED_FLAG="true"
    ARGS+=(--cpu-options "NestedVirtualization=enabled")
    echo "Enabling NestedVirtualization for instance type ${INSTANCE_TYPE}"
  fi
  echo "Provisioning EC2: region=${AWS_REGION} ami=${AMI_ID} type=${INSTANCE_TYPE} key=${KEY_NAME} sg=${SECURITY_GROUP_ID:-default} subnet=${SUBNET_ID:-default} nested=${NESTED_FLAG} root=${ROOT_DEVICE}:${EFFECTIVE_ROOT_GB}GiB"
  INSTANCE_ID="$(aws "${ARGS[@]}")"
fi
echo "aws ec2 run-instances returned INSTANCE_ID=${INSTANCE_ID}"
echo -n "$INSTANCE_ID" > "$RESULT_DIR/instance-id"
if [[ "$IS_MAC" == true ]]; then
  wait_for_mac_instance_running "$INSTANCE_ID"
else
  aws ec2 wait instance-running --region "$AWS_REGION" --instance-ids "$INSTANCE_ID"
fi

PUBLIC_IP="$(aws ec2 describe-instances --region "$AWS_REGION" --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
if [[ -z "$PUBLIC_IP" || "$PUBLIC_IP" == "None" ]]; then
  echo "Instance $INSTANCE_ID has no public IP address" >&2
  exit 1
fi
echo -n "$PUBLIC_IP" > "$RESULT_DIR/public-ip"
# Persist ids before the status check so cleanup can still find the Mac host.
if [[ "$IS_MAC" == true ]]; then
  echo "Waiting for Mac instance ${INSTANCE_ID} status checks..."
  wait_for_mac_instance_status "$INSTANCE_ID"
fi
echo "INSTANCE_ID=$INSTANCE_ID"
echo "PUBLIC_IP=$PUBLIC_IP"
if [[ -n "$HOST_ID" ]]; then
  echo "HOST_ID=$HOST_ID"
fi
