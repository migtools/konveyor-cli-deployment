#!/usr/bin/env python3
"""Choose an existing Mac dedicated host to reuse.

Reads ``aws ec2 describe-hosts`` JSON on stdin. Arguments are the instance
type and the availability zones in preference order.

Instance state comes from each Instances[] item (``State`` string or
``{"Name": "..."}``) or from ``INSTANCE_STATES_JSON`` (``{"i-abc": "running"}``).
``EXCLUDED_HOST_IDS`` is a comma-separated list of hosts to skip.

Prints one TSV line when a host can take a new VM:

    host_id <TAB> ready|drain|wait <TAB> instance-id,instance-id

``ready`` means the slot is free. ``drain`` means every VM on the host is
stopped, so the caller may terminate those idle VMs and launch a new one.
``wait`` means the VM is already terminated and the slot is not free yet.
A pending, running, stopping, or unknown VM is left alone and that host is
skipped. Prints nothing when every candidate host is busy or excluded.
"""
import json
import os
import sys

# stopped is idle and may be replaced. terminated is already gone.
_IDLE_OR_GONE = {"stopped", "terminated"}


def _slots(host: dict) -> int:
    caps = (host.get("AvailableCapacity") or {}).get("AvailableInstanceCapacity") or []
    total = 0
    for cap in caps:
        try:
            total += int(cap.get("AvailableCapacity") or 0)
        except (TypeError, ValueError):
            continue
    return total


def _ours(host: dict) -> bool:
    for tag in host.get("Tags") or []:
        if tag.get("Key") == "mta-cli-e2e" and str(tag.get("Value") or "").lower() == "true":
            return True
    return False


def _instance_type(host: dict) -> str:
    props = host.get("HostProperties") or {}
    return str(props.get("InstanceType") or host.get("InstanceType") or "")


def _instance_state(item: dict, states: dict[str, str]) -> str:
    instance_id = str(item.get("InstanceId") or "").strip()
    if states and instance_id:
        if instance_id in states:
            return str(states[instance_id] or "unknown").strip().lower() or "unknown"
        return "terminated"
    raw = item.get("State")
    if isinstance(raw, dict):
        name = str(raw.get("Name") or "").strip().lower()
        return name or "unknown"
    if isinstance(raw, str) and raw.strip():
        return raw.strip().lower()
    return "unknown"


def _placement(host: dict, states: dict[str, str]) -> tuple[str, list[str]] | None:
    """How this host can accept a new VM, or None if a live VM is on it."""
    instances = [
        item
        for item in host.get("Instances") or []
        if str(item.get("InstanceId") or "").strip()
    ]
    resolved = [(str(item["InstanceId"]), _instance_state(item, states)) for item in instances]
    if any(state not in _IDLE_OR_GONE for _instance_id, state in resolved):
        return None
    stopped = [instance_id for instance_id, state in resolved if state == "stopped"]
    if stopped:
        return "drain", stopped
    if _slots(host) >= 1:
        return "ready", []
    if resolved and all(state == "terminated" for _instance_id, state in resolved):
        return "wait", []
    return None


def choose(
    payload: dict,
    instance_type: str,
    zones: list[str],
    states: dict[str, str] | None = None,
    excluded: set[str] | None = None,
) -> str:
    """Return the TSV selection line, or an empty string."""
    states = states or {}
    excluded = excluded or set()
    zone_index = {zone: index for index, zone in enumerate(zones)}
    ranked = []
    for host in payload.get("Hosts") or []:
        if str(host.get("State") or "") != "available":
            continue
        if _instance_type(host) != instance_type:
            continue
        zone = str(host.get("AvailabilityZone") or "")
        if zone not in zone_index:
            continue
        host_id = str(host.get("HostId") or "").strip()
        if not host_id or host_id in excluded:
            continue
        placement = _placement(host, states)
        if placement is None:
            continue
        mode, instance_ids = placement
        ranked.append(
            (
                0 if mode == "ready" else 1,
                zone_index[zone],
                0 if _ours(host) else 1,
                host_id,
                mode,
                instance_ids,
            )
        )
    if not ranked:
        return ""
    ranked.sort()
    _rank, _zone, _owner, host_id, mode, instance_ids = ranked[0]
    return f"{host_id}\t{mode}\t{','.join(instance_ids)}"


def main(argv: list[str]) -> int:
    if len(argv) < 3:
        print("usage: select_mac_host.py INSTANCE_TYPE AZ [AZ...]", file=sys.stderr)
        return 2
    instance_type = argv[1]
    zones = [zone for zone in argv[2:] if zone]
    if not zones:
        print("usage: select_mac_host.py INSTANCE_TYPE AZ [AZ...]", file=sys.stderr)
        return 2
    try:
        payload = json.load(sys.stdin)
    except json.JSONDecodeError as exc:
        print(f"select_mac_host.py: invalid JSON: {exc}", file=sys.stderr)
        return 2
    raw_states = os.environ.get("INSTANCE_STATES_JSON", "").strip()
    states: dict[str, str] = {}
    if raw_states:
        try:
            parsed = json.loads(raw_states)
        except json.JSONDecodeError as exc:
            print(f"select_mac_host.py: invalid INSTANCE_STATES_JSON: {exc}", file=sys.stderr)
            return 2
        if not isinstance(parsed, dict):
            print("select_mac_host.py: INSTANCE_STATES_JSON must be an object", file=sys.stderr)
            return 2
        states = {str(key): str(value) for key, value in parsed.items()}
    excluded = {
        host_id.strip()
        for host_id in os.environ.get("EXCLUDED_HOST_IDS", "").split(",")
        if host_id.strip()
    }
    line = choose(payload, instance_type, zones, states, excluded)
    if line:
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
