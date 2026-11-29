#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Declarative 3-Node IBM MQ Native HA Queue Manager Provisioner (IaC)
#
# Reconciles mq/demo/qmgrs/*.yaml across kc1, tejas1, and tejas2 by hopping
# through kc1 (MQ_HOST) and using passwordless mqm SSH to peer VMs.
#
# Idempotent:
#   - Creates missing queue managers with `crtmqm -lr` on all 3 VMs
#   - Generates & distributes TLS keystores (.kdb/.sth) if missing (no secrets in Git)
#   - Writes NativeHALocalInstance + 3 NativeHAInstance stanzas to qm.ini if missing
#   - Enables & starts systemd `mqmonitor@<QMGR>.service` on all 3 VMs
#   - Waits for QUORUM(3/3) + INSYNC(yes) and applies baseline queues/channels on Active
# =============================================================================

MQ_HOST="${MQ_HOST:-169.48.154.115}"
MQ_USER="${MQ_USER:-danutek}"
SSH_KEY_FILE="${SSH_KEY_FILE:-}"
DRY_RUN="${DRY_RUN:-false}"
TARGET_QMGR="${TARGET_QMGR:-}"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
if [[ -n "$SSH_KEY_FILE" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY_FILE")
fi

shopt -s nullglob
if [[ -n "$TARGET_QMGR" ]]; then
  SPEC_FILES=("mq/demo/qmgrs/${TARGET_QMGR}.yaml")
else
  SPEC_FILES=(mq/demo/qmgrs/*.yaml mq/demo/qmgrs/*.yml)
fi
shopt -u nullglob

if [[ ${#SPEC_FILES[@]} -eq 0 ]]; then
  echo "ERROR: No queue manager YAML specs found." >&2
  exit 1
fi

# Convert specs to JSON using Python stdlib so bash/remote logic is clean & exact
SPECS_JSON="$(python3 - "${SPEC_FILES[@]}" <<'PY'
import json, sys
from pathlib import Path

def parse_qmgr_yaml(path: Path) -> dict:
    data = {"log": {}, "tls": {}, "instances": [], "queues": [], "channels": []}
    section, cur = None, None
    for raw in path.read_text(encoding="utf-8").splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if indent == 0:
            cur = None
            k, v = s.split(":", 1)
            k, v = k.strip(), v.strip().strip("'\"")
            if v == "":
                section = k
            else:
                section = None
                data[k] = v
        elif indent == 2 and s.startswith("- "):
            cur = {}
            data[section].append(cur)
            rest = s[2:].strip()
            if rest and ":" in rest:
                k, v = rest.split(":", 1)
                cur[k.strip()] = v.strip().strip("'\"")
        elif indent >= 2 and ":" in s:
            k, v = s.split(":", 1)
            k, v = k.strip(), v.strip().strip("'\"")
            if cur is not None and section in ("instances", "queues", "channels"):
                cur[k] = v
            elif section in ("log", "tls"):
                data[section][k] = v
    return data

print(json.dumps([parse_qmgr_yaml(Path(p)) for p in sys.argv[1:]]))
PY
)"

echo "Reconciling ${#SPEC_FILES[@]} Native HA queue manager spec(s) via ${MQ_USER}@${MQ_HOST} (DRY_RUN=${DRY_RUN})..."

# Execute reconciliation on kc1 (hopping to tejas1/tejas2 as mqm)
RECONCILE_OUT="$(ssh "${SSH_OPTS[@]}" "${MQ_USER}@${MQ_HOST}" "sudo -n -u mqm python3 - '${DRY_RUN}'" <<PY_EOF
import json
import secrets
import subprocess
import sys
import time

dry_run = sys.argv[1].lower() == "true"
specs = json.loads('''${SPECS_JSON}''')

def run_on(host, cmd, check=True, input_text=None):
    if host == "kc1":
        full = ["bash", "-lc", cmd]
    else:
        full = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new", host, cmd]
    res = subprocess.run(full, input=input_text, text=True, capture_output=True)
    if check and res.returncode != 0:
        raise RuntimeError(f"[{host}] Command failed (rc={res.returncode}): {cmd}\nSTDOUT: {res.stdout}\nSTDERR: {res.stderr}")
    return res

summary_rows = []

for spec in specs:
    qm = spec["name"]
    lport = int(spec["listenerPort"])
    rport = int(spec["replicationPort"])
    lf = int(spec["log"]["filePages"])
    lp = int(spec["log"]["primaryFiles"])
    ls = int(spec["log"]["secondaryFiles"])
    cipher = spec["tls"]["cipherSpec"]
    cert_label = spec["tls"]["certificateLabel"]
    instances = spec["instances"]
    hosts = [i["host"] for i in instances]

    print(f"\n==================================================================")
    print(f"  Reconciling Native HA Queue Manager: {qm} (client:{lport}, repl:{rport})")
    print(f"==================================================================")

    # Step 1: Check / Create queue manager instance on all 3 hosts
    created_any = False
    for inst in instances:
        iname, host = inst["name"], inst["host"]
        chk = run_on(host, f"/opt/mqm/bin/dspmq -m '{qm}'", check=False)
        if chk.returncode == 0 and f"QMNAME({qm})" in chk.stdout:
            print(f"  [{host}/{iname}] Queue manager {qm} already exists (idempotent skip).")
        else:
            created_any = True
            if dry_run:
                print(f"  [{host}/{iname}] DRY_RUN: would run crtmqm -lr {iname} -lf {lf} -lp {lp} -ls {ls} -p {lport} {qm}")
            else:
                print(f"  [{host}/{iname}] Creating Native HA instance {iname} for {qm}...")
                out = run_on(host, f"/opt/mqm/bin/crtmqm -lr '{iname}' -lf {lf} -lp {lp} -ls {ls} -p {lport} '{qm}'")
                print(out.stdout.strip())

    # Step 2: Provision TLS replication keystore if missing on kc1, then distribute to peers
    ssl_dir = f"/var/mqm/qmgrs/{qm}/ssl"
    kdb_path = f"{ssl_dir}/keystore.kdb"
    chk_kdb = run_on("kc1", f"test -f '{kdb_path}'", check=False)
    if chk_kdb.returncode != 0:
        if dry_run:
            print(f"  [kc1] DRY_RUN: would generate TLS keystore {kdb_path} and distribute to peers.")
        else:
            print(f"  [kc1] Generating replication TLS keystore {kdb_path} (label: {cert_label})...")
            pw = secrets.token_urlsafe(18)
            run_on("kc1", f"mkdir -p '{ssl_dir}' && chmod 750 '{ssl_dir}'")
            run_on("kc1", f"/opt/mqm/bin/runmqakm -keydb -create -db '{kdb_path}' -pw '{pw}' -type cms -stash")
            run_on("kc1", f"/opt/mqm/bin/runmqakm -cert -create -db '{kdb_path}' -stashed -label '{cert_label}' -dn 'CN={qm},O=Ishanti,C=US' -size 2048 -sigalg SHA256WithRSA -expire 365")
            run_on("kc1", f"chmod 640 '{ssl_dir}'/keystore.*")
            for host in hosts:
                if host == "kc1":
                    continue
                print(f"  [{host}] Distributing replication TLS keystore via scp...")
                run_on(host, f"mkdir -p '{ssl_dir}' && chmod 750 '{ssl_dir}'")
                run_on("kc1", f"scp -o BatchMode=yes -o StrictHostKeyChecking=accept-new '{ssl_dir}'/keystore.* '{host}:{ssl_dir}/'")
                run_on(host, f"chmod 640 '{ssl_dir}'/keystore.*")
    else:
        print(f"  [TLS] Keystore {kdb_path} already present (idempotent skip).")
        if not dry_run:
            for host in hosts:
                if host == "kc1":
                    continue
                peer_chk = run_on(host, f"test -f '{kdb_path}'", check=False)
                if peer_chk.returncode != 0:
                    print(f"  [{host}] Syncing missing replication TLS keystore from kc1...")
                    run_on(host, f"mkdir -p '{ssl_dir}' && chmod 750 '{ssl_dir}'")
                    run_on("kc1", f"scp -o BatchMode=yes -o StrictHostKeyChecking=accept-new '{ssl_dir}'/keystore.* '{host}:{ssl_dir}/'")
                    run_on(host, f"chmod 640 '{ssl_dir}'/keystore.*")

    # Step 3: Ensure complete NativeHALocalInstance (with TLS) + 3 NativeHAInstance stanzas in qm.ini
    # Note: `crtmqm -lr` creates a stub `NativeHALocalInstance: Name=<inst>` without TLS or peers.
    peer_block = "\n".join(
        f"NativeHAInstance:\n   Name={i['name']}\n   ReplicationAddress={i['host']}({rport})"
        for i in instances
    )
    updated_ini_hosts = set()
    for inst in instances:
        iname, host = inst["name"], inst["host"]
        qmini = f"/var/mqm/qmgrs/{qm}/qm.ini"
        chk_ini = run_on(host, f"grep -q '^NativeHAInstance:' '{qmini}'", check=False)
        if chk_ini.returncode == 0:
            print(f"  [{host}/{iname}] Native HA peer stanzas already configured in qm.ini.")
        else:
            stanza = (
                f"\nNativeHALocalInstance:\n"
                f"   Name={iname}\n"
                f"   CipherSpec={cipher}\n"
                f"   CertificateLabel={cert_label}\n"
                f"   KeyRepository={ssl_dir}/keystore\n\n"
                f"{peer_block}\n"
            )
            if dry_run:
                print(f"  [{host}/{iname}] DRY_RUN: would write NativeHALocalInstance + 3 NativeHAInstance stanzas to {qmini}")
            else:
                print(f"  [{host}/{iname}] Writing complete Native HA + TLS stanzas to {qmini}...")
                # Strip any stub NativeHALocalInstance block created by crtmqm -lr before appending
                run_on(host, f"python3 -c \"import re, pathlib; p=pathlib.Path('{qmini}'); txt=p.read_text(); txt=re.sub(r'(?ms)^NativeHALocalInstance:.*?(?=^\\S|\\Z)', '', txt).rstrip()+'\\n'; p.write_text(txt)\"")
                run_on(host, f"cat >> '{qmini}'", input_text=stanza)
                updated_ini_hosts.add(host)

    # Step 4: Enable & start (or restart if qm.ini updated) systemd mqmonitor@<QMGR>.service on all 3 hosts
    for inst in instances:
        iname, host = inst["name"], inst["host"]
        unit = f"mqmonitor@{qm}.service"
        if dry_run:
            chk_svc = run_on(host, f"systemctl is-active '{unit}'", check=False)
            print(f"  [{host}/{iname}] DRY_RUN: {unit} current state = {chk_svc.stdout.strip() or 'inactive'}")
        else:
            chk_svc = run_on(host, f"systemctl is-active '{unit}'", check=False)
            if host in updated_ini_hosts:
                print(f"  [{host}/{iname}] Enabling and restarting {unit} with updated qm.ini...")
                run_on(host, f"sudo -n systemctl enable '{unit}' && sudo -n systemctl restart '{unit}'")
            elif chk_svc.returncode != 0:
                print(f"  [{host}/{iname}] Enabling and starting {unit}...")
                run_on(host, f"sudo -n systemctl enable --now '{unit}'")
            else:
                print(f"  [{host}/{iname}] {unit} is already active.")

    if dry_run:
        summary_rows.append((qm, "DRY_RUN", f"{lport}/{rport}", "Dry-Run Checked"))
        continue

    # Step 5: Wait up to 60s for QUORUM(3/3), INSYNC(yes), and Active node election
    print(f"  Waiting for {qm} to reach QUORUM(3/3) and INSYNC(yes) across {hosts}...")
    active_host = None
    nha_status = ""
    for attempt in range(1, 21):
        for host in hosts:
            res = run_on(host, f"/opt/mqm/bin/dspmq -m '{qm}' -o nativeha -x", check=False)
            if res.returncode == 0 and "ROLE(Active)" in res.stdout and "QUORUM(3/3)" in res.stdout and "INSYNC(yes)" in res.stdout:
                active_host = host
                nha_status = res.stdout.strip()
                break
        if active_host:
            break
        time.sleep(3)

    if not active_host:
        diag = run_on("kc1", f"/opt/mqm/bin/dspmq -m '{qm}' -o nativeha -x", check=False).stdout
        raise RuntimeError(f"{qm} did not reach QUORUM(3/3) + INSYNC(yes) within 60s.\nLast status:\n{diag}")

    print(f"  QUORUM(3/3) achieved! Active instance of {qm} is on '{active_host}':")
    print(nha_status)

    # Step 6: Apply declarative baseline queues & channels on the Active node
    mqsc_lines = []
    for q in spec.get("queues", []):
        boq = f"       BOTHRESH(3) +\n       BOQNAME('{q['backoutQueue']}') +\n" if q.get("backoutQueue") else ""
        mqsc_lines.append(
            f"DEFINE QLOCAL('{q['name']}') +\n"
            f"       DESCR('{q.get('description', '')}') +\n"
            f"       DEFPSIST(YES) +\n"
            f"       MAXDEPTH({int(q.get('maxDepth', 50000))}) +\n"
            f"{boq}"
            f"       REPLACE\n"
        )
    for ch in spec.get("channels", []):
        mqsc_lines.append(
            f"DEFINE CHANNEL('{ch['name']}') +\n"
            f"       CHLTYPE(SVRCONN) +\n"
            f"       TRPTYPE(TCP) +\n"
            f"       HBINT(60) +\n"
            f"       MAXMSGL(4194304) +\n"
            f"       DESCR('{ch.get('description', '')}') +\n"
            f"       REPLACE\n"
        )
    if mqsc_lines:
        print(f"  Applying {len(mqsc_lines)} declarative MQSC object(s) to {qm} on Active host '{active_host}'...")
        mqsc_payload = "\n".join(mqsc_lines) + "\n"
        apply_res = run_on(active_host, f"/opt/mqm/bin/runmqsc '{qm}'", input_text=mqsc_payload)
        print(apply_res.stdout.strip())
        if "No commands have a syntax error." not in apply_res.stdout or "All valid MQSC commands were processed." not in apply_res.stdout:
            raise RuntimeError(f"MQSC apply reported errors on {active_host} for {qm}.")

    summary_rows.append((qm, active_host, f"{lport}/{rport}", "QUORUM(3/3) · INSYNC(yes)"))

print("\n=== SUMMARY_TABLE_BEGIN ===")
for row in summary_rows:
    print("| " + " | ".join(row) + " |")
print("=== SUMMARY_TABLE_END ===")
PY_EOF
)"

echo "$RECONCILE_OUT"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  TABLE_ROWS="$(echo "$RECONCILE_OUT" | sed -n '/=== SUMMARY_TABLE_BEGIN ===/,/=== SUMMARY_TABLE_END ===/p' | grep -v 'SUMMARY_TABLE_')"
  {
    echo "## Declarative Native HA Queue Manager IaC Summary"
    echo ""
    echo "- **Entry Host:** \`${MQ_HOST}\` → 3-node orchestration (\`kc1\`, \`tejas1\`, \`tejas2\`)"
    echo "- **Dry Run:** \`${DRY_RUN}\`"
    echo ""
    echo "| Queue Manager | Active Node | Ports (Client/Repl) | Native HA Health |"
    echo "| :--- | :--- | :---: | :--- |"
    echo "$TABLE_ROWS"
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo "Done: Declarative Native HA queue manager reconciliation complete."
