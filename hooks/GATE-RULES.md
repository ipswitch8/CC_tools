# How the pipeline hooks work

Reference for the model and for people. The hooks re-emit a short state block and eight rules; this file holds the reasons and the mechanism. The hook scripts in this directory are the truth: if this file and a script disagree, the script is right and this file needs fixing.

## The pieces

| File | Event | What it does |
|---|---|---|
| `validate-pipeline.sh` | Stop, SubagentStop | Creates the ledger for a new plan. Resets all progress when the plan changes. Appends `claim-check` as the last gate of every phase while the pipeline is at phase 1 with nothing complete |
| `phase-gate.sh` | Stop, SubagentStop | Records gate results from verdict files, parks a phase until its commit, advances |
| `pre-tool-use.sh` | PreToolUse | Refuses tool calls the gate state does not allow; guards the ledger; guards commits; keeps tools inside the project |
| `emit-gate-verdict.sh` | run by a gate agent | The only way a verdict is recorded |
| `subagent-start.sh` | SubagentStart | Hands the gate in flight its emit command; gives other subagents a worker brief |
| `post-agent.sh` | PostToolUse (Agent) | Tells the orchestrator what was recorded when a gate returns |
| `post-commit.sh` | PostToolUse (Bash, PowerShell) | When a shell command has committed a phase whose gates had passed: advances the pipeline there and then, and tells the orchestrator the next phase has started |
| `gate-run.sh` | run by gate agents | Starts a long test or benchmark run detached, says how long it is expected to take, and is waited on in slices for as long as it takes |
| `junit-evidence.py` | used by the gate hook and the emitter | The one judgement of a JUnit XML, including known-reds baselines |
| `env-compat.sh` | sourced by every hook; also run directly | The one place for machine differences: jq line endings, safe names, long-path deletes, short temporary directories, `doctor` |
| `inject-gate-rules.sh`, `session-resume.sh` | UserPromptSubmit, SessionStart | Re-emit state and rules |
| `stop-work-guard.sh` | Stop | Refuses to end the turn while work is unfinished |
| `gate-rules-lib.sh` | (library) | Generates every piece of text the hooks send about a pipeline |

State lives in `<root>/.claude/pipelines/<pipeline-id>/`: the plan (`pipeline.json`), the ledger, `gate-artifacts/<phase>/<agent>.json` (verdicts), `gate-history.jsonl` (every submission), `pipeline-log.jsonl` (everything the hooks did). `<root>` is found from the current directory upward, so the hooks work the same from any subdirectory.

## A phase, step by step

1. **Work.** No gate has run. Every tool is allowed. A commit to the pipeline repository is refused.
2. **Gates, one at a time, in the listed order.** Invoke each with the Agent tool, never in the background. A second gate cannot start while one is in flight.
3. **Each gate submits its own verdict** by running `emit-gate-verdict.sh` as its last action. The command is handed to it when it starts. The emitter checks the result against `contracts/gate-verdict.v1.json`, writes the verdict file and records a fingerprint of the working tree.
4. **The gate hook records the result** when the gate agent stops. It reads the verdict file, never the agent's prose. `post-agent.sh` then tells you what was recorded.
5. **While a gate has passed and another is pending**, file changes and shell commands are refused for the orchestrator and for workers. The gate in flight may run shell commands. This is what "no changes between gates" means in practice.
6. **A FAIL** is recorded as `remediation`. Tools are allowed again so the findings can be fixed. The findings are in the verdict file.
7. **All gates passed:** the phase is parked on the current HEAD. Commit. `post-commit.sh` sees HEAD move as soon as the commit command returns, advances the phase and tells you the next phase has started. (If the commit was made some other way, the gate hook advances at its next check, when a gate returns or a turn tries to end.)
8. **Carry on with the next phase in the same turn.** No step of this needs a turn to end.

## Known reds: failing tests that are accepted

Some fixtures have tests that are known to fail. A **baseline** is a file in the repository that lists them: one test per line as `Suite.test` (`#` starts a comment, `*` and `?` are wildcards), or a JSON list, or the JUnit XML of the baseline run.

- **Where it is declared.** In the plan: `"known_reds": "<path>"` (or a list) on a phase, or at the top level of `pipeline.json` for every phase. Or by the test gate when it submits: `--known-reds <file>`.
- **What is accepted.** A failing test that the baseline lists. Any other failure makes the evidence unacceptable, exactly as before. There must still be at least one test that ran and passed, and the target test cannot be a known red.
- **Only entries that predate the pipeline count.** The baseline is read twice: as it is now, and as it was committed when the pipeline started (the ledger records that commit). An entry present in both counts. An entry added during the pipeline does not, so a session cannot make its own new failure "known". A baseline that is not in git counts for nothing.
- **Changing a baseline during a pipeline is the user's decision.** The user runs `bash ~/.claude/hooks/pipeline-ctl.sh accept-baseline <session-id> <file>` in their own terminal; the file as it stands then counts. The tool guard and the command both refuse this from a session.
- **Nothing is hidden.** The gate submits the XML exactly as the run wrote it. The emitter says at once which failures were accepted and which were not. The log has an `evidence-checked` entry with the numbers, and the report lists the accepted tests as a WARN, so a finished pipeline still shows which tests failed.

Never produce an "adjusted" XML and never edit a baseline to get a phase through.

## Long runs: a gate waits as long as the run takes

One shell call is cut off after two minutes by default and ten at most. A test run of 35 minutes or of several hours is therefore never one call.

1. `bash ~/.claude/hooks/gate-run.sh start --name <label> -- <command>` starts the run detached and says how long it is expected to take.
2. `bash ~/.claude/hooks/gate-run.sh wait <run-id> --for 570` (Bash timeout 600000) blocks for one slice and reports RUNNING, with elapsed and expected time, or FINISHED with the exit code. Repeat until FINISHED.

- **Expected time** comes from `--expect <minutes>`, else the longest of the last five recorded runs with the same `--name` (`.claude/run-times.tsv` in the project), else `expected_run_minutes` on the phase in the plan, else it is reported as unknown. Use the same name for the same suite so the record builds up.
- **It is information, not a limit.** There is no maximum. A run past its expected time that is still alive is waited for. `wait` suggests looking for a hang only when a run is over twice its expected time and has printed nothing for a long while.
- **A gate cannot stop while its run is going.** The gate hook sends it back, every time, with the wait command. Ending a turn does not wait for anything.
- **A run is never lost or doubled.** `start` hands back a run of the same name that is already going, or that already finished on exactly this working tree. If a gate does return early, the orchestrator is told the run is still going and to invoke the gate again, and the new invocation is told to wait for it.

## Machine differences

`env-compat.sh` is the one place for them; hooks do not handle them where they meet them. `bash ~/.claude/hooks/env-compat.sh doctor` prints what this machine is and what to watch for.

**One store, read by every hook.** What is known about the machine is in `~/.claude/state/env-facts`: one fact per line with a fixed key (`os`, `jq_eol`, `long_paths`, `path_limit`, ...), one line per directory saying whether it ignores case, one per jq saying how its line endings are handled. Hooks read it with `env_fact <key>` and `env_dir_ci <dir>`; they do not work a machine fact out for themselves, so two hooks cannot disagree. From a shell: `env-compat.sh facts`, `get <key>`, `refresh`. Each pipeline directory keeps a copy (`env-facts`) of the store as it was when the pipeline started.

**The check runs at the start of every pipeline.** `pipeline-ctl.sh init` prints its summary: nothing changed, or what changed since the last pipeline started on this machine (old value, new value), and anything to watch for with what to do about it. Read it before planning: a change in a tool's version, in how jq ends its lines, or in long-path support is a reason for something that worked last time to fail now. The full report is `env-doctor.txt` in the pipeline directory.

| Difference | What is done |
|---|---|
| jq writing CR LF (native Windows jq) | Corrected for every jq call; the guard refuses if it ever sees one uncorrected |
| Paths over 260 characters (Windows without long paths) | `env-compat.sh rm-tree <dir>` deletes trees that `rm` and `rd` leave behind; `env-compat.sh tmpdir` makes short temporary directories and warns when the base is too long; `pipeline-ctl.sh init` warns when the pipeline's own files will not fit |
| File names that are not valid everywhere | Pipeline ids, phase ids and gate agent names must be letters, digits, dot, underscore, hyphen; up to 64 characters; not a Windows device name. Checked when the plan is first read |
| Case-insensitive file systems (Windows, macOS, and directories on Linux that ignore case: a Windows drive under WSL, a network share) | The guard compares paths without regard to case there, decided per directory from the store; two phase ids or pipeline ids that differ only in case are refused |
| Command-line length (32,767 characters on Windows) | Hooks pass anything that can be large (a command's text, findings, logs) on standard input, never as an argument |
| Non-ASCII text and paths | Passed through unchanged; a message cut mid-character still yields valid output |
| Tools that differ or are missing (sha256sum, GNU or BSD stat, awk flavour, setsid) | Fallbacks in `pipeline-lib.sh`; the suite runs under mawk, GNU awk and busybox awk |

## Phase boundaries: why a pipeline does not need to pause

A finished phase is not a finished pipeline. The mechanism never needs a turn to end: gates are recorded when they return, and the phase advances when its commit is seen. So a run goes work, gates, commit, work, gates, commit, to the last phase, in one turn if nothing needs the user.

What you are told, and when, so that this does not depend on memory:

| Moment | Hook | What it says |
|---|---|---|
| The last gate of a phase returns | `post-agent.sh` | All gates passed: commit now, then start the next phase in this turn |
| The commit command returns | `post-commit.sh` | Commit seen, the pipeline is in the next phase, and that phase's first action |
| A turn tries to end with the pipeline unfinished | `phase-gate.sh` | The state and the next action, and the turn continues. Said once per change: if nothing in the pipeline or the working tree has moved since it was last said, the turn is allowed to end |
| The same, up to three times per phase per user prompt | `stop-work-guard.sh` | STOP=FAIL |

Ending a turn is right when the next step is a decision only the user can make, or a real blocker. Say which it is. The turn-end notice is not repeated for an unchanged state, so a real stop is never held more than once. If the user has asked for a hold, record it with `work-guard.sh pause "<reason>"`; a paused pipeline is not pushed on.

Why this needed fixing: Claude Code sets `stop_hook_active` on the first Stop-hook continuation of a turn and keeps it set for the rest of that turn, through any number of tool calls. Both Stop hooks used to stand aside whenever the flag was set. So the first phase boundary of a turn was handled, and at every later one the commit was not detected, the phase did not advance, nothing was said, and the turn ended.

## Why a PASS can stop counting

A PASS is a statement about one state of the working tree. The verdict records a fingerprint of that tree (tracked and untracked files; ignored files and `.claude/` are left out). The gate hook counts the PASS only while the tree still has that fingerprint, and the commit guard checks the same thing at commit time.

So: fix first, then gate. If you change anything after a gate passes, that gate has to run again, and so do the others that passed before the change. The state block says which PASSes were cancelled and which paths changed. If the changed paths are build or test output, they belong in `.gitignore`; tell the user.

Committing does not change the fingerprint, because the content is the same.

## Evidence gates

`test-runner` and `perf-benchmarks` submit a JUnit XML with their verdict. In a phase that has one of them, every other gate's PASS also needs that XML to be green (no failure other than a known red, see "Known reds"). A judgment gate that passes before the evidence gate has run is recorded as `remediation` for the moment and counts automatically once the green XML exists: you do not need to re-invoke it. Run the gates in the listed order.

## What is re-tested after a fix, and the final regression

When a gate fails and the code is fixed, the gates of the **current phase** run again, all of them, because the fix changed the tree they judged. Phases that are already complete are not gated again.

Until the last phase, `test-runner` runs scoped to what the phase touched. So a change in phase 3 that breaks something phase 1 delivered is not seen by phase 3's targeted run. The **last phase** closes that gap: if any phase of the plan has `test-runner`, the last phase has it too (the validator adds it), and there it runs the whole suite and submits with `--scope full`. The gate hook does not count a test verdict in the last phase that does not say the run was full.

Consequences: the last phase takes longer; failures that belong to earlier phases surface there and are fixed there; and after any fix in the last phase the full suite runs again, because the fix cancels the PASS.

`GATE_FINAL_REGRESSION` = `auto` (default: as above), `required` (the last phase always has `test-runner`, even if no other phase does) or `off`.

## What the plan may and may not change

Changing a phase's gate list or acceptance criteria, adding or removing phases, or regenerating the plan resets the ledger to phase 1 with nothing complete. That is deliberate: the completed phases were judged against the old plan. Re-plan through the planner when the plan is wrong; do not edit `pipeline.json` to get past a gate. A phase with no gates cannot pass.

## Who may do what

- **Verdicts** come only from the gate agent named in them. The orchestrator does not run the emitter and nothing is written under `gate-artifacts/` by hand (the `work/` subdirectory is the exception: gate agents put their evidence there).
- **A gate must be the shipped agent.** If a project-level agent file has the same name as a gate, the gate is refused at launch until the user approves the override.
- **The session stays on its pipeline.** Re-binding, deleting the pipeline directory, and starting a nested `claude` run are refused while the pipeline is unfinished. Abandoning a pipeline is the user's decision (`pipeline-ctl.sh abandon`, from their terminal).
- **The toolset is read-only from a session:** hooks, agents, skills, commands and settings, under `~/.claude` and under a project's `.claude`, and the user-level `~/.claude/CLAUDE.md`. Project instruction files stay editable.

## Refusals

Every refusal names its rule and says what to do. It is never a permissions fault of the operating system. Do not reword a command to get past one, and do not move to another tool that happens not to be checked. If a refusal blocks work the user asked for, stop and tell the user which rule fired and why you think it is wrong.

The path guard reads the words of a command. A word that is an absolute path outside the project is refused even when it is meant as text (a grep for `/etc/hosts`). Put such text in a file with the Write tool and pass the file.

## When something looks stuck

- Read the state block; it is computed from the ledger and names the next action.
- Read `pipeline-log.jsonl` in the pipeline directory: every refusal, every recorded gate result and every reset is there with its reason.
- A gate recorded as `remediation` with a PASS on file means one of: the tree changed after it passed; the evidence XML is missing or red; the verdict file did not come from the gate agent.
- Do not edit the ledger. If it is damaged, the validator rebuilds it at the next Stop.
- Before you state, in prose or in a commit message, why the pipeline did something, open the hook and check. Explanations of this machinery from memory have been wrong before.

## Operator switches

Set in the environment Claude Code is started from (or in the `env` block of `settings.json`), never inside a command: `PIPELINE_ADMIN`, `CLAUDE_TOOLSET_MAINTENANCE`, `GUARD_FAIL_OPEN`, `GATE_PROVENANCE`, `GATE_FINAL_REGRESSION`, `GATE_TREE_CHECK`, `GATE_STRICT_ADVANCE`, `GATE_FINISH_CHECK`, `GATE_STOP_CONTEXT`, `GATE_POST_COMMIT`, `GATE_KNOWN_REDS`, `GATE_RUN_HOLD`, `GATE_WAIT_SLICE`, `CLAUDE_TMP`, `GATE_REMIND_SECS`, `GATE_MCP_ALLOW`, `GATE_LOG`, `GATE_GIT_GUARD`. `CHANGES.md` in the toolset describes each.
