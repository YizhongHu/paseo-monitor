# paseo-monitor

`paseo-monitor` is a cheap, stateless watcher for long-running external work.
A launchd-fired sweeper observes a due watch and reports state changes and
lifecycle events; the caller owns the liveness backstop. The complete design
is in `PLAN.md`.

The production entrypoint is the Python 3.8-compatible standard-library
executable `bin/paseo-monitor`. The previous POSIX shell implementation is
retained at `bin/paseo-monitor.sh` as the one-release rollback path.
Launchd remains the deliberate trigger: its GUI agent preserves
`SSH_AUTH_SOCK` and login-Keychain access for cluster probes. The installer
and interpreter resolver remain POSIX `sh` transition tooling.

## CLI

The CLI observes and records without requiring a delivery backend.
When `--report-to` is set (explicitly or via `$PASEO_AGENT_ID`), delivery
defaults to Paseo's native queue via `paseo send --behavior queue --no-wait`.
Agent IDs, ID prefixes, and unique live agent names in `--report-to` resolve
via `paseo ls --json` at delivery time (skipping archived agents; values
starting with `-` are rejected). Pass `--deliver none` (or `--report-to ""`)
to record locally without delivery; with no backend, registration and `status`
explicitly say `delivery=none-configured` and reports remain in the local watch
log only. `--deliver <command>` pipes reports to an arbitrary executable; the
deprecated `--deliver paseo-queue` flag warns and aliases to native `paseo`
delivery, while existing pre-upgrade specs on disk with `deliver_mode=queue`
retain the legacy `paseo-queue` runtime path. Terminal transitions are reported by default;
`--report-transitions` opts into intermediate changes, and `--report-on`
narrows them to selected tokens. At registration, once the synchronous probe
succeeds, it emits a `class=started` report by default for a non-terminal first
observation through the configured delivery channel: `old=(none)` and
`new=<first observed token>`.
`--no-start-report` suppresses it. A terminal first observation subsumes the
start, so only the terminal report is emitted. `started` is exempt from
`--max-fires` and does not increment `fires`; the cap bounds change reports, so
`--max-fires 1` remains available for the terminal report.

Terminal, health, deadline, cancellation, and exhaustion reports bypass
`--report-on` and `--report-transitions`; intermediate transitions remain
opt-in. If the delivery backend refuses the registration report, the
watch remains active, warns with the backend's stderr, records `undelivered`,
and retries with backoff until the watch deadline (every sweep for the first 10
failed sweeps, then every 10th sweep). Once past the watch deadline in Python
(`bin/paseo-monitor`), one forced delivery attempt runs on the next sweep; if
it still fails, `state` becomes `delivery-expired`, `DELIVERY-EXPIRED` is
logged, and the pending `undelivered` report is kept for inspection (`bin/paseo-monitor.sh`,
the transition rollback tool, has no `undelivered` expiry and the deadline bound
is Python-only). `unroutable` is reserved for a confirmed
absent, ambiguous, or archived recipient (`Agent not found`, `ambiguous agent`,
`agent is archived`, or legacy queue exit 2 with `no agent matches`). While a
watch is `undelivered` or `unroutable`, it keeps probing on each sweep and
recording state changes locally; only the latest pending report is kept (so
intermediate transitions may be dropped while the terminal report is kept), and
when `unroutable`, delivery stays parked until the recipient is fixed and
`poke <id>` re-sends the latest pending report. Delivery is at-least-once: a
`paseo send` that times out after Paseo has already queued the message can
deliver twice.

`rm <id>` or `rm --all` reports `class=watch-removed` for every nonterminal,
nonexpired, nonparked watch, even when it has already delivered intermediate
reports. The removal report carries no target `old`/`new` transition claims;
the last observed token remains in `detail`. Terminal, expired, and parked
watches have already reached an outcome and remain silent on removal. `reap`
stays silent because it removes only terminal or expired watches. `--max-fires
N` reports `class=exhausted` with `new=MAX-FIRES-REACHED` once the cap is
reached, then reporting stops while the watch log continues to record every
token change. These reports bypass `--report-on` and `--report-transitions`.

Ownership is explicit: `ls` and `status` show `owner=`, `report_to=`, and
`ours=yes|no`. `rm <id>` removes only the caller's watch; `rm --all` is scoped
to the caller. Use `rm --all-agents` for cross-owner removal: it lists every
live watch with owner, `report_to`, and target before removing them. There is
no interactive prompt: the caller is an unattended agent, and a prompt would
hang it rather than protect it. Each removal prints the deleted watch with
owner, `report_to`, and target.

Removed watches move to a graveyard retained under the same 30-day `reap` TTL.
`status <id>` and `log <id>` continue to resolve the removed watch. A queued
report can outlive its watch, so the envelope's `log=` citation pointer must
keep resolving after removal.

Removal is not reversible by re-registering the target: a third party can
create a new watch, but cannot recover the removed watch's `report_to`,
`deliver`, `context`, `prohibit`, `labels`, or `deadline` into that new
registration.

```sh
paseo-monitor watch --kind <kind> [kind args] --deadline <when> [options]
paseo-monitor watch --script <file> --reason "<why no kind fits>" --deadline <when> [options]
paseo-monitor kinds
paseo-monitor ls
paseo-monitor status [--mine|<id>]
paseo-monitor log <id> [-n N] [-f]
paseo-monitor poke <id>
paseo-monitor rm <id> | --all | --all-agents
paseo-monitor reap
paseo-monitor version | --version
paseo-monitor sweep [--loop <seconds>]
paseo-monitor _sweep
```

`--deadline <when>` is required for every watch; malformed deadline values are rejected separately.

Common watch options include `--report-transitions`, `--report-on TOK,TOK`,
`--label k=v`, `--prohibit TEXT`, `--max-fires N`, and
`--no-start-report`. `--with-reason` is the Slurm reason-detail switch;
reason tokens in `--report-on` derive it automatically. For `--kind slurm`,
omitting `--host` or passing `--host local` runs `sacct` (and `squeue` when
`--with-reason` is enabled) locally via direct argv with the same timeout and
cadence floors, without SSH. Slurm and PBS have
120-second floors; their defaults are 600 seconds terminal-only and 300
seconds when transitions are enabled. Other kind floors and defaults are
listed by `paseo-monitor kinds` and in the skill table.

Kind floors and defaults:

| Kind | Floor | Default interval |
| --- | --- | --- |
| `slurm` | 120s | 600s terminal-only, 300s transitions |
| `pbs` | 120s | 600s terminal-only, 300s transitions |
| `globus` | 60s | 300s |
| `agent` | 60s | 60s; default dwell 2 |
| `file-exists` (absence / receipt pattern) | 60s local, 120s remote | 60s local, 120s remote |
| `git-ref` | 60s | 120s |
| `pr-merge` | 60s | 300s |
| `script` | 60s | 60s |

PBS probes treat the live `qstat -f` completion message
`Job has finished, use -x or -H` as a positive terminal signal and perform a
historical `qstat -x -f` lookup for the terminal state and exit details.

For an absence / receipt watch, key `file-exists` to a pre-agreed receipt path:

```sh
paseo-monitor watch --kind file-exists --path /scratch/run/receipt --deadline +3600
```

Job-id-keyed watches cannot observe a target that never entered the queue.

`status --mine` lists only live watches whose explicit `owner` matches
`$PASEO_AGENT_ID`; `status <id>` remains the precise lookup, and plain
`status` still lists all live watches. Without `PASEO_AGENT_ID`, `--mine`
fails rather than guessing an owner.

The tool never creates Paseo schedules or spawns agents. The former
`--failsafe`, `--provider`, `--max-runs`, and `--expires-in` options are
removed and rejected with exit 2; the caller owns any liveness backstop.

At registration the tool attempts to harvest the caller's `role`, `job`,
`item`, and `lane` labels from `paseo inspect "$PASEO_AGENT_ID" --json` when
the CLI exposes them. Some installed CLI versions omit labels; explicit
`--label k=v` is the reliable fallback. `branch` and `sha` are recommended
label keys, never dedicated flags. `--prohibit` is a courier, not an
enforcer: use it only for unconditional target-scoped constraints. Put
conditional or situational constraints in Task Orchestrator notes and point
to them.

Registration output states that delivery is best-effort. The caller owns its
liveness backstop.

Agent watches default to `--dwell 2`; the setting remains specific to this kind.

### Agent stall watch

The `agent` kind watches stalls and observable lifecycle changes, not a
completion event:

```sh
paseo-monitor watch --kind agent --agent <id> \
  --report-to "$PASEO_AGENT_ID" --deadline +3600
```

`paseo inspect <id> --json` exposes `Status`, `Archived`/`ArchivedAt`,
`PendingPermissions`, and `UpdatedAt`. Permission holds report as
`BLOCKED-PERMISSION`; permission queue depth and verbatim `updated_at=` are
included in the detail. For an idle observation the detail says `went idle`
and includes `idle_since=` with that same unmodified `UpdatedAt` value. Use
`--dwell N` to require N consecutive observations for an agent transition;
this narrow flap control applies only to agents.

**Measured gap:** a stopped agent is byte-identical to a normally finished
agent (`Status=idle`, `Archived=False`, `PendingPermissions=[]`), and the CLI
has no `stopped` status or attention field. No polling cadence can recover
that absent state. The probe therefore says **went idle**, never **finished**.
For certainty, pair this with an **absence watch** on a receipt or checkpoint
file; that workaround observes the artifact rather than inventing a verdict.

## State and knobs

Default state is `~/.paseo-monitor`. The state root contains `sweep.lock/`,
`sweep.log`, `sweep.beacon`, `watches/<watch-id>/`, and
`graveyard/<watch-id>/`. Removed watches retain their spec, context, log, and
routing data in the graveyard under the same 30-day `reap` TTL; the
`watches/<watch-id>` compatibility link keeps `status`/`log` citations
resolvable. A queued report can outlive its watch, so the envelope's `log=`
citation pointer must keep resolving after removal. A watch directory contains
`spec`, `context`, `probe`, `last`, `detail`, `dwell`, `nextDue`, `health`,
`state`, `undelivered`, `fires`, and `log` as applicable.

External knobs are read once at process startup into internal `PM_*` variables;
runtime code must use only the internal names:

| External knob | Default | Purpose |
| --- | --- | --- |
| `PASEO_MONITOR_HOME` | `$HOME/.paseo-monitor` | State root |
| `PASEO_MONITOR_LOG_MAX_BYTES` | `5242880` | Single-generation log rotation threshold |
| `PASEO_MONITOR_LOCK_GRACE_SECONDS` | `5` | Lock-without-pid liveness grace window |
| `PASEO_MONITOR_BACKOFF_SCALE` | `1` | Test-only backoff multiplier |
| `PASEO_MONITOR_FAST_SWEEP` | `0` | Test-only fast-sweep mode |

The inherited environment is intentionally not sanitized. In particular,
credential variables needed by SSH and Kerberos probes remain available.

## Installation

From a checkout:

```sh
./install.sh
export PATH="$HOME/.local/bin:$PATH"
paseo-monitor --help
```

Installation resolves a verified Python 3.8+ interpreter via
`bin/resolve-python3` (checking `/usr/bin/python3`, `python3` and versioned
`python3.<minor>` executables on `PATH`, and common fallback locations using
the stdout marker-and-version check), writes an interpreter-pinned launcher at
`~/.local/lib/paseo-monitor/paseo-monitor`, and creates the idempotent symlink
`~/.local/bin/paseo-monitor`.

On macOS, installation also bootstraps the managed launchd user agent
`com.paseo-monitor.sweep` with `StartInterval=60` and `RunAtLoad=true`. The
agent is deliberate: a GUI launchd process carries `SSH_AUTH_SOCK` and
login-Keychain access required by cluster probes, unlike a bare cron process.
Re-running the installer safely reloads the marked plist;
`./install.sh uninstall` removes the agent and CLI symlink without deleting
watch state.

On Linux (no `launchd`), `./install.sh` installs the interpreter-pinned CLI
launcher and skills without `launchctl` and prints how to run the periodic
sweeper. Run the sweeper in your host job or user service with:

```sh
paseo-monitor sweep --loop 60
```

`sweep --loop <seconds>` executes stateless sweeps on the given cadence and
exits cleanly on `SIGTERM` or `SIGINT`. One-shot sweeps remain available via
`paseo-monitor sweep` or `paseo-monitor _sweep`. `./install.sh uninstall`
removes the CLI launcher and symlink without deleting watch state.

`paseo-monitor version` and `paseo-monitor --version` print
`paseo-monitor v1.3.0`.

## Development

Run the retained shell compatibility suite with:

```sh
tests/run-tests.sh
```

The harness defaults to `PMT_MODE=shell` because the `t-*.sh` suite retains
shell-internal assertions and is the frozen compatibility contract. Set
`PMT_MODE=python` (or `PMT_BIN=bin/paseo-monitor`) only when exercising a
Python-safe fixture against the Python candidate. Python implementation seams
are covered by:

```sh
python3 -m unittest discover -s tests -p 'test_paseo_monitor.py'
```

Each test creates a fresh temporary sandbox and places mock `paseo`
and `ssh` commands first on `PATH`. Tests never use a real
cluster, daemon, or user monitor state.
