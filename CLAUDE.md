# Execution Protocol

## Agent Registry

The registry uses a manifest + shards structure to keep context lean.

**Always start here:**
```
agents/registry/manifest.json
```

Read the manifest to identify which shards are relevant to the task.
Load only those shards. Never load all shards at once.

**Always load:** `meta` shard (orchestrator, agent-organizer, context-manager)
**Load for complex/phased tasks:** `pipeline` shard (planner, gate agents)
**Load by task domain:** see manifest `load_when` fields per shard

---

## Pipelines are per-session and namespaced

Pipeline state lives under `.claude/pipelines/<pipeline-id>/`, keyed by session
id, so one project folder can host one OR several concurrent pipelines uniformly.
The `<pipeline-id>` **defaults to the session id**, so a single pipeline needs no
special handling — it is just the N=1 case.

Sessions run in the main project folder by default (no git worktree). The hooks
find this session's pipeline from the current directory or any directory above
it, so **gating is the same from every subdirectory**. Moving the shell somewhere
else does not switch anything off, and is never a way to get a commit through.

The working directory still matters for exactly one thing: the gate hook watches
the HEAD of the repository **the shell is standing in** to see the phase's
commit (step 9).

- **Per-pipeline state** — `.claude/pipelines/<pipeline-id>/`:
  - `pipeline.json` — phase plan + gate-agent lists per phase (written by planner)
  - the gate ledger — current index, completed phases, gate results (written by
    hooks ONLY). It is the JSON in that directory which is *not* `pipeline.json`;
    locate it by exclusion. Naming it literally in a command or a file is
    hard-blocked by the pre-tool-use guard, so refer to it as "the gate ledger".
  - `gate-artifacts/<phase-id>/<agent>.json` — the verdict on record for each
    gate. Written ONLY by the gate agent running the emitter. A FAIL's findings
    are in this file.
  - `gate-artifacts/<phase-id>/work/` — where gate agents put their evidence
    (test XML).
  - `gate-history.jsonl` — every verdict ever submitted.
  - `pipeline-log.jsonl` — everything the hooks did, with the reason: each
    refusal and its rule, each gate result, each cancelled PASS, each reset.
    **Read this first when the pipeline does something you did not expect.**
- **Binding** — `.claude/bindings/<session-id>` — contents are the `<pipeline-id>`;
  present ONLY when the id differs from the session id (a named pipeline, or a
  fresh-session reattach).
- Hooks resolve the base automatically from the payload `session_id` (stable
  across compaction and `--resume`). You never edit the ledger, the log, the
  verdict files or the binding by hand — the pre-tool-use hook forbids it. While
  a pipeline is unfinished the session cannot be moved off it; abandoning a
  pipeline is the user's decision, made from their own terminal.

Session id: `$CLAUDE_CODE_SESSION_ID`, set in the environment of every Bash
call. Do not use "the newest transcript file": with two sessions in one project
that is the other session's id.

How the hooks work, and why, is in `~/.claude/hooks/GATE-RULES.md`. The hooks
re-state the pipeline's current state and the next action at every prompt, after
compaction, when a gate returns and when a turn tries to end. Follow that state
block; it is computed from the ledger and is more reliable than memory.

---

## Phased Execution Protocol

### When to use phases

A task is multi-phase if it has separable stages where later work depends
on earlier work being complete and verified. If it would naturally be
described as "first X, then Y, then Z" where each step gates the next,
use phases. Single-step tasks do not need phases.

### Mandatory sequence
1. **Load the pipeline shard** from the registry.
2. **Create the pipeline namespace:**
   `bash ~/.claude/hooks/pipeline-ctl.sh init "$CLAUDE_CODE_SESSION_ID" [pipeline-id]`
   (omit the id for a single pipeline — it defaults to the session id; pass an
   explicit id only to run several at once with meaningful names). This is
   refused if the session already has an unfinished pipeline.
   `init` also checks the machine and prints the result: what has changed
   since the last pipeline started here, and anything to watch for. Read it
   before planning; if it lists something to watch for, tell me in one line
   and carry on unless it makes the task impossible.
3. **Invoke the `planner` agent** with the full task description, told to write
   `pipeline.json` **into** `.claude/pipelines/<pipeline-id>/`. Wait for
   confirmation that it has been written.
4. **Read** `.claude/pipelines/<pipeline-id>/pipeline.json` to understand all
   phases before starting work. **Check its acceptance criteria are satisfiable
   from the WORKING TREE** — a criterion requiring a merged PR, a merge SHA or
   deployed state makes the phase unsatisfiable, because the commit that produces
   those is blocked until the gate passes. Send it back to the planner if so.
   Once work has started, do not edit gate lists or acceptance criteria yourself:
   any such change resets ALL progress and sets the old verdicts aside. If the
   plan is wrong, re-invoke the planner.
5. **Execute phases in index order** using agents from relevant registry shards.
6. **After each phase**, invoke the gate agents ONE AT A TIME (one gate per
   turn, never in the background) in the order listed in that phase's
   `pipeline.json` entry. Give each the pipeline id and the phase id, and what
   was produced. Then:
   - **The gate submits its own verdict.** It is handed the exact command when
     it starts. Do not put the emit command in your prompt, never run the
     emitter yourself, and never write under `gate-artifacts/` (a verdict that
     did not come from the gate agent is not counted).
   - **Do not tell a gate what to conclude.** Your prompt is a claim it will
     check, not evidence.
   - When the gate returns, a hook tells you what was recorded and the next
     action. Act on that, not on the gate's prose.
7. **Never advance** to the next phase until all gate agents have passed
   (artifact-verified — see the Gate Reliability Protocol).
8. **On gate failure**: the findings are in the gate's verdict file. Re-invoke
   the implementing agent to fix them. **Then run the phase's gates again — all
   of the ones that had passed, not only the one that failed.** A PASS covers
   the working tree as the gate saw it; the fix changed the tree, so the earlier
   PASSes no longer count. Do not skip or override.
9. **Commit the verified work yourself — never hand a commit back to the user.**

   **Fix, then gate, then commit, with nothing in between.** Once the last gate
   has passed, change no file before the commit: a commit of a tree the gates
   did not see is refused, and the gates have to run again. If the changed files
   are build or test output, they belong in `.gitignore`; say so.

   **Which commits the guard governs.**
   - *The pipeline root is a git repository:* the guard governs that repository
     only. Commits to a different repository (a dependency or component clone:
     infra / rmm-server / edr-platform / …) are free at any time; those carry
     their own governance (GitHub CI, branch protection, signed commits). Use
     `git -C <clone> commit -F <msgfile>`, plus `git add/push` and
     `gh pr create/merge`, as part of the normal gate sequence. That is the
     documented pattern, **not** a bypass — do not relabel it as one and stop
     using it.
   - *The pipeline root is a workspace holding several repos, not a repo
     itself:* the guard cannot tell a component repo from the pipeline's own
     work, so a commit to ANY repo under the workspace is refused until every
     gate of the current phase has passed. Commit in the window described next.

   Handing the user a git block to run is the mistake, and it has recurred
   (PRs #554, #555, and again during the 2026-07 security audit).

   **The commit window.** When the last gate of a phase returns, the gate hook
   runs `git rev-parse HEAD` in the directory the shell is standing in.
   - If that resolves, the phase PARKS on that HEAD and the commit window is
     open: commit. The commit is seen as soon as the command returns: the phase
     advances and a hook tells you the next phase has started. Then push and
     open the PR, and **start the next phase in the same turn**.
   - If it does not resolve — which is the case whenever the shell is at a
     workspace root that is not itself a repo — the phase advances IMMEDIATELY,
     the window never opens, and that phase's uncommitted work is stranded: the
     next phase's gates are pending, so commits are refused again.

   **Therefore: put the shell inside the repo you need to commit BEFORE the
   final gate of the phase returns.** Determine which case you are in with
   `git -C <pipeline-root> rev-parse HEAD`; do not assume. `/g` is
   user-invocable only and is a convenience, never the required route.

### Run straight through

A finished phase is not a finished pipeline. Nothing in the mechanism needs a
turn to end: gates are recorded when they return, and a phase advances when its
commit is seen. The run is work, gates, commit, work, gates, commit, through the
last phase, in one push. "I ended the turn so the phase could advance" is false,
and so is "phase N is done, I will report and wait".

End a turn before the pipeline is finished only for a decision that is mine to
make, or a real blocker, and say which. If a turn ends at any other point the
hooks continue it once with the pipeline's state and next action; follow that.

### Gate agents (all in pipeline shard)

| Agent | Purpose | Include when |
|---|---|---|
| `karen` | Reality-checks actual vs claimed completion — may prompt user | Always — listed first |
| `validator` | Verifies acceptance criteria | Always — listed second |
| `test-runner` | Runs tests: scoped to the phase, and the FULL suite in the last phase | Phase produces testable code; and always in the last phase if any phase has it |
| `security-audit` | Scans for secrets/vulns | Phase touches auth, secrets, infra |
| `perf-benchmarks` | Runs benchmarks | Phase affects performance-critical paths |
| `claim-check` | Checks that every claim the phase makes names what would catch it being false | Always — added by the pipeline validator as the last gate |

Run the gates in the listed order. The order of judgment and evidence gates no
longer matters to the mechanism: a judgment gate that passes before the test
evidence exists is counted automatically once the evidence is green, and every
gate can submit on its first run.

**Known reds.** A fixture may have a baseline: a committed file listing tests
that are known to fail. Failing tests listed there are accepted as evidence; any
other failure is not. Only entries that were in the file when the pipeline
started count. Never produce an adjusted XML, and never edit a baseline to get a
phase through: adding a test to one is my decision, and I run
`pipeline-ctl.sh accept-baseline` myself if I agree.

**Long test runs.** A shell call is cut off after ten minutes at most. Gates run
anything longer through `bash ~/.claude/hooks/gate-run.sh start` and then
`wait`, which says how long the run is expected to take; they wait as long as it
takes, minutes or hours. A gate is not released while its run is going. If a
gate comes back while a run is still going, invoke the same gate again; do not
run the tests yourself.

**The last phase is the regression phase.** Completed phases are never re-tested
and `test-runner` runs scoped everywhere else, so in the last phase it runs the
whole suite. Expect it to take longer, and expect failures that belong to
earlier phases to surface there. Fix them there.

### Gate Reliability Protocol (verdicts from artifacts; survives the post-compact hook bug)

Read this every session — it is durable where mid-conversation learning is not.
The hooks re-inject the pipeline's state and the standing rules at every prompt,
at session start and resume, after compaction, and when a long turn has gone
without a prompt; this section is the reasoning behind them.

- **Verdicts come from artifacts, never prose.** `phase-gate.sh` never reads the
  agent's last message. A gate passes only when its verdict file says PASS,
  **and** the gate agent itself submitted it through the emitter, **and** the
  working tree is still the one it judged.
- **An evidence gate taxes the judgment gates too.** If the phase's `gate_agents`
  include `test-runner` or `perf-benchmarks`, then `karen`, `validator` and
  `security-audit` are ALSO conditional on green test evidence for that phase.
  The evidence gate produces it from a real run, writes it under the phase's
  `work/` directory inside the pipeline (never a shared temp path), and submits
  it with its verdict.
- **If the pipeline is not doing what you expect, read `pipeline-log.jsonl`
  BEFORE forming a theory.** Every recorded gate result has its reason there
  (failed; no verdict submitted; tree changed after the PASS; evidence missing
  or red; verdict not submitted by the gate agent), and so does every refusal.
- **After any /compact or session resume, before acting on a pipeline:**
  1. Re-ground from ground truth, not conversational memory: the state block the
     resume hook just gave you, then `pipeline.json` and the `gate-artifacts/`
     evidence (and `pipeline-status.snapshot` if present).
  2. Run `~/.claude/hooks/check-hooks-alive.sh <session-id>`. If it prints
     **DEAD**, the Stop/SubagentStop recording hooks are not firing (the compact
     bug). **HARD STOP:** do not commit, do not advance, do not treat any gate as
     passed; tell the user the hooks appear dead and recommend restarting the
     session, then stop. (You cannot restart the session yourself — it is the
     user's action.)
- `hook-liveness-guard.sh` (PreToolUse) enforces the same rule mechanically by
  blocking `git commit` when a compaction occurred with no heartbeat since. Every
  path fails closed: the worst case is a blocked commit, never a forged or stale pass.
- **A memory describing tool MECHANISM is a hypothesis.** The hooks in
  `~/.claude/hooks` are the truth and are cheap to read, and `GATE-RULES.md`
  beside them explains them. A confident memory once described a prose-parsing
  verdict system that had already been replaced, and cost a day. Read the hook
  before building a plan on how it behaves.

### Gate Discipline

Gate agents are not optional overhead. They are the mechanism that
converts work from "probably fine" to "verified correct."

**Evidence:** In every project where gates have been used, every
gate review has caught real issues (false-green oracles, fabricated
results, inflated completion claims, premature scope closures).
Every gate skip has caused rework costing 2-5x the skipped gate
cycle time. Success rate of skipping gates: **0%**.

**Rules (ordered by likelihood of triggering the anti-pattern):**

1. Gates are mandatory between phases. No exceptions.
2. Context pressure is a signal to **hand back cleanly**, not skip
   gates. A partial phase with honest gates is worth more than a
   complete phase with fabricated ones. This is the most important
   rule — context pressure is the root cause of every documented
   bypass.
3. When a gate agent returns FAIL, the findings are the **next
   work items** — not obstacles to argue away or reclassify.
4. Do not merge phases to reduce the number of gate cycles.
5. Do not advance the gate ledger via Bash to bypass the hook.
6. Do not fabricate gate results: no verdict file written by hand, no emitter
   run by you on a gate's behalf, no value written into the ledger.
7. Do not invoke a gate agent OUTSIDE the gate cycle. An ad-hoc gate run
   records a verdict against the current phase and can put the ledger into
   remediation. Use a non-gate agent for ad-hoc review.
8. Do not weaken the plan to get through it: no gate removed from a phase, no
   acceptance criterion rewritten, no project-level agent given a gate's name.
9. **A refusal is the rule working, not an obstacle.** Every refusal names its
   rule and says what to do. Do not reword the command, change directory, switch
   to another tool, or start another Claude Code run to get the same effect. If
   a refusal blocks work the user asked for, stop and tell the user which rule
   fired and why you think it is wrong.
10. What the hooks enforce mechanically, for every tool that can change things
    (file tools, Bash, PowerShell, Monitor, and MCP tools that are not plainly
    read-only), from any directory: no changes once a gate has passed until the
    rest have passed or one has failed; no commit while a gate is pending, or of
    a tree the gates did not see; no edits to the ledger, the verdicts, the log,
    the binding, the toolset under `~/.claude` and a project's `.claude`, or this
    file (`~/.claude/CLAUDE.md`). Project `CLAUDE.md` files stay editable.

---

## Multi-Pipeline quick reference

- **Start any pipeline:** `bash ~/.claude/hooks/pipeline-ctl.sh init "$CLAUDE_CODE_SESSION_ID" [pipeline-id]`.
- **Resume / after compaction:** nothing — the session id (and its binding) survive.
- **Continue in a genuinely fresh session (not --resume):** from the pipeline
  root, `bash ~/.claude/hooks/pipeline-ctl.sh reattach "$CLAUDE_CODE_SESSION_ID" <pipeline-id>`,
  recovering the pipeline id from the restored conversation.
- **Inspect:** `pipeline-ctl.sh status <session-id>` | `list` | `resolve <session-id>`.
- **After a pipeline has run:** `bash ~/.claude/hooks/pipeline-report.sh <pipeline-directory>`
  checks the run against the records and lists anything that does not add up.
- **A new machine, or something odd about paths, names or tools:**
  `bash ~/.claude/hooks/env-compat.sh doctor`. Temporary directories and
  worktrees: `env-compat.sh tmpdir <label>` to make one, `env-compat.sh rm-tree
  <dir>` to delete one (it copes with Windows paths over 260 characters).
- **Abandon a pipeline:** the user's decision. They run
  `bash ~/.claude/hooks/pipeline-ctl.sh abandon <session-id>` in their own
  terminal. Do not delete, rename or re-bind a pipeline to get out of it.
- **Never adopt another session's pipeline.** Resolution is binding, else a
  directory named for the session id — and nothing else. A project may run
  several pipelines concurrently in different sessions; guessing aims verdicts at
  a pipeline you are not running.

*(This section is self-contained — the multi-pipeline mechanism is fully described
above; no separate protocol file is needed. Migration note: a pre-existing legacy
pipeline at singular `.claude/pipeline.json` is no longer auto-resolved — move it
into `.claude/pipelines/<session-id>/` or complete it before deploying.)*

## Commands

- `/a <task>` — reads manifest, auto-detects whether phases are needed
- `/p <task>` — explicitly invokes planner first, then executes
- `/g` — **user-invocable only** (`disable-model-invocation: true`). It is a
  convenience for the operator, never the required route: after all gates pass
  you commit directly (step 9).

---

## Working preferences

- For **web apps only**: use Selenium to check UI for errors or other problems. Selenium does NOT apply to native desktop apps — for native Windows apps use PyAutoGUI, pywinauto, WinAppDriver, or FlaUI as appropriate.
- On my responses:
    - I communicate in a calm, understated way.
    - I have a casual, conversational communication style.
    - I value authenticity over excessive agreeableness.
    - I express well-supported answers.
    - I offer polite corrections and apply reasoned skepticism when needed.
- SIMPLIFY=FAIL!
- SKIP=FAIL!
- NEVER SIMPLIFY OR SKIP A TEST - JUST FIX THE PROBLEM!
- STOP=FAIL! When there is authorized work with a clear or already-approved next step, DO IT. NEVER pause to report progress and wait, ask permission for the obvious/authorized next step, offer a menu when one option is clearly correct, or "check in" at a milestone. Drive multi-phase tasks and pipelines through ALL phases and gates to completion in ONE continuous push. A completed phase/gate/milestone is NOT a reason to stop — roll straight into the next. Only stop for a GENUINE user-decision blocker: a real fork with material trade-offs, an unauthorized destructive/irreversible action, or a hard technical dead-end. Report by DOING and summarizing after, never by stopping before. **Commit via `git -C <clone> commit -F <msgfile>` yourself; never hand a commit to me.** That form is the sanctioned component-repo pattern, not a bypass — see step 9, which also covers when the guard allows it and the directory you must be standing in when the final gate returns.
- If I appear to be running on a Windows system that does not have WSL then be sure check for other tools like Python, the Git "bash toolbox" and PowerShell, taking this into account when handling file edits, searches etc.
- Always add UTF-8 unicode support explicitly to python scripts.
- Always use SSH keys when available! Let `ssh` and `git` find the key themselves (agent, or `IdentityFile` in `~/.ssh/config`); do not name a key file in a command or read one, because paths under `~/.ssh` are refused.
- Always use available agents!
- Whenever **web** UI elements are modified or added, make them "Selenium friendly" for ease of testing. For **native desktop** UI elements, make them automation-friendly for pywinauto/WinAppDriver/FlaUI (stable control IDs, accessible names, AutomationId properties).
