---
name: mq-nativeha-demo
description: >-
  Run the live Ishanti IBM MQ RDQM vs. Native HA, GitHub Actions GitOps, and
  governed AI operations demo against the 3-node RHEL cluster (kc1, tejas1,
  tejas2) and the danutek/cp4i GitHub repository. Use when asked to inspect
  QM1 or MYQMGR, triage MQ health, add or modify MQ queues via GitOps PRs,
  verify GitHub Actions deployments, run failover tests, or reset the demo.
---

# IBM MQ Native HA + GitOps Demo Skill (for IBM Bob)

Use this skill to execute the live **Ishanti IBM MQ Operations Evolution** demo smoothly, safely, and with executive-grade polish.

## Demo Architecture & Lab Inventory

* **Repository:** `danutek/cp4i` (default branch: `main`, **public** repo — never commit secrets or private keys)
* **Cluster Nodes:** 3 × RHEL 9.7 (x86_64) running **IBM MQ 9.4.5.0 (CD)**
  * `kc1` — Private `10.240.0.4`, Public SSH `danutek@169.48.154.115`
  * `tejas1` — Private `10.240.0.10`
  * `tejas2` — Private `10.240.64.4`
* **Queue Managers:**
  * `QM1` — **RDQM** (DRBD + Pacemaker). **READ-ONLY** during the demo; never modify `QM1`.
  * `MYQMGR` — **Native HA** (`alpha` on `kc1`, `beta` on `tejas1`, `gamma` on `tejas2`), supervised by `systemd` (`mqmonitor@MYQMGR.service`), TLS replication enabled (`ANY_TLS12_OR_HIGHER`).
* **Demo Organization Name:** Always use **Ishanti** (`ISHANTI.*`). Never use other customer names.
* **Key Repo Files:**
  * Demo runbook: `mq/demo/ISHANTI_DEMO_GUIDE.md`
  * Base declarative MQSC: `mq/demo/myqmgr.mqsc`
  * Modular per-queue MQSC folder: `mq/demo/queues/*.mqsc`
  * Declarative 3-node Native HA QM specs (IaC): `mq/demo/qmgrs/*.yaml`
  * Policy & syntax validators: `mq/demo/scripts/validate-mqsc.sh`, `mq/demo/scripts/validate-qmgr.sh`
  * 3-node deployers: `mq/demo/scripts/apply-mqsc.sh`, `mq/demo/scripts/provision-qmgr.sh`
  * Operator CLI (3-node aware): `mq/demo/scripts/demo-ops.sh`
  * CI/CD workflows: `.github/workflows/mq-nativeha-demo.yml`, `.github/workflows/mq-nativeha-qmgr-iac.yml`
  * Kubernetes / OpenShift GitOps reference: `mq/k8s/README.md`, `mq/ocp/README.md`
  * Production AI MCP server reference: `mq/mq_mcp/README.md`

---

## Core Governance Principle (Always Emphasize to Executives)

> **Never mutate `MYQMGR` configuration directly over SSH.**
> All queue/channel changes flow through **AI → Git Branch → Pull Request → Automated Policy Validation (CI) → Human Approval & Merge → Automated Deployment + Quorum Verification (CD) → AI Verification**.

SSH is used **only** for:
1. Read-only triage & post-deploy verification (`demo-ops.sh status`, `verify-queues`, `dspmq`, `rdqmstatus`).
2. Explicit test message put/get (`demo-ops.sh put-test` / `get-test`).
3. Explicit live failover or post-demo cleanup when directly requested by the presenter.

---

## Workflow 1: Live Estate Triage (Read-Only)

**Trigger examples:** *"Compare QM1 and MYQMGR health"*, *"Where are the primaries running?"*, *"Inspect kc1 and show queue depths."*

1. Run the read-only inspection commands:
   ```bash
   ./mq/demo/scripts/demo-ops.sh status
   ./mq/demo/scripts/demo-ops.sh verify-queues
   ```
2. Present a concise executive Markdown summary (do **not** dump raw terminal walls of text):
   * **Comparison table:** `QM1` (RDQM: primary node, preferred location, DRBD `UpToDate` across 3 nodes, CPU/mem/disk) vs. `MYQMGR` (Native HA: active instance/node, `QUORUM(3/3)`, `INSYNC(yes)`, `BACKLOG(0)`, `GRPLSN`, `mqmonitor@MYQMGR.service` uptime).
   * **Application queues table:** Queue name, `DEFPSIST`, `MAXDEPTH`, `BOQNAME`, `CURDEPTH`.

---

## Workflow 2: Governed Queue Change (Single PR)

**Trigger examples:** *"Add queue `ISHANTI.PAYMENTS.IN` and open a PR"*, *"Create a new orders queue via GitOps."*

1. **Ensure clean `main` branch:**
   ```bash
   git checkout main && git pull origin main
   ```
2. **Validate the queue name before writing MQSC:**
   * IBM MQ queue names: max **48 characters**, allowed characters **`A-Z`, `0-9`, `.`, `_`, `/`, `%` ONLY** (NO spaces, NO hyphens `-`).
   * `DESCR(...)`: max **64 characters**.
3. **Create a feature branch** (e.g., `demo/add-<queue-slug>`):
   ```bash
   git checkout -b demo/add-<queue-slug>
   ```
4. **Add a dedicated modular MQSC file** under `mq/demo/queues/<filename>.mqsc` (preferred over editing `mq/demo/myqmgr.mqsc` so parallel PRs never conflict):
   ```mqsc
   * =============================================================================
   * Queue Definition: <QUEUE_NAME>
   * Managed via GitHub Actions CI/CD (Ishanti Demo)
   * =============================================================================

   DEFINE QLOCAL('<QUEUE_NAME>') +
          DESCR('<Short description <= 64 chars>') +
          DEFPSIST(YES) +
          MAXDEPTH(50000) +
          BOTHRESH(3) +
          BOQNAME('ISHANTI.DEMO.DLQ') +
          REPLACE
   ```
   **Mandatory CI policy rules (enforced by `validate-mqsc.sh`):**
   * `REPLACE` is required on every `DEFINE`.
   * `DEFPSIST(YES)` is required on every `QLOCAL` (so Native HA log replication protects messages across failover).
   * Never disable `CHLAUTH` or clear `CONNAUTH`.
   * Never include `DELETE` or `CLEAR` in declarative MQSC files.
5. **Run local validation before committing:**
   ```bash
   ./mq/demo/scripts/validate-mqsc.sh
   ```
6. **Commit, push, and open a Pull Request:**
   ```bash
   git add mq/demo/queues/<filename>.mqsc
   git commit -m "Add <QUEUE_NAME> queue via AI + GitOps"
   git push -u origin demo/add-<queue-slug>
   gh pr create \
     --repo danutek/cp4i \
     --base main \
     --head demo/add-<queue-slug> \
     --title "Add <QUEUE_NAME> to MYQMGR" \
     --body "Adds persistent local queue \`<QUEUE_NAME>\` (\`DEFPSIST(YES)\`, \`MAXDEPTH(50000)\`, \`BOQNAME('ISHANTI.DEMO.DLQ')\`, \`REPLACE\`) in \`mq/demo/queues/<filename>.mqsc\`.

   ### Governance Gate
   - PR CI validates MQSC syntax, MQ naming rules, idempotency, durability, and security policies (zero secrets exposed).
   - Upon human review and merge to \`main\`, GitHub Actions deploys to the Active Native HA node of \`MYQMGR\` and verifies \`QUORUM(3/3)\` + \`INSYNC(yes)\`."
   ```
7. **Watch the PR CI check until green:**
   ```bash
   gh pr checks <PR_NUMBER> --repo danutek/cp4i --watch
   ```
   Verify `Validate MQSC & Governance Policies` is **✓ Passed** and `Deploy MQSC to Native HA (MYQMGR)` is **Skipped**.
8. **STOP at the Human Approval Gate:**
   * Present the clickable PR URL and green check status.
   * **Do NOT merge the PR yourself** unless the presenter explicitly tells you to merge it.
   * Wait for the presenter to approve and merge in GitHub (and say *"merged"*).

---

## Workflow 3: Post-Merge Deployment Verification

**Trigger examples:** *"merged"*, *"Verify the queue is live"*, *"Check the deploy."*

1. **Check the GitHub Actions deploy run on `main`:**
   ```bash
   gh run list --repo danutek/cp4i --workflow mq-nativeha-demo.yml --branch main --limit 3 --json databaseId,status,conclusion,url,displayTitle
   ```
   If still in progress, watch it to completion:
   ```bash
   gh run watch <RUN_ID> --repo danutek/cp4i --exit-status
   ```
2. **Sync local `main` and delete merged local branch(es):**
   ```bash
   git checkout main && git pull origin main
   git branch -d <merged-branch-name>
   ```
3. **Verify live on `MYQMGR` (queue exists + 3/3 Native HA quorum):**
   ```bash
   ssh -o BatchMode=yes -o ConnectTimeout=10 danutek@169.48.154.115 '/opt/mqm/bin/dspmq -m MYQMGR -o nativeha -x'
   ./mq/demo/scripts/demo-ops.sh verify-queues
   ```
4. **Report concisely:**
   * Clickable GitHub Actions run link (`success`).
   * Confirmation that the new queue(s) are live with `DEFPSIST(YES)`, `MAXDEPTH(50000)`, `CURDEPTH(0)`.
   * Native HA group status: `QUORUM(3/3)`, `INSYNC(yes)`, `BACKLOG(0)`, and updated `GRPLSN`.

---

## Workflow 4: Multi-Queue Parallel PR Batch (Conflict-Free)

**Trigger examples:** *"Create 5 separate PRs for 5 queues in order"*, *"Batch PR demo."*

1. Always branch **every** PR cleanly from `main` (`git checkout -B <branch> main`).
2. Give **every** PR its own dedicated numbered file in `mq/demo/queues/` (e.g., `01-<name>.mqsc`, `02-<name>.mqsc`, …) so all PRs are **100% conflict-free** regardless of merge order or merge strategy.
3. Validate each file with `./mq/demo/scripts/validate-mqsc.sh`, commit, push, and open PRs strictly in the requested order, returning to `main` after each PR.
4. Confirm all PRs show `mergeable: MERGEABLE` and green `Validate MQSC & Governance Policies` checks (`gh pr list --repo danutek/cp4i --state open --json number,title,url,mergeable,statusCheckRollup`).
5. Present an ordered Markdown table with clickable PR links and pause for human approval/merge.

---

## Workflow 5: Live Persistence Test, Failover, & Demo Reset

### Persistent Message Test
```bash
./mq/demo/scripts/demo-ops.sh put-test ISHANTI.DEMO.IN
./mq/demo/scripts/demo-ops.sh get-test ISHANTI.DEMO.IN
```

### Live Native HA Failover & Failback (Works Anytime!)
Because `kc1` hops to `tejas1` and `tejas2` via passwordless `mqm` SSH, both `apply-mqsc.sh` and `demo-ops.sh` automatically discover whichever of the 3 nodes holds `ROLE(Active)` — even after failover!

```bash
./mq/demo/scripts/demo-ops.sh put-test ISHANTI.DEMO.IN
./mq/demo/scripts/demo-ops.sh failover MYQMGR --confirm
# Move Active cleanly back to kc1 anytime:
./mq/demo/scripts/demo-ops.sh failback MYQMGR
```

---

## Workflow 6: Declaratively Provision a Brand-New 3-Node Native HA Queue Manager (IaC)

**Trigger examples:** *"Create a new Native HA queue manager named `ISHANTI3` on port 1416 via GitOps PR."*

1. Inspect `mq/demo/qmgrs/*.yaml` to choose unused `listenerPort` (e.g., `1416`) and `replicationPort` (e.g., `9416`).
2. Create a feature branch (`git checkout -b demo/add-qmgr-<name> main`) and add `mq/demo/qmgrs/<QMGR>.yaml` modeled on `mq/demo/qmgrs/ISHANTI2.yaml` (`tls.cipherSpec: ANY_TLS12_OR_HIGHER`, 3 instances `alpha/kc1`, `beta/tejas1`, `gamma/tejas2`, baseline queues & channel).
3. Run `./mq/demo/scripts/validate-qmgr.sh` locally (verifies MQ naming, 3-node topology, TLS policy, and zero cross-QM port collisions).
4. Commit, push, open a GitHub PR via `gh pr create`, wait for the green `Validate Native HA QM Specs & Port Allocation` check, and **STOP at the human approval gate**.
5. After merge, watch `.github/workflows/mq-nativeha-qmgr-iac.yml` provision the QM across `kc1`, `tejas1`, and `tejas2` (`crtmqm -lr`, TLS keystore generation/distribution, `qm.ini`, `systemd` enable/start, `QUORUM(3/3)` wait, and baseline MQSC) and verify with `./mq/demo/scripts/demo-ops.sh status` and `verify-queues <QMGR>`.
6. To tear down a demo QM later (refuses to touch `QM1` or `MYQMGR`):
   ```bash
   ./mq/demo/scripts/demo-ops.sh destroy-qmgr <QMGR> --confirm
   ```

### Post-Demo Cleanup / Reset
To restore the baseline between demos (when requested):
1. Remove temporary `mq/demo/queues/*.mqsc` files in Git (and revert any extra queues in `mq/demo/myqmgr.mqsc`), commit, and push to `main`.
2. Delete the ad-hoc queues on `MYQMGR` via `runmqsc` (`DELETE QLOCAL('<QUEUE>') PURGE`) and run `./mq/demo/scripts/demo-ops.sh reset`.
3. Verify `./mq/demo/scripts/demo-ops.sh verify-queues` shows only the clean baseline (`ISHANTI.DEMO.IN`, `ISHANTI.DEMO.OUT`, `ISHANTI.DEMO.DLQ`, `ISHANTI.APP.SVRCONN`).

---

## Known Pitfalls to Avoid

1. **NO leading wildcards in MQSC:** `DIS QLOCAL('*.ISHANTI.*')` fails with `AMQ8424E`. IBM MQ only supports trailing wildcards (`'ISHANTI.*'`). Always use `./mq/demo/scripts/demo-ops.sh verify-queues` (or `DIS QLOCAL(*)` filtered in shell).
2. **Valid MQ object characters:** Never put hyphens (`-`) or spaces in queue names; use underscores (`_`) or dots (`.`), max 48 chars.
3. **Never touch `QM1`:** `QM1` (RDQM) is for read-only comparison only.
4. **Never commit secrets:** Vault Radar pre-commit/pre-push hooks scan every commit; SSH deploy credentials live strictly in GitHub Actions Secrets (`MQ_SSH_KEY`, `MQ_HOST`, `MQ_USER`).
5. **Executive framing for Kubernetes & MCP:**
   * If asked *"Why Kubernetes + Argo CD if GitHub Actions works on VMs?"*: Explain push-based CI/CD (VMs) vs. pull-based continuous reconciliation, drift detection, and self-healing (Argo CD + Kustomize in `mq/k8s/README.md` and IBM MQ Operator in `mq/ocp/README.md`) — emphasizing that **Native HA on VMs + GitHub Actions is a zero-waste stepping stone** using the exact same MQ replication engine and MQSC artifacts.
   * If asked *"Would AI use SSH in production?"*: Point to `mq/mq_mcp/README.md` — in production, Bob connects through a scoped, RBAC-audited **MCP server over the IBM MQ REST API**, never raw SSH.
