#!/usr/bin/env bash
# select_mac_host.py picks an existing Mac host without calling AWS.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/.tekton/integration-tests/scripts/select_mac_host.py"

choose() {
  python3 "$SCRIPT" "$@"
}

free_host='{
  "Hosts": [
    {
      "HostId": "h-full",
      "State": "available",
      "AvailabilityZone": "us-east-1b",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 0, "InstanceType": "mac2-m1ultra.metal"}]},
      "Instances": [{"InstanceId": "i-old", "State": "stopped"}],
      "Tags": [{"Key": "mta-cli-e2e", "Value": "true"}]
    },
    {
      "HostId": "h-free-other-az",
      "State": "available",
      "AvailabilityZone": "us-east-1a",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 1, "InstanceType": "mac2-m1ultra.metal"}]},
      "Instances": [],
      "Tags": []
    },
    {
      "HostId": "h-released",
      "State": "released",
      "AvailabilityZone": "us-east-1b",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 1}]},
      "Instances": []
    }
  ]
}'

out="$(printf '%s' "$free_host" | choose mac2-m1ultra.metal us-east-1b us-east-1a)"
[[ "$out" == $'h-free-other-az\tready\t' ]] || {
  echo "free host in a later AZ must beat a full host in the preferred AZ, got: $out" >&2
  exit 1
}

pinned="$(printf '%s' "$free_host" | choose mac2-m1ultra.metal us-east-1b)"
[[ "$pinned" == $'h-full\tdrain\ti-old' ]] || {
  echo "pinned AZ must drain the occupied host, got: $pinned" >&2
  exit 1
}

ours='{
  "Hosts": [
    {
      "HostId": "h-foreign",
      "State": "available",
      "AvailabilityZone": "us-east-1b",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 0}]},
      "Instances": [{"InstanceId": "i-foreign", "State": "stopped"}],
      "Tags": [{"Key": "team", "Value": "migqe"}]
    },
    {
      "HostId": "h-ours",
      "State": "available",
      "AvailabilityZone": "us-east-1b",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 0}]},
      "Instances": [{"InstanceId": "i-ours", "State": "stopped"}],
      "Tags": [{"Key": "mta-cli-e2e", "Value": "true"}]
    }
  ]
}'
owned="$(printf '%s' "$ours" | choose mac2-m1ultra.metal us-east-1b)"
[[ "$owned" == $'h-ours\tdrain\ti-ours' ]] || {
  echo "our tagged host must be drained before a foreign one, got: $owned" >&2
  exit 1
}

empty="$(printf '%s' '{"Hosts":[]}' | choose mac2-m1ultra.metal us-east-1b)"
[[ -z "$empty" ]] || {
  echo "no hosts must print nothing, got: $empty" >&2
  exit 1
}

running='{
  "Hosts": [
    {
      "HostId": "h-live",
      "State": "available",
      "AvailabilityZone": "us-east-1b",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 0}]},
      "Instances": [{"InstanceId": "i-live", "State": "running"}],
      "Tags": [{"Key": "mta-cli-e2e", "Value": "true"}]
    },
    {
      "HostId": "h-idle",
      "State": "available",
      "AvailabilityZone": "us-east-1b",
      "HostProperties": {"InstanceType": "mac2-m1ultra.metal"},
      "AvailableCapacity": {"AvailableInstanceCapacity": [{"AvailableCapacity": 0}]},
      "Instances": [{"InstanceId": "i-idle", "State": "stopped"}],
      "Tags": []
    }
  ]
}'
kept="$(printf '%s' "$running" | choose mac2-m1ultra.metal us-east-1b)"
[[ "$kept" == $'h-idle\tdrain\ti-idle' ]] || {
  echo "a running VM must be left alone, got: $kept" >&2
  exit 1
}

live_only="$(printf '%s' "$running" | EXCLUDED_HOST_IDS=h-idle choose mac2-m1ultra.metal us-east-1b)"
[[ -z "$live_only" ]] || {
  echo "only a running VM must yield no host, got: $live_only" >&2
  exit 1
}

echo "OK"
