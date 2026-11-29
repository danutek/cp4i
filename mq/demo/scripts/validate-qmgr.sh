#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Declarative Native HA Queue Manager Spec Validator (runs in CI on PRs)
# Zero external dependencies — parses mq/demo/qmgrs/*.yaml using Python stdlib.
# =============================================================================

if [[ $# -gt 0 ]]; then
  FILES=("$@")
else
  shopt -s nullglob
  FILES=(mq/demo/qmgrs/*.yaml mq/demo/qmgrs/*.yml)
  shopt -u nullglob
fi

if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "ERROR: No queue manager YAML specs found in mq/demo/qmgrs/" >&2
  exit 1
fi

echo "Validating ${#FILES[@]} declarative queue manager spec(s): ${FILES[*]}"

python3 - "${FILES[@]}" <<'PY'
import re
import sys
from pathlib import Path


def parse_qmgr_yaml(path: Path) -> dict:
    """Minimal zero-dependency parser for structured Native HA QM YAML specs."""
    data = {"log": {}, "tls": {}, "instances": [], "queues": [], "channels": []}
    section = None
    current_item = None

    for line_no, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))

        if indent == 0:
            current_item = None
            if ":" not in stripped:
                raise ValueError(f"{path}:{line_no}: Invalid top-level syntax: {raw}")
            k, v = stripped.split(":", 1)
            k, v = k.strip(), v.strip().strip("'\"")
            if v == "":
                section = k
                if k not in data:
                    data[k] = {}
            else:
                section = None
                data[k] = v
        elif indent == 2 and stripped.startswith("- "):
            if section not in ("instances", "queues", "channels"):
                raise ValueError(f"{path}:{line_no}: Unexpected list item under section '{section}'")
            current_item = {}
            data[section].append(current_item)
            rest = stripped[2:].strip()
            if rest and ":" in rest:
                k, v = rest.split(":", 1)
                current_item[k.strip()] = v.strip().strip("'\"")
        elif indent >= 2 and ":" in stripped:
            k, v = stripped.split(":", 1)
            k, v = k.strip(), v.strip().strip("'\"")
            if current_item is not None and section in ("instances", "queues", "channels"):
                current_item[k] = v
            elif section in ("log", "tls"):
                data[section][k] = v
            else:
                raise ValueError(f"{path}:{line_no}: Unexpected indented key '{k}' under section '{section}'")
        else:
            raise ValueError(f"{path}:{line_no}: Could not parse line: {raw}")
    return data


MQ_NAME_RE = re.compile(r"^[A-Z0-9._/%]{1,48}$")
ALLOWED_TLS = {
    "ANY_TLS12_OR_HIGHER",
    "ANY_TLS13_OR_HIGHER",
    "TLS_AES_256_GCM_SHA384",
    "TLS_AES_128_GCM_SHA256",
    "TLS_RSA_WITH_AES_256_GCM_SHA384",
    "TLS_RSA_WITH_AES_128_GCM_SHA256",
}

errors = []
seen_names = {}
seen_ports = {}

for fp in sys.argv[1:]:
    path = Path(fp)
    if not path.is_file():
        errors.append(f"Spec file not found: {path}")
        continue
    try:
        spec = parse_qmgr_yaml(path)
    except Exception as exc:
        errors.append(str(exc))
        continue

    name = spec.get("name", "")
    if not MQ_NAME_RE.fullmatch(name):
        errors.append(f"{path}: Invalid MQ queue manager name '{name}' (must match [A-Z0-9._/%], 1-48 chars).")
    elif name in seen_names:
        errors.append(f"{path}: Duplicate queue manager name '{name}' (already defined in {seen_names[name]}).")
    else:
        seen_names[name] = str(path)

    if name == "QM1":
        errors.append(f"{path}: QM1 is reserved for the read-only RDQM comparison queue manager.")

    # Ports & cross-QM port collision detection
    for pkey in ("listenerPort", "replicationPort"):
        raw_port = spec.get(pkey, "")
        try:
            port = int(raw_port)
            if not (1024 <= port <= 65535):
                raise ValueError
        except ValueError:
            errors.append(f"{path}: {pkey}='{raw_port}' must be an integer TCP port between 1024 and 65535.")
            continue
        if port in seen_ports:
            errors.append(
                f"{path}: Port collision! {pkey}={port} is already allocated to {seen_ports[port]}."
            )
        else:
            seen_ports[port] = f"{name}.{pkey} ({path})"

    # Log sizing
    log = spec.get("log", {})
    for lkey, lo, hi in (("filePages", 64, 65535), ("primaryFiles", 2, 254), ("secondaryFiles", 1, 254)):
        try:
            val = int(log.get(lkey, ""))
            if not (lo <= val <= hi):
                raise ValueError
        except ValueError:
            errors.append(f"{path}: log.{lkey} must be an integer between {lo} and {hi}.")

    # TLS enforcement
    tls = spec.get("tls", {})
    cipher = tls.get("cipherSpec", "")
    if cipher not in ALLOWED_TLS:
        errors.append(
            f"{path}: Security policy requires strong Native HA replication TLS cipherSpec "
            f"(got '{cipher}', allowed: {sorted(ALLOWED_TLS)})."
        )
    if not tls.get("certificateLabel"):
        errors.append(f"{path}: tls.certificateLabel is required.")

    # Exactly 3 Native HA instances
    instances = spec.get("instances", [])
    if len(instances) != 3:
        errors.append(f"{path}: Native HA requires exactly 3 instances (found {len(instances)}).")
    inst_names = set()
    inst_hosts = set()
    for inst in instances:
        iname = inst.get("name", "")
        ihost = inst.get("host", "")
        if not re.fullmatch(r"[a-zA-Z0-9_-]{1,32}", iname):
            errors.append(f"{path}: Invalid instance name '{iname}'.")
        if not ihost:
            errors.append(f"{path}: Instance '{iname}' is missing host.")
        if iname in inst_names:
            errors.append(f"{path}: Duplicate instance name '{iname}'.")
        if ihost in inst_hosts:
            errors.append(f"{path}: Duplicate instance host '{ihost}'.")
        inst_names.add(iname)
        inst_hosts.add(ihost)

    # Validate baseline queues & channels
    for q in spec.get("queues", []):
        qname = q.get("name", "")
        if not MQ_NAME_RE.fullmatch(qname):
            errors.append(f"{path}: Invalid queue name '{qname}'.")
        descr = q.get("description", "")
        if len(descr) > 64:
            errors.append(f"{path}: Queue '{qname}' description exceeds 64-char MQ limit ({len(descr)} chars).")
        if q.get("backoutQueue") and not MQ_NAME_RE.fullmatch(q["backoutQueue"]):
            errors.append(f"{path}: Queue '{qname}' has invalid backoutQueue '{q['backoutQueue']}'.")

    for ch in spec.get("channels", []):
        cname = ch.get("name", "")
        if not re.fullmatch(r"[A-Z0-9._/%]{1,20}", cname):
            errors.append(f"{path}: Invalid SVRCONN channel name '{cname}' (max 20 chars).")
        descr = ch.get("description", "")
        if len(descr) > 64:
            errors.append(f"{path}: Channel '{cname}' description exceeds 64-char MQ limit.")

if errors:
    print("\nQueue Manager IaC Validation FAILED:")
    for e in errors:
        print(f"  - {e}")
    sys.exit(1)

print(
    f"Validation PASSED: {len(seen_names)} Native HA queue manager spec(s) verified "
    f"({', '.join(sorted(seen_names))}) — zero port collisions, TLS enforced, 3-node quorum valid."
)
PY
