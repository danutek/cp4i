# Architecture Proposal: IBM Bob + MCP for Legacy-to-NGDC MQ Migration

**Prepared for:** Paul Sullivan, Callum Jackson, Nick Glowacki, and Asif  
**Prepared by:** Daniel Cogswell  
**Objective:** Collapse MQ application migration cycles from 15–47 days to hours by pairing IBM Bob with a deterministic Model Context Protocol (MCP) server integrating IR360, live PCF, and Prometheus telemetry.

---

## 1. Architectural Thesis: Separating Reasoning from Fact-Finding

Previous discovery demos failed (e.g., finding only 6 of 180 queues) because they treated MQ as a flat inventory list or relied on an LLM to infer complex dependencies. In a mission-critical banking estate, an LLM should **never** guess topology or manually transcribe 50–80+ object attributes.

This architecture enforces a strict three-tier separation of concerns:
1. **Cognitive & Orchestration Layer (IBM Bob + `skill.md`):** Interprets engineer intent, applies codified Wells Fargo migration rules, explains anomalies, and guides the engineer through the workflow.
2. **Deterministic Tooling Layer (MQ Migration MCP Server):** Executes exact graph traversal (recursive alias resolution, XMIT/channel hopping), hydrates full PCF attributes, corroborates Prometheus telemetry, and validates parameter transformations deterministically in code.
3. **Governed Execution Boundary (Human Approval $\rightarrow$ Orcha / MQSC):** The AI and MCP layer operate strictly **read-only** against production MQ. All changes are output as validated, diff-checked Orcha payloads or MQSC scripts that pass through existing bank RBAC, change control, and audit pipelines.

---

## 2. High-Level System Architecture

```text
+-----------------------------------------------------------------------------+
|                        MIGRATION ENGINEER (Human-in-the-Loop)               |
|         Natural-language queries, exception triage, diff sign-off           |
+--------------------------------------+--------------------------------------+
                                       |
                                       v
+-----------------------------------------------------------------------------+
|                     COGNITIVE & GUARDRAIL LAYER (IBM Bob)                   |
|  +---------------------------------+   +---------------------------------+  |
|  |       IBM Bob Agent Loop        |   |    Codified Rulebooks (skill.md)|  |
|  |  - Intent parsing & planning    |<->|  - Naming standards & patterns  |  |
|  |  - Multi-step tool chaining     |   |  - Type conversion matrices     |  |
|  |  - Human-readable summaries     |   |    (e.g., Local -> Remote Q)    |  |
|  +----------------+----------------+   |  - Pre/post-cutover checklists  |  |
|                   |                    +---------------------------------+  |
+-------------------|---------------------------------------------------------+
                    | Model Context Protocol (MCP - JSON-RPC)
                    v
+-----------------------------------------------------------------------------+
|                DETERMINISTIC INTEGRATION LAYER (MQ MCP Server)              |
|                                                                             |
|  +-------------------+  +-------------------+  +-------------------------+  |
|  | Topology & Graph  |  | Integrity &       |  | Parameter & Payload     |  |
|  | Engine            |  | Telemetry Engine  |  | Engine                  |  |
|  | - Recursive alias |  | - Missing XMITs   |  | - 80+ attr hydration    |  |
|  | - XMIT/Chl hops   |  | - Broken aliases  |  | - Type conversion rules |  |
|  | - App role tags   |  | - Active vs. dead |  | - Orcha JSON / MQSC gen |  |
|  |   (Relay/Hub/etc) |  |   traffic scoring |  | - Pre/Post cutover diff |  |
|  +---------+---------+  +---------+---------+  +------------+------------+  |
|            |                      |                         |               |
|            v                      v                         v               |
|  +-------------------+  +-------------------+  +-------------------------+  |
|  |  IR360 Connector  |  | Prometheus Client |  | Read-Only PCF Adapter   |  |
|  |  (Inventory API / |  | (PromQL Queries)  |  | (Targeted MQCMD_INQUIRE |  |
|  |   SQL Read)       |  |                   |  |  + Short-TTL Cache)     |  |
|  +---------+---------+  +---------+---------+  +------------+------------+  |
+------------|----------------------|-------------------------|---------------+
             |                      |                         |
             v                      v                         v
+--------------------+  +-----------------------+  +--------------------------+
|     IR360 DB       |  |    Prometheus DB      |  |    Legacy & NGDC MQ      |
| - Full QM/Obj list |  | - ~95% estate coverage|  |    Queue Managers        |
| - Real-time sync   |  | - Msg rates, depths,  |  | - Live 50-80+ attributes |
| - Fast coarse index|  |   channel status      |  | - Fallback status (5%)   |
+--------------------+  +-----------------------+  +--------------------------+
                                                              ^
                                                              | (Write Path)
+-------------------------------------------------------------|---------------+
|                     GOVERNANCE & EXECUTION BOUNDARY                         |
|  [Validated Diff & Manifest] --> [Engineer Approval] --> [Orcha / MQSC]     |
|     (100% existing RBAC, Change Management, and Compliance Audit Trail)     |
+-----------------------------------------------------------------------------+
```

---

## 3. Data Source Integration Strategy

No single data source has the complete picture. The MCP server fuses all three sources so each is used for what it does best:

| Data Source | Role in Architecture | What It Provides | How MCP Uses It |
| :--- | :--- | :--- | :--- |
| **IR360** | **Coarse Index & Cross-QM Map** | Real-time synced catalog of every Queue Manager and MQ object across the estate. | Fast initial app lookup, cross-QM relationship mapping, and recursive alias/remote/XMIT graph building without hammering live QMs. |
| **Live PCF Adapter** | **Deep Attribute Hydration** | Full 50–80+ native MQ properties per object (`MQCMD_INQUIRE_Q`, `MQCMD_INQUIRE_CHANNEL`, `MQCMD_INQUIRE_Q_MGR`, `MQCMD_INQUIRE_AUTH_REC`) plus `Q_STATUS` fallback. | Called **only** for the scoped objects in the target migration wave (never estate-wide wildcards) to guarantee 100% parameter fidelity. |
| **Prometheus DB** | **Behavioral & Traffic Truth** | Time-series observability (~95% rollout): enqueue/dequeue rates, queue depth trends, active channel throughput, error spikes. | Separates live financial traffic from dormant/abandoned queues before migration, and verifies real message flow immediately after cutover. |

---

## 4. Mapping the 5 Core Capabilities to the Architecture

### Capability 1: Complete App-to-Object Discovery (Closing the 6-of-180 Gap)
* **MCP Tools:** `discover_app_footprint(app_id)`, `trace_dependency_graph(qm, object)`
* **Workflow:**
  1. Queries **IR360** for all objects matching the application naming/ownership conventions.
  2. Runs deterministic **recursive traversal** across Alias $\rightarrow$ Base/Remote $\rightarrow$ XMITQ $\rightarrow$ Sender/Receiver Channels $\rightarrow$ Target QMs (capturing indirect objects and Relay apps that flat searches miss).
  3. Classifies every discovered entity by role (Source, Sink, Relay, Hub, Mega-Hub) and migration pattern.
* **Output:** A complete, verifiable dependency manifest and blast-radius report in seconds.

### Capability 2: Pre-Migration Integrity & Traffic Corroboration
* **MCP Tools:** `run_integrity_checks(manifest)`, `corroborate_telemetry(manifest, lookback_days)`
* **Workflow:**
  1. Evaluates the discovered manifest against deterministic integrity rules: broken remote queue targets, missing XMIT queues, dangling alias chains, and invalid references.
  2. Queries **Prometheus** (e.g., 30/90-day lookback) to tag each object as `ACTIVE`, `INTERMITTENT`, or `DORMANT`.
  3. For the ~5% of QMs not yet on Prometheus, falls back to **PCF** (`MQCMD_INQUIRE_Q_STATUS` checking `LGETDATE`/`LPUTDATE` and `CURDEPTH`).
* **Output:** Prioritized pre-migration cleanup list—preventing teams from migrating dead queues or carrying broken references into NGDC.

### Capability 3: Full PCF Parameter Carry-Over & Type Conversion
* **MCP Tools:** `hydrate_pcf_attributes(manifest)`, `transform_object_specs(hydrated_manifest, target_pattern)`
* **Workflow:**
  1. The **Read-Only PCF Adapter** pulls all 50–80+ properties for every object in scope (including security/auth records, trigger settings, `MAXDEPTH`, `DEFPSIST`, `BOQNAME`, etc.).
  2. Applies codified transformation matrices defined in `skill.md` when object types change (e.g., converting a **Local Queue** to a **Remote Queue** drops local-only storage parameters, maps `RNAME`/`RQMNAME`/`XMITQ`, and flags required updates to downstream channels and target QMs).
* **Output:** A normalized target specification and a side-by-side parameter delta table highlighting every retained, modified, dropped, or newly required attribute.

### Capability 4: Governed Script & Orcha Payload Generation
* **MCP Tools:** `generate_orcha_payload(target_spec)`, `generate_mqsc_bundle(target_spec)`, `validate_against_guardrails(payload)`
* **Workflow:**
  1. Deterministic templates render exact **Orcha JSON payloads** and/or **MQSC change scripts** (along with matching rollback scripts).
  2. A pre-flight validator checks every generated artifact against `skill.md` enterprise guardrails (naming compliance, DR/HA flags, non-default critical attributes).
  3. **IBM Bob** presents the human-readable summary, risk flags, and exact diff to the engineer for approval.
* **Output:** Ready-to-execute, compliance-verified deployment packages handed off to Orcha or standard change pipelines—collapsing days of manual form entry into minutes.

### Capability 5: Post-Cutover Validation & Decommission Readiness
* **MCP Tools:** `verify_cutover_state(manifest)`, `generate_decommission_plan(manifest)`
* **Workflow:**
  1. Queries **Live PCF** on the new NGDC QMs to confirm every object was created with exact attribute parity against the target spec.
  2. Queries **Prometheus** to verify active message flow on the new estate and confirm traffic has drained to zero on the legacy queues/channels.
  3. Flags any unexpected dead-letter queue (DLQ) growth or backout spikes immediately.
* **Output:** Go/No-Go verification report and an automated, safe decommission script for legacy objects once the soak period completes.

---

## 5. Key Design Considerations & Enterprise Guardrails

1. **Strict Read-Only AI Posture (Zero Blast Radius):**
   * The MCP server connects to IR360, Prometheus, and MQ Queue Managers using **read-only service accounts** (e.g., MQ `dsp`/`inq` authorities only).
   * Neither IBM Bob nor the MCP server holds credentials to execute `DEFINE`, `ALTER`, or `DELETE` against production MQ. Orcha remains the single governed execution plane.
2. **Protecting Production QMs from PCF Overhead:**
   * Running broad PCF wildcard inquiries against high-throughput financial Queue Managers can impact performance.
   * **Mitigation:** Use **IR360** for all broad discovery. Restrict **PCF** calls strictly to targeted, single-object or scoped-list inquiries for the active migration wave, backed by a short-TTL cache (e.g., 5–15 minutes) and rate limiting in the PCF adapter.
3. **Deterministic Code Over LLM Guessing:**
   * Graph traversal, recursive alias resolution, 80-parameter comparisons, and JSON schema validation must execute in **deterministic Python/SQL inside the MCP server**.
   * **IBM Bob** is used for what LLMs excel at: orchestrating multi-tool workflows, interpreting edge cases against `skill.md`, explaining *why* a downstream channel must change, and interacting naturally with the engineer.
4. **Handling the 5% Observability Gap:**
   * Because Prometheus covers ~95% of the estate, the Telemetry Engine explicitly tracks data provenance (`source: prometheus` vs. `source: pcf_status_fallback` vs. `source: unknown`) so engineers never mistake missing telemetry for an inactive queue.
5. **Rapid Time-to-Value (Meeting Asif’s Immediate Timeline):**
   * Because the MCP architecture is modular, we do not need to wait for a monolithic platform build.
   * **Phase 1 (Immediate):** Stand up the MCP server with IR360 + Read-Only PCF + `skill.md` rules to deliver **Capabilities 1, 2, and 3** (complete discovery, integrity checks, and full parameter carry-over) right away.
   * **Phase 2 (Fast Follow):** Wire in Prometheus corroboration, Orcha JSON payload emitters, and post-cutover diffing (**Capabilities 4 and 5**).