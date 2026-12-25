---
name: paseo-monitor
description: Monitor a long-running job, wait for a Slurm job, watch a Globus transfer, report when done, avoid going stale, stop polling, and report observed state changes through a cheap bounded watcher.
---

# paseo-monitor

Use `paseo-monitor` when the target is long-running and the completion check is
mechanical. Register one watch, record the resume context, then return to the
main task. The tool observes and records state changes; delivery is best-effort
and the caller owns liveness.

The production implementation is a Python 3.8-compatible standard-library
executable. The prior POSIX shell implementation remains at
`bin/paseo-monitor.sh` as the one-release rollback path.

Reports deliver through Paseo's native message queue (`paseo send --behavior queue --no-wait`) by default whenever a recipient is set.
For cluster work, read `cluster-access`: cadence is bounded by facility policy.

## Minimum viable watch

```sh
paseo-monitor watch --kind slurm --host cannon --job 24211558 --deadline +3600
# Or locally on a Slurm cluster (no SSH; --host omitted or --host local):
paseo-monitor watch --kind slurm --job 24211558 --deadline +3600
```

`--report-to` defaults to `$PASEO_AGENT_ID`. Whenever `--report-to` is set (explicitly or via `$PASEO_AGENT_ID`), reports deliver through Paseo's native queue (`paseo send --behavior queue --no-wait`) by default; pass `--deliver none` (or `--report-to ""`) to record locally without delivery.
`status` reports `delivery=none-configured` and omits delivery-attempt fields when no backend is configured; reports remain in the local watch log only.

### Sandboxed callers

Sandboxed callers can register remote watches even when their environment
cannot perform the registration probe. In that case, registration prints an
expected WARN, creates a genuinely live watch, and the first observation comes
from the sweeper rather than registration. The sweeper is intentionally
unsandboxed under `launchd`, so it can reach the cluster when the caller
cannot. The WARN describes the caller's probe limitation; it is not a fault.

The tool does not add `-o ControlMaster=no`: `PLAN.md` requires respecting
the user's SSH configuration, and disabling the socket would only address one
of the two sandbox restrictions, not the DNS restriction.

`paseo-monitor version` or `paseo-monitor --version` prints the release version.

## Ownership and removal

`ls` and `status` show `owner=`, `report_to=`, and `ours=yes|no`. Use
`status --mine` to list only live watches owned by `$PASEO_AGENT_ID`; plain
`status` lists all live watches and `status <id>` resolves one watch. `rm <id>`
removes only the caller's watch; `rm --all` is scoped to the caller. Use
`rm --all-agents` for cross-owner removal: it lists every live watch with
owner, `report_to`, and target before removing them. There is no interactive
prompt: the caller is an unattended agent, and a prompt would hang it rather
than protect it. Each removal prints the deleted watch with owner,
`report_to`, and target.

Removed watches move to a graveyard retained under the same 30-day `reap` TTL.
`status <id>` and `log <id>` continue to resolve the removed watch. A queued
report can outlive its watch, so the envelope's `log=` citation pointer must
keep resolving after removal.

Removal is not reversible by re-registering the target: a third party can
create a new watch, but cannot recover the removed watch's `report_to`,
`deliver`, `context`, `prohibit`, `labels`, or `deadline` into that new
registration.

The tool never creates Paseo schedules or spawns agents. The former
`--failsafe`, `--provider`, `--max-runs`, and `--expires-in` options are
removed and rejected with exit 2.

## Reports

After the synchronous registration probe succeeds, reports arrive as follows:

| Class | When |
| --- | --- |
| `started` | At registration by default for a non-terminal first observation: `old=(none)`, `new=<first observed token>`. |
| `transition` | On an intermediate token change only when `--report-transitions` is enabled; `--report-on` enables this and narrows it to selected tokens. |
| `terminal` | On a terminal token change, including a terminal first observation. |
| `deadline` | When the deadline arrives before a terminal observation: `old=<last token>`, `new=DEADLINE`. |
| `health` | On an unobservable probe: protocol failure reports immediately; repeated auth/config or network failures report after three consecutive failures, with auth/config then parking the watch. |
| `watch-removed` | On explicit `rm <id>` or `rm --all` when an active watch still owes a report; no target `old`/`new` claims, with the last observation retained in `detail`. |
| `exhausted` | Once `--max-fires N` is reached: `new=MAX-FIRES-REACHED`; observation and log recording continue. |

`--no-start-report` suppresses the default `started` report. A terminal first
observation subsumes `started`, so it emits only the terminal report. `started`
is exempt from `--max-fires` and does not increment `fires`; the cap bounds
change reports, leaving `--max-fires 1` available for the terminal report.

All lifecycle classes (`started`, `terminal`, `deadline`, `health`, `watch-removed`,
and `exhausted`) bypass `--report-on` and `--report-transitions`. A registration
delivery failure warns with the backend's stderr and records `undelivered`.
Transient or unclassified failures keep the watch in `delivery-failed` and
retry with backoff until the watch deadline (every sweep for the first 10, then
every 10th sweep); `unroutable` is reserved for a confirmed absent, ambiguous,
or archived recipient (`Agent not found`, `ambiguous agent`, or
`agent is archived`). While `undelivered` or `unroutable`, sweeps keep probing
and recording state changes locally; only the latest pending report is kept
(intermediate transitions may be dropped, while the terminal report is kept),
and delivery stays parked when `unroutable` until `poke` re-sends it. Delivery
is best-effort: a `paseo send` that times out after Paseo already queued the
message can deliver twice.

Removing a watch that already reported stays silent; terminal, expired, and
parked watches have already reported. `reap` stays silent because it removes
only terminal or expired watches.

## Kind table

The table below is also emitted by `paseo-monitor kinds` and `paseo-monitor
--help`. Copy the invocation that matches the target.

Every watch requires `--deadline <when>`; malformed deadline values are rejected separately.

| Kind | Description | Parameters | Floor | Default interval | Copy-pasteable invocation |
| --- | --- | --- | --- | --- | --- |
| `slurm` | Slurm job state | `[--host <host|local>] --job <id> [--report-transitions] [--report-on <tokens>] [--with-reason] --deadline <when>` | 120s | 600s terminal-only, 300s transitions | `paseo-monitor watch --kind slurm --job 24211558 --deadline +3600` (local) or `--host cannon` (SSH) |
| `pbs` | PBS job state | `--host <host> --job <id> [--report-transitions] [--report-on <tokens>] --deadline <when>` | 120s | 600s terminal-only, 300s transitions | `paseo-monitor watch --kind pbs --host polaris --job 123.server --deadline +3600` |
| `globus` | Globus transfer status | `--task <id> --deadline <when>` | 60s | 300s | `paseo-monitor watch --kind globus --task TASK-ID --deadline +3600` |
| `agent` | Paseo agent status | `--agent <id> [--report-on <tokens>] [--dwell <sweeps>] --deadline <when>` (default dwell: 2) | 60s | 60s | `paseo-monitor watch --kind agent --agent AGENT-ID --report-on BLOCKED-PERMISSION,CLOSED,ARCHIVED --deadline +3600` |
| `file-exists` | Absence / receipt pattern; job-id-keyed watches cannot observe a target that never entered the queue | `--path <receipt-path> [--host <host>] --deadline <when>` | 60s local, 120s remote | 60s local, 120s remote | `paseo-monitor watch --kind file-exists --path /scratch/run/receipt --deadline +3600` |
| `git-ref` | Git ref SHA | `--remote <remote> --ref <ref> --deadline <when>` | 60s | 120s | `paseo-monitor watch --kind git-ref --remote ORIGIN --ref refs/heads/main --deadline +3600` |
| `pr-merge` | Pull request merge state | `--repo <owner/repo> --pr <number> --deadline <when>` | 60s | 300s | `paseo-monitor watch --kind pr-merge --repo OWNER/REPO --pr 123 --deadline +3600` |
| `script` | Custom executable | `--script <file> --reason "<why no kind fits>" --deadline <when>` | 60s | 60s | `paseo-monitor watch --script ./probe.sh --reason "custom direct-argv check" --terminal DONE --deadline +3600` |

`pr-merge` treats both `MERGED` and `CLOSED` as terminal. `CLOSED` is an
observed unmerged human-gate decision, so leaving it active would poll forever
until the deadline instead of reporting the gate outcome.

Agent watches default to `--dwell 2`; the setting remains specific to this kind.

Examples:

```sh
paseo-monitor watch --kind slurm --host cannon --job 24211558 \
  --report-to "$PASEO_AGENT_ID" \
  --context 'target=24211558 changed=queued; item=0fc2d958; sha=0123456789abcdef0123456789abcdef01234567; branch=main; purpose=wait for outputs; next-owner=caller; evidence=artifact:/path/to/receipt; prohibitions=no polling, no unstated verdicts'

paseo-monitor watch --kind globus --task TASK-ID \
  --context 'target=TASK-ID changed=active; item=ITEM-ID; sha=FULL_SHA; branch=BRANCH; purpose=wait for transfer; next-owner=caller; evidence=artifact:/path/to/receipt; prohibitions=no polling'

paseo-monitor watch --kind agent --agent AGENT-ID --report-on BLOCKED-PERMISSION,CLOSED,ARCHIVED --dwell 2

paseo-monitor watch --kind file-exists --path /scratch/run/receipt --host cannon \
  --context 'target=/scratch/run/receipt changed=absent; item=ITEM-ID; sha=FULL_SHA; branch=BRANCH; purpose=wait for receipt; next-owner=caller; evidence=artifact:/path/to/plan; prohibitions=no inferred completion'

paseo-monitor watch --script ./probe.sh --reason "the target needs a custom direct-argv check" \
  --terminal DONE --context 'target=custom-id changed=running; item=ITEM-ID; sha=FULL_SHA; branch=BRANCH; purpose=wait for custom result; next-owner=caller; evidence=artifact:/path/to/log; prohibitions=no shell-string execution'
```

`file-exists` emits `ABSENT` or `EXISTS`. Use it as the absence / receipt
pattern, keyed to a pre-agreed receipt path:

```sh
paseo-monitor watch --kind file-exists --path /scratch/run/receipt --deadline +3600
```

Job-id-keyed watches cannot observe a target that never entered the queue.
An `ABSENT -> EXISTS` edge reports successful appearance; `ABSENT` through the
deadline produces one deadline event, which covers a synchronously rejected
submission with no job id. With `--host`, the probe uses SSH `BatchMode` and
`ConnectTimeout` and follows remote auth parking and facility cadence floors.

The `--context` resume format is required: target id and what changed; Task
Orchestrator item id; exact full SHA and branch; why or purpose; who owns the
next action; one evidence line citing an artifact; and prohibitions. `branch`
and `sha` are recommended label keys for `--label`, never CLI flags.

Other common watch options are `--max-fires N`, `--no-start-report`, and
`--deliver paseo|none|COMMAND` (`--deliver paseo-queue` is accepted as a
deprecated alias of native delivery with a warning); the complete syntax is
shown by `paseo-monitor --help`.

### Labels and prohibitions

At registration the tool harvests `role`, `job`, `item`, and `lane` from the
caller's Paseo agent metadata when the CLI exposes them, and echoes them in
reports. Add other metadata with repeated `--label k=v`; `branch` and `sha`
are recommended label keys, not dedicated flags. If the installed Paseo CLI
does not expose labels in `inspect --json`, harvesting is empty and explicit
`--label` remains the reliable path.

`--prohibit` is an opaque courier field. It is copied into the fixed,
front-loaded `PROHIBITIONS` report slot; the tool does not interpret or enforce it. Use it only for unconditional,
target-scoped constraints such as “never scancel job 42124320”. Conditional
or situational constraints belong in Task Orchestrator notes, referenced by a
pointer. Without the prohibition, a fresh context may helpfully retry.

## Required liveness ritual

Treat this as one caller-owned backstop, not separate optional habits:

1. At every turn start, run `paseo-monitor status`. Its `last-sweep-age` header
   lets the caller detect a dead or stale sweeper.
2. When the tool reports a terminal change, it retains the terminal state and
   stops probing that watch.
3. If the caller's own heartbeat fires first, run `paseo-monitor status <id>`
   before doing anything else, then inspect `paseo-monitor log <id>`.

Delivery is best-effort. A report in the watch log is evidence that observation
and report recording happened; it is not evidence that another process acted.
Do not over-trust the delivery path.

## Agent and custom-probe gaps

The `agent` probe cannot distinguish a stopped read from a normally idle read:
`Status=idle`, no pending permissions, and no archive field are byte-identical.
It reports `went idle`, not a completion verdict. Use an absence watch on a
receipt or checkpoint as the workaround when the artifact is authoritative.

A `--script` probe is snapshotted at registration and exec'd directly as argv.
A user script that merely invokes bare `ssh host squeue` inherits raw ssh and
remote exit-code ambiguity; its output and health code must follow the probe
contract (`TOKEN [detail]`, exit 0 for an observation). Recommend
`ControlPersist` in SSH configuration to reduce connection overhead; the tool
does not manage sockets.

## Recovery commands

```sh
paseo-monitor status [<id>]
paseo-monitor log <id> [-n N] [-f]
paseo-monitor poke <id>
paseo-monitor ls
paseo-monitor rm <id> | --all
paseo-monitor reap
`poke` probes out of band, resumes a parked watch, and clears `unroutable`
delivery parking so the latest pending report (including a terminal state
recorded while `unroutable`) can be retried. For an unroutable watch, fix the
recipient before poking. `reap` removes only watches whose terminal or expired
deadline is older than the long retention period. Explicit `rm` is the normal
cleanup path; terminal state is retained for recovery until then.
