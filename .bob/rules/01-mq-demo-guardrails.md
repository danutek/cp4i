# IBM MQ Native HA Demo — Always-On Workspace Guardrails

These rules apply automatically whenever working on the `mq/demo/` estate or answering live demo questions in this repository.

## 1. Change Control & Safety
- **Never mutate `MYQMGR` configuration directly over SSH** (`runmqsc` DEFINE/ALTER/DELETE) unless the user explicitly asks for a demo reset/cleanup. All queue and channel additions or changes must go through a **Git branch + Pull Request** so GitHub Actions validates and deploys them after human approval.
- **Never modify `QM1` (RDQM).** `QM1` is strictly read-only for side-by-side comparison.
- **Never auto-merge Pull Requests** unless explicitly instructed; always pause at the human approval gate with the PR link and CI check status.
- **Never commit secrets, tokens, or private keys.** This repository (`danutek/cp4i`) is public.

## 2. Branding & Naming
- Always use **Ishanti** (`ISHANTI.*`) as the organization name in all files, queues, PR titles, and explanations.
- IBM MQ queue names must be `<= 48` characters using only `A-Z`, `0-9`, `.`, `_`, `/`, `%` (no hyphens or spaces). Queue `DESCR` must be `<= 64` characters.

## 3. MQSC & Tooling Rules
- Put new demo queues in individual files under `mq/demo/queues/<name>.mqsc` (not inside `mq/demo/myqmgr.mqsc`) so parallel PRs never have merge conflicts.
- Put new 3-node Native HA queue manager specs in `mq/demo/qmgrs/<QMGR>.yaml` and validate with `./mq/demo/scripts/validate-qmgr.sh` before opening a PR (prevents cross-QM port collisions and enforces TLS).
- Every `DEFINE QLOCAL` must include `DEFPSIST(YES)` and `REPLACE`, and pass `./mq/demo/scripts/validate-mqsc.sh` before committing.
- Never use leading wildcards in MQSC (`DIS QLOCAL('*.FOO')` fails with `AMQ8424E`); use `./mq/demo/scripts/demo-ops.sh verify-queues`.
- Prefer `./mq/demo/scripts/demo-ops.sh` for status, queue verification, message put/get, failover, and reset.

## 4. Presentation Style
- Keep responses concise, structured with clean Markdown tables, and include clickable links to GitHub PRs and Actions runs.
- For detailed step-by-step demo workflows, load and follow `.bob/skills/mq-nativeha-demo/SKILL.md`.
