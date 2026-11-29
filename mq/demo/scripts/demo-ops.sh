#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Ishanti MQ Demo Operations Helper (3-Node Cluster Aware)
# Run from your laptop via kc1 (169.48.154.115) -> mqm SSH to tejas1 & tejas2.
# =============================================================================

MQ_HOST="${MQ_HOST:-169.48.154.115}"
MQ_USER="${MQ_USER:-danutek}"
QMGR_NHA="${QMGR_NHA:-MYQMGR}"
QMGR_RDQM="${QMGR_RDQM:-QM1}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)

remote() {
  ssh "${SSH_OPTS[@]}" "${MQ_USER}@${MQ_HOST}" "$@"
}

run_on_node() {
  local node="$1"
  local cmd="$2"
  if [[ "$node" == "kc1" ]]; then
    remote "sudo -n -u mqm bash -lc $(printf '%q' "$cmd")"
  else
    remote "sudo -n -u mqm ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new '${node}' $(printf '%q' "$cmd")"
  fi
}

find_active_node() {
  local qmgr="${1:-$QMGR_NHA}"
  for node in kc1 tejas1 tejas2; do
    if run_on_node "$node" "/opt/mqm/bin/dspmq -m '${qmgr}' -o all" 2>/dev/null | grep -q "ROLE(Active)"; then
      echo "$node"
      return 0
    fi
  done
  return 1
}

usage() {
  cat <<EOF
Usage: $0 <command> [args]

Commands:
  status                        Side-by-side status of RDQM (${QMGR_RDQM}) and all Native HA QMs
  verify-queues [QMGR]          List application queues & channels on Active node (default: ${QMGR_NHA})
  put-test [QUEUE] [QMGR]       Put 3 persistent test messages on Active node (default: ISHANTI.DEMO.IN)
  get-test [QUEUE] [QMGR]       Read messages back from queue on Active node (default: ISHANTI.DEMO.IN)
  failover [QMGR] [--confirm]   Fail over current Active node to a Replica and rejoin as Replica
  failback [QMGR]               Move Active instance back to kc1 (default: ${QMGR_NHA})
  destroy-qmgr <QMGR> --confirm Remove a demo Native HA QM across all 3 nodes (blocks QM1 & MYQMGR)
  reset                         Clear demo messages and verify MYQMGR health across all 3 nodes
EOF
}

cmd_status() {
  remote "
    echo '=================================================================='
    echo '  1. RDQM Queue Manager (${QMGR_RDQM}) — DRBD + Pacemaker'
    echo '=================================================================='
    sudo -n /opt/mqm/bin/rdqmstatus -n
    echo ''
    sudo -n /opt/mqm/bin/rdqmstatus -m '${QMGR_RDQM}'
    echo ''
    echo '--- DRBD Replication ---'
    drbdadm status 2>/dev/null || true
    echo ''
    echo '=================================================================='
    echo '  2. Native HA Queue Managers — Built-in TLS Log Replication'
    echo '=================================================================='
    /opt/mqm/bin/dspmq -o nativeha -x | awk '/QMNAME\(/{show=(\$0 !~ /ROLE\(Not configured\)/)} show{print}'
    echo ''
    echo '--- systemd Supervision (kc1) ---'
    systemctl list-units --all 'mqmonitor@*.service' --no-pager || true
  "
}

cmd_verify_queues() {
  local qmgr="${1:-$QMGR_NHA}"
  local active
  active="$(find_active_node "$qmgr")" || { echo "ERROR: No Active node found for ${qmgr}" >&2; exit 1; }
  echo "Querying ${qmgr} on Active node '${active}'..."
  local cmd="printf \"DIS QLOCAL(*) CURDEPTH MAXDEPTH DEFPSIST BOQNAME DESCR\nDIS CHANNEL('ISHANTI*') CHLTYPE\n\" | /opt/mqm/bin/runmqsc '${qmgr}' | awk '/^AMQ8409I:/{blk=\$0; next} blk!=\"\"{blk=blk\"\n\"\$0; if(/MAXDEPTH\(/){if(blk !~ /QUEUE\((SYSTEM\.|AMQ\.)/) print blk; blk=\"\"}; next} /CHANNEL\(ISHANTI/{print}'"
  run_on_node "$active" "$cmd"
}

cmd_put_test() {
  local queue="${1:-ISHANTI.DEMO.IN}"
  local qmgr="${2:-$QMGR_NHA}"
  local active ts
  active="$(find_active_node "$qmgr")" || { echo "ERROR: No Active node found for ${qmgr}" >&2; exit 1; }
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Putting 3 persistent test messages to ${queue} on ${qmgr} (Active: ${active})..."
  run_on_node "$active" "
    printf 'Ishanti Demo Msg 1 (%s)\nIshanti Demo Msg 2 (%s)\nIshanti Demo Msg 3 (%s)\n\n' '${ts}' '${ts}' '${ts}' \
      | /opt/mqm/samp/bin/amqsput '${queue}' '${qmgr}'
    echo ''
    printf \"DIS QLOCAL('${queue}') CURDEPTH DEFPSIST\n\" | /opt/mqm/bin/runmqsc '${qmgr}'
  "
}

cmd_get_test() {
  local queue="${1:-ISHANTI.DEMO.IN}"
  local qmgr="${2:-$QMGR_NHA}"
  local active
  active="$(find_active_node "$qmgr")" || { echo "ERROR: No Active node found for ${qmgr}" >&2; exit 1; }
  echo "Reading messages from ${queue} on ${qmgr} (Active: ${active})..."
  run_on_node "$active" "
    /opt/mqm/samp/bin/amqsget '${queue}' '${qmgr}'
    echo ''
    printf \"DIS QLOCAL('${queue}') CURDEPTH\n\" | /opt/mqm/bin/runmqsc '${qmgr}'
  "
}

cmd_failover() {
  local qmgr="$QMGR_NHA"
  local confirm=""
  for arg in "$@"; do
    if [[ "$arg" == "--confirm" ]]; then
      confirm="--confirm"
    elif [[ -n "$arg" ]]; then
      qmgr="$arg"
    fi
  done

  local active
  active="$(find_active_node "$qmgr")" || { echo "ERROR: No Active node found for ${qmgr}" >&2; exit 1; }

  if [[ "$confirm" != "--confirm" ]]; then
    echo "Current Active node for ${qmgr} is '${active}'."
    echo "To trigger live failover off '${active}' and rejoin it as a Replica, run:"
    echo "  $0 failover ${qmgr} --confirm"
    return 0
  fi

  echo "=== Before Failover (${qmgr} Active on ${active}) ==="
  run_on_node "$active" "/opt/mqm/bin/dspmq -m '${qmgr}' -o nativeha -x"

  echo ""
  echo "=== Stopping mqmonitor@${qmgr}.service on '${active}' ==="
  run_on_node "$active" "sudo -n systemctl stop 'mqmonitor@${qmgr}.service'"
  echo "Waiting 8 seconds for automatic quorum election on peer nodes..."
  sleep 8

  echo ""
  echo "=== Restarting mqmonitor@${qmgr}.service on '${active}' (rejoining as Replica) ==="
  run_on_node "$active" "sudo -n systemctl start 'mqmonitor@${qmgr}.service'"
  echo "Waiting 8 seconds for log catch-up..."
  sleep 8

  local new_active
  new_active="$(find_active_node "$qmgr" || echo kc1)"
  echo ""
  echo "=== After Failover & Rejoin (New Active: ${new_active}) ==="
  run_on_node "$new_active" "/opt/mqm/bin/dspmq -m '${qmgr}' -o nativeha -x"
}

cmd_failback() {
  local qmgr="${1:-$QMGR_NHA}"
  local active
  active="$(find_active_node "$qmgr")" || { echo "ERROR: No Active node found for ${qmgr}" >&2; exit 1; }
  if [[ "$active" == "kc1" ]]; then
    echo "${qmgr} is already Active on kc1."
    run_on_node "kc1" "/opt/mqm/bin/dspmq -m '${qmgr}' -o nativeha -x"
    return 0
  fi

  echo "Moving ${qmgr} Active back to kc1 (currently on '${active}')..."
  for attempt in 1 2; do
    active="$(find_active_node "$qmgr")"
    [[ "$active" == "kc1" ]] && break
    echo "Stopping mqmonitor@${qmgr}.service on '${active}'..."
    run_on_node "$active" "sudo -n systemctl stop 'mqmonitor@${qmgr}.service'"
    sleep 8
    echo "Restarting mqmonitor@${qmgr}.service on '${active}' as Replica..."
    run_on_node "$active" "sudo -n systemctl start 'mqmonitor@${qmgr}.service'"
    sleep 8
  done

  echo "=== Post-Failback Status ==="
  run_on_node "kc1" "/opt/mqm/bin/dspmq -m '${qmgr}' -o nativeha -x"
}

cmd_destroy_qmgr() {
  local qmgr="${1:-}"
  local confirm="${2:-}"
  if [[ -z "$qmgr" || "$confirm" != "--confirm" ]]; then
    echo "Usage: $0 destroy-qmgr <QMGR> --confirm" >&2
    exit 1
  fi
  if [[ "$qmgr" == "QM1" || "$qmgr" == "MYQMGR" ]]; then
    echo "ERROR: Refusing to destroy protected baseline queue manager '${qmgr}'." >&2
    exit 1
  fi
  echo "Destroying demo Native HA queue manager '${qmgr}' across kc1, tejas1, tejas2..."
  for node in kc1 tejas1 tejas2; do
    echo "  [${node}] Disabling mqmonitor@${qmgr}.service and deleting ${qmgr}..."
    run_on_node "$node" "sudo -n systemctl disable --now 'mqmonitor@${qmgr}.service' 2>/dev/null || true; /opt/mqm/bin/endmqm -i '${qmgr}' 2>/dev/null || true; /opt/mqm/bin/dltmqm '${qmgr}' 2>/dev/null || true"
  done
  echo "Done: '${qmgr}' removed from all 3 nodes."
}

cmd_reset() {
  echo "Resetting demo state on ${QMGR_NHA}..."
  for node in kc1 tejas1 tejas2; do
    run_on_node "$node" "sudo -n systemctl start 'mqmonitor@${QMGR_NHA}.service'"
  done
  sleep 2
  local active
  active="$(find_active_node "$QMGR_NHA")" || { echo "ERROR: No Active node found for ${QMGR_NHA}" >&2; exit 1; }
  run_on_node "$active" "printf \"CLEAR QLOCAL('ISHANTI.DEMO.IN')\nCLEAR QLOCAL('ISHANTI.DEMO.OUT')\nCLEAR QLOCAL('ISHANTI.DEMO.DLQ')\n\" | /opt/mqm/bin/runmqsc '${QMGR_NHA}' || true"
  run_on_node "$active" "/opt/mqm/bin/dspmq -m '${QMGR_NHA}' -o nativeha -x"
}

case "${1:-}" in
  status)        cmd_status ;;
  verify-queues) cmd_verify_queues "${2:-$QMGR_NHA}" ;;
  put-test)      cmd_put_test "${2:-ISHANTI.DEMO.IN}" "${3:-$QMGR_NHA}" ;;
  get-test)      cmd_get_test "${2:-ISHANTI.DEMO.IN}" "${3:-$QMGR_NHA}" ;;
  failover)      shift; cmd_failover "$@" ;;
  failback)      cmd_failback "${2:-$QMGR_NHA}" ;;
  destroy-qmgr)  cmd_destroy_qmgr "${2:-}" "${3:-}" ;;
  reset)         cmd_reset ;;
  *)             usage; exit 1 ;;
esac
