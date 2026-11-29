#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Apply Declarative MQSC to Native HA Queue Manager (MYQMGR) over SSH
#
# Failover-resilient: connects to kc1 (MQ_HOST) and checks all 3 Native HA
# nodes (kc1, tejas1, tejas2 via mqm SSH) to automatically locate whichever
# node currently holds ROLE(Active).
# =============================================================================

QMGR="${QMGR:-MYQMGR}"
MQSC_FILE="${MQSC_FILE:-mq/demo/myqmgr.mqsc}"
MQSC_DIR="${MQSC_DIR:-mq/demo/queues}"
MQ_USER="${MQ_USER:-danutek}"
MQ_HOST="${MQ_HOST:-169.48.154.115}"
CLUSTER_NODES="${CLUSTER_NODES:-kc1,tejas1,tejas2}"
SSH_KEY_FILE="${SSH_KEY_FILE:-}"
DRY_RUN="${DRY_RUN:-false}"

MQSC_FILES=("$MQSC_FILE")
if [[ -d "$MQSC_DIR" ]]; then
  shopt -s nullglob
  for extra in "$MQSC_DIR"/*.mqsc; do
    MQSC_FILES+=("$extra")
  done
  shopt -u nullglob
fi

for f in "${MQSC_FILES[@]}"; do
  if [[ ! -f "$f" ]]; then
    echo "ERROR: MQSC file not found: $f" >&2
    exit 1
  fi
done

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
if [[ -n "$SSH_KEY_FILE" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY_FILE")
fi

# Run a command as mqm on any cluster node (local on kc1, mqm SSH to peers)
run_on_node() {
  local node="$1"
  local cmd="$2"
  if [[ "$node" == "kc1" ]]; then
    ssh "${SSH_OPTS[@]}" "${MQ_USER}@${MQ_HOST}" "sudo -n -u mqm bash -lc $(printf '%q' "$cmd")"
  else
    ssh "${SSH_OPTS[@]}" "${MQ_USER}@${MQ_HOST}" "sudo -n -u mqm ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new '${node}' $(printf '%q' "$cmd")"
  fi
}

ACTIVE_NODE=""
LAST_STATUS=""

IFS=',' read -r -a NODE_LIST <<< "$CLUSTER_NODES"
for node in "${NODE_LIST[@]}"; do
  node="$(echo "$node" | xargs)"
  [[ -z "$node" ]] && continue
  echo "Checking Native HA role on node '${node}' (via ${MQ_HOST}) for ${QMGR}..."
  if status_out=$(run_on_node "$node" "/opt/mqm/bin/dspmq -m '${QMGR}' -o all" 2>&1); then
    LAST_STATUS="$status_out"
    if echo "$status_out" | grep -q "ROLE(Active)" && echo "$status_out" | grep -q "STATUS(Running)"; then
      ACTIVE_NODE="$node"
      echo "Found Active instance of ${QMGR} on node '${ACTIVE_NODE}'."
      break
    else
      echo "Node '${node}' is not Active: ${status_out}"
    fi
  else
    echo "Warning: could not query node '${node}': ${status_out}" >&2
  fi
done

if [[ -z "$ACTIVE_NODE" ]]; then
  echo "ERROR: Could not locate a Running Active instance of ${QMGR} across [${CLUSTER_NODES}]." >&2
  [[ -n "$LAST_STATUS" ]] && echo "Last status observed: ${LAST_STATUS}" >&2
  exit 1
fi

if [[ "$DRY_RUN" == "true" ]]; then
  echo "DRY_RUN=true: Skipping runmqsc apply. Verifying current Native HA health on '${ACTIVE_NODE}'..."
else
  echo "Applying ${#MQSC_FILES[@]} MQSC file(s) (${MQSC_FILES[*]}) to ${QMGR} on Active node '${ACTIVE_NODE}'..."
  COMBINED_MQSC="$(for f in "${MQSC_FILES[@]}"; do cat "$f"; printf '\n'; done)"
  if [[ "$ACTIVE_NODE" == "kc1" ]]; then
    APPLY_OUT="$(printf '%s\n' "$COMBINED_MQSC" | ssh "${SSH_OPTS[@]}" "${MQ_USER}@${MQ_HOST}" "sudo -n -u mqm /opt/mqm/bin/runmqsc '${QMGR}'" 2>&1)"
  else
    APPLY_OUT="$(printf '%s\n' "$COMBINED_MQSC" | ssh "${SSH_OPTS[@]}" "${MQ_USER}@${MQ_HOST}" "sudo -n -u mqm ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new '${ACTIVE_NODE}' \"/opt/mqm/bin/runmqsc '${QMGR}'\"" 2>&1)"
  fi
  echo "$APPLY_OUT"

  # Fail on MQSC errors (AMQ*E / AMQ*S) or processing failures
  if echo "$APPLY_OUT" | grep -Eq "^AMQ[0-9]+[ES]:|could not be processed|^(One|[0-9]+) commands? ha(s|ve) a syntax error"; then
    echo "ERROR: MQSC application reported errors on '${ACTIVE_NODE}'." >&2
    exit 1
  fi
  if ! echo "$APPLY_OUT" | grep -q "No commands have a syntax error." || ! echo "$APPLY_OUT" | grep -q "All valid MQSC commands were processed."; then
    echo "ERROR: MQSC output did not confirm clean execution on '${ACTIVE_NODE}'." >&2
    exit 1
  fi
fi

echo ""
echo "=== Post-Deploy Verification: Native HA Quorum & Sync ==="
NHA_OUT="$(run_on_node "$ACTIVE_NODE" "/opt/mqm/bin/dspmq -m '${QMGR}' -o nativeha -x" 2>&1)"
echo "$NHA_OUT"

if ! echo "$NHA_OUT" | grep -q "QUORUM(3/3)"; then
  echo "WARNING: Native HA quorum is not 3/3! Review instance status above." >&2
  exit 1
fi

if ! echo "$NHA_OUT" | grep -q "INSYNC(yes)"; then
  echo "ERROR: Native HA group is not in sync!" >&2
  exit 1
fi

echo ""
echo "=== Deployed Application Objects on ${QMGR} (Active: ${ACTIVE_NODE}, replicated to all 3 nodes) ==="
OBJ_CMD="printf \"DIS QLOCAL(*) CURDEPTH MAXDEPTH DEFPSIST BOQNAME DESCR\nDIS CHANNEL('ISHANTI.*') CHLTYPE\n\" | /opt/mqm/bin/runmqsc '${QMGR}' | awk '/^AMQ8409I:/{blk=\$0; next} blk!=\"\"{blk=blk\"\n\"\$0; if(/MAXDEPTH\(/){if(blk !~ /QUEUE\((SYSTEM\.|AMQ\.)/) print blk; blk=\"\"}; next} /CHANNEL\(ISHANTI\./{print}'"
OBJ_OUT="$(run_on_node "$ACTIVE_NODE" "$OBJ_CMD" 2>&1)"
echo "$OBJ_OUT"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## Native HA Deployment Summary (\`${QMGR}\`)"
    echo ""
    echo "- **Target Active Node:** \`${ACTIVE_NODE}\` (discovered across \`${CLUSTER_NODES}\`)"
    echo "- **MQSC Files Applied:** \`${MQSC_FILES[*]}\`"
    echo "- **Dry Run:** \`${DRY_RUN}\`"
    echo "- **Quorum Gate:** Passed (\`QUORUM(3/3)\`, \`INSYNC(yes)\`)"
    echo ""
    echo "### Native HA Group Status"
    echo '```text'
    echo "$NHA_OUT"
    echo '```'
    echo ""
    echo "### Deployed Objects"
    echo '```text'
    echo "$OBJ_OUT"
    echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo "Done: ${QMGR} updated on '${ACTIVE_NODE}' and verified healthy across all 3 Native HA instances."
