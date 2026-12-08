# Toolset replacement set: stages 0 to 2, revision 11

This set replaces `hooks/`, `agents/`, `skills/` and `settings.json` under `~/.claude`. It supersedes the earlier stage 0 to 2 sets. Revisions 11 down to 4 are the eight sections directly below. Section 0 is revision 3. Part 1 is revision 2: the fixes from the bypass review, the rewritten instruction emitters, and logging with a post-run report. Part 2 is the record of the earlier stages. **Lanes (stage 3) are still not in this set.**

## Revision 11: one store of machine facts that every hook reads

**The question was whether the saved environment information could be referenced consistently by the hooks. In revision 10 it could not.**

| What revision 10 did | Why that was not consistent |
|---|---|
| Wrote `~/.claude/state/env-facts` at the start of a pipeline | No hook read it. It existed only so the doctor could compare with last time |
| Used display labels as keys (`jq line endings`, `claude code (installed)`) and prose as values (`NOT enabled`) | Not something a script can rely on |
| Kept jq's line-ending answer in a second file, `jq-eol` | Two files, two formats, two lifetimes |
| The tool guard decided case-folding itself, from `OSTYPE` | A second opinion about the machine, separate from `env-compat.sh`, and wrong for a case-insensitive directory on Linux |
| `env_long_paths` asked the Windows registry on every call | Nothing stored, so nothing shared |

**Now.** There is one file, one format, and two functions that every hook uses.

- **The store:** `~/.claude/state/env-facts`. Stable keys (`os`, `jq_eol`, `long_paths`, `path_limit`, `sha_tool`, `detach`, ...; the full list is in the header of `env-compat.sh`), plain values (`true`/`false`, a number, a path, a short word). Also one line per directory saying whether it ignores case, and one line per jq saying how its line endings are handled.
- **Reading:** `env_fact <key>` in a hook; `bash ~/.claude/hooks/env-compat.sh get <key>` or `facts` from a shell. A fact that is in the store is read without starting a process. One that is not is worked out once, added, and read from then on. `env_dir_ci <dir>` does the same for case-insensitivity.
- **Refreshing:** the start of every pipeline works every fact out again and rewrites the store, so from then on every hook reads current values. `env-compat.sh refresh` does it on demand.
- **A record per pipeline:** the pipeline directory gets `env-facts`, a copy of the store as it was when the pipeline started, beside the readable `env-doctor.txt`.

**What reads it now.**

| Consumer | Before | Now |
|---|---|---|
| The `jq` function (every hook) | its own file | the `jq|<path>|<mode>` lines of the store |
| The tool guard's case-folding | `OSTYPE` | `ENV_OS` from `env-compat.sh`, plus `env_dir_ci` for the project directory and `~/.claude` |
| `env_long_paths`, `env_path_limit` (init's path-room check, `tmpdir`, `rm-tree`) | a registry query per call | the `long_paths` fact |
| The doctor's comparison at pipeline start | label keys | the same stable keys the hooks read |

**A behaviour change that follows from it.** On Linux, a project directory that ignores case (a Windows drive under WSL, a network share, ext4 with casefold) is now detected, and the guard folds case there. Before, `.CLAUDE/SETTINGS.JSON` in such a project was not recognised as the protected settings file. Windows and macOS always fold, as before.

**When the store is wrong.**
- **Written on another machine** (a home directory shared between systems): its `sig` line (system and host) does not match, so it is ignored and rebuilt.
- **A different jq on PATH** (a hook and a shell can differ): jq is recorded per path, so each gets its own answer and neither disturbs the other.
- **A fact that has drifted since the last pipeline start:** `doctor` lists every stored fact that no longer matches the machine, under "THE STORED FACTS ARE OUT OF DATE", with the refresh command. The one fact where being wrong is dangerous, jq's line endings, is still corrected by the guard on the spot.
- **Many hooks writing at once:** thirty concurrent writers leave a well-formed file (tested); at worst a line is duplicated or re-derived.

**A bug found while building this, fixed before it shipped:** a process that had read the store before another hook created it would start the file again and discard what the other hook had stored. The store is now re-read before it is ever recreated.

**Cost.** Reading the store adds no process to a hook. The guard takes about 27 ms for a shell call here (it was about 22).

**Wording change from revision 10:** the summary at init now says "since the last check on this machine", because `refresh` also counts as a check.

**Limits.** No hook other than those in the table needed a machine fact; the rest of the keys are recorded for the comparison and for you. Tested on Linux, with Windows imitated; a case-insensitive directory is imitated with a symlink.

**Tests.** 22 more checks (663 in all): every key present after init; the pipeline's copy; reading from the store and not re-guessing; an unknown key; a missing fact worked out once and added; a corrected fact not duplicated; `long_paths` read from the store; the out-of-date report and `refresh`; per-directory case answers; the guard folding case in a case-insensitive project on Linux; jq answers per path; a store from another machine ignored.

## Revision 10: the machine is checked at the start of every pipeline

`env-compat.sh doctor` now runs by itself when a pipeline starts, and says what has changed since the last pipeline started on that machine.

| When | What happens |
|---|---|
| `pipeline-ctl.sh init` (step 2 of every pipeline) | The check runs and its summary is printed with init's own output, so the session reads it before planning. The full report is written to `<pipeline>/env-doctor.txt` |
| The ledger is created for a pipeline that has no report (its directory was made by hand, or copied from another machine) | The check runs then. It is recorded and logged; the session is not interrupted |
| A ledger reset because the plan changed | Not repeated: the pipeline already has its check |

**What the session sees at init** is one of:

- `environment: first check on this machine; recorded.`
- `environment: checked; nothing has changed since the last pipeline started on this machine (<when>).`
- `environment: CHANGED since the last pipeline started on this machine (<when>):` followed by one line per fact, old value then new.

and, when there is something that will get in the way, `environment: WATCH FOR:` with one line each and what to do.

**What is compared.** Facts about the machine, kept in `~/.claude/state/env-facts`: toolset revision, system, host, bash, the installed Claude Code version, jq and how it ends lines, awk, python, git, hashing tool, how runs are detached, path-length limit, Windows long paths and git's `core.longpaths`, code page, locale, temporary directory, shell-call limits. Facts about the directory (case sensitivity, path room) are reported but not compared, since they differ by project.

**What counts as something to watch for:** jq, python or git missing; a jq that needs the slower correction; Windows long paths off, or on without git being told; too little path length left for the pipeline's own files. A machine in order prints none.

**Records.** `env-doctor.txt` in the pipeline directory (the report, and the changes if any); an `environment-checked` entry in `pipeline-log.jsonl` (host, number of changes, what changed, number of things to watch); a line in `pipeline-report.sh`, which also warns when a pipeline has no check on record.

**`hooks/VERSION`** is new: one line naming the revision of this set. The doctor reports it as `toolset`, so a machine that was not re-synced shows up as a change (or as a different value when you compare two machines). The test suite fails if it disagrees with this file's title.

**Limits.**
- The Claude Code version reported is the installed program's (`claude --version`). After an update that is waiting for a restart, the running session is still the older one.
- On the second path (no init), the session is not told; the result is in the file, the log and the report. Every documented way of starting a pipeline goes through init.
- Cost: about twenty short processes once per pipeline. On Windows that includes one registry query and one `chcp`.
- Tested on Linux, with Windows imitated for the long-paths case.

**Tests.** 22 new checks in `environment`: first check, no change, a change listed with old and new values, a problem shown at init, the plain `doctor` not touching the record, the log entry carried over from init, the report line, a pipeline made without init, no repeat on a reset, and `VERSION` against this file.

## Revision 9: known-reds baselines, runs of any length, machine limits

Three reports, three changes. New files: `hooks/junit-evidence.py`, `hooks/gate-run.sh`, `hooks/env-compat.sh` (which replaces `jq-compat.sh`; delete the old file from installed copies, it is no longer sourced).

### 9.1 Known-reds baselines

**Before.** The evidence check demanded `failures=0`. A fixture with known failing tests could not pass until someone produced an adjusted XML by hand.

**Now.** A failing test is accepted when a baseline lists it. Any other failure still fails the evidence.

| Question | Answer |
|---|---|
| What is a baseline? | A file in the repository: one test per line as `Suite.test` (`#` comments, `*` and `?` wildcards), or a JSON list, or the JUnit XML of the baseline run (its failing tests are the list) |
| How does the hook know about it? | The plan: `"known_reds": "<path>"` or a list, on a phase or at the top level of `pipeline.json`. Or the test gate names it when it submits: `--known-reds <file>` |
| Which entries count? | Only those that were already in the file when the pipeline started. The ledger now records the starting commit (`base_head`); the baseline is read as it is now and as it was at that commit, and an entry must be in both |
| Why that rule? | Otherwise a session could add its own new failure to the list. With the rule, an entry added during the pipeline is ignored, and the result says so |
| A baseline that is not committed, or that must grow mid-pipeline? | Your decision: `bash ~/.claude/hooks/pipeline-ctl.sh accept-baseline <session-id> <file>` from your own terminal accepts the file as it stands. The command and the tool guard refuse it from a session |
| What else must hold? | Tests ran; at least one passed; the target test is not itself a known red; every failure the XML counts is attributable to a named test |

- **I did not know your fixtures' baseline format**, so three are supported. If yours is different, send me one and I will add it to `junit-evidence.py`; it is one function.
- **One judgement, two callers.** `junit-evidence.py` is used by the gate hook and by the emitter, so the gate agent is told at submission exactly what the hook will decide: which failures were accepted, which were not, and that adding to a baseline is your decision.
- **Nothing is hidden.** The XML is submitted as the run wrote it. `pipeline-log.jsonl` gets an `evidence-checked` entry with the numbers; the result is kept beside the XML (`evidence-check.json`); the report lists accepted tests as a WARN, and baseline entries that now pass as candidates for removal.
- **Plan signature.** `known_reds` is part of it when present, so adding a baseline to the plan mid-run resets progress like any other plan change. Plans without the field sign exactly as before; existing ledgers are not reset.
- **Ledgers created before this revision** have no starting commit; for those the baseline is compared with HEAD. That is weaker (an entry committed in an earlier phase of the same pipeline counts) and applies only to pipelines already in flight.
- **Switch:** `GATE_KNOWN_REDS=off` ignores baselines; `=worktree` trusts the file as it is (no starting-commit rule).
- `test-runner.md` and `planner.md` say how to use it and what not to do (no adjusted XML, no edits to a baseline, no invented baseline to make a plan satisfiable).

### 9.2 Runs of any length

**Before.** A shell call is cut off after two minutes by default and ten at most. The test gate had no way to hold a 35-minute run: it backgrounded the run and ended its turn, or lost it.

**Now.** `gate-run.sh` starts the run detached, and the gate waits for it in slices, for as long as it takes. There is no maximum anywhere.

| Piece | What it does |
|---|---|
| `gate-run.sh start --name <label> -- <command>` | Launches the command so that it survives the end of the tool call, records it under the phase's `work/runs/`, and prints the expected duration |
| `gate-run.sh wait <run-id> --for 570` | Blocks for one slice and reports RUNNING (elapsed, expected, last output) or FINISHED (exit code). Repeated until FINISHED |
| Expected duration | `--expect <minutes>`; else the longest of the last five recorded runs of that name (`.claude/run-times.tsv` in the project, written when a run finishes); else `expected_run_minutes` on the phase in the plan; else stated as unknown |
| The gate hook | Sends a gate agent back, every time, if it tries to stop while its run is alive, with the wait command. This is what replaces "ended its turn waiting" |
| A run already going | `start` does not start a second one; it hands back the running one. If a gate does return early, the orchestrator is told to invoke it again, and the new invocation is told which run to wait for |
| A run already finished on this exact tree | `start` hands back its result and does not run it again (a second multi-hour run is not paid for a lost gate). `--again` forces a run |
| A run whose process vanished | Reported as DIED, with what to do |

- **The expected time is information, never a limit.** A run past it that is still alive is waited for. `wait` suggests looking for a hang only when a run is over twice its expected time and has printed nothing for a long while (half the expected time, at least ten minutes).
- `test-runner.md` and `perf-benchmarks.md` now say to use it for anything that may exceed about five minutes, and every evidence gate is told the same when it starts.
- **Switches:** `GATE_RUN_HOLD=0` (no hold), `GATE_WAIT_SLICE` (default slice; 100 s when nothing is given, which is safe under the two-minute default).
- **Not verified on Windows:** that a detached run survives the end of the tool call there. On Linux it does (tested, `setsid`). Git Bash has no `setsid`, so `nohup` is used. If Claude Code on Windows kills the process tree when a call ends, the next `wait` reports DIED rather than hanging; tell me if you see that and I will launch through `cmd /c start` there.
- **Not changed:** the shell-call limits themselves. `BASH_DEFAULT_TIMEOUT_MS` and `BASH_MAX_TIMEOUT_MS` in `settings.json` can raise them, but reports differ on whether every version honours them, and nothing here depends on it.

### 9.3 Machine limits

**The report.** A validation worktree in the temporary directory could not be fully deleted on Windows: paths over 260 characters.

**What I found first.** No hook creates that worktree; an agent did, on its own initiative. So the fix is a tool for agents plus the instruction to use it, and separately a review of the hooks' own exposure.

`env-compat.sh` is now the one place for machine differences (the jq handling moved into it unchanged).

| Limit | What is done |
|---|---|
| Paths over 260 characters on Windows | `env-compat.sh rm-tree <dir>` tries `rm -rf`, then `rd /s /q` on the `\\?\` form of the path, then `robocopy /MIR` from an empty directory, then deepest-first deletion; reports what is left and how to enable long paths. `env-compat.sh tmpdir` makes short-named temporary directories under `$CLAUDE_TMP` and warns when the base is too long for a 260-character system. Workers and gates are told to use both, and to say so if something could not be deleted |
| The pipeline's own files | `pipeline-ctl.sh init` warns when fewer than 120 characters of path remain below the pipeline directory (its deepest file needs about 110) |
| Names that are not valid on every system | Pipeline ids, phase ids and gate agent names: letters, digits, dot, underscore, hyphen; at most 64 characters; not a Windows device name (`aux`, `nul`, `com1`...). A plan that breaks this is rejected when first read, and the model is told which name |
| Case-insensitive file systems | Two phase ids, or two pipeline ids, that differ only in case are refused. (The guard's path comparisons already ignored case on Windows and macOS.) |
| Command-line length (32,767 characters on Windows, 128 KB per argument on Linux) | Reviewed every place a hook hands text to another program. One could exceed it: a long list of findings in the emitter, now passed on standard input. A command's text already went on standard input |
| Large input | A 300 KB command is read to its end by the guard (tested) |
| Non-ASCII text and paths | Pass through unchanged; a message cut mid-character in the C locale still yields valid output (tested) |
| Environment variable size | No hook puts unbounded text in an environment variable (reviewed) |
| `rm-tree` safety | Refuses `/`, a drive root, the home directory, a top-level directory, and anything in a `.claude` directory. The guard judges its arguments as it judges `rm` |

`bash ~/.claude/hooks/env-compat.sh doctor` prints what a machine is: system, jq line endings, awk, python, case sensitivity of the current directory, path-length limit and whether Windows long paths are enabled, code page, temporary directory, shell-call limits. Run it once on each environment you sync to.

- **Tested by imitation, not on Windows.** The long-path fallbacks are exercised with stand-ins for `rm`, `cmd.exe`, `robocopy` and `cygpath` that fail in turn. The real commands' quoting under Git Bash is the part I cannot run here.
- **The validation agent's own behaviour** (creating a worktree in a deep temporary directory) is addressed by instruction, not by a mechanism. If you want it mechanical, the guard could refuse `git worktree add` to a path with too little room; say so.

### 9.4 Tests

| Run | Result |
|---|---|
| Linux, normal jq | 619 of 619 |
| Every jq call writing CR LF (both kinds of jq) | 602 of 602 |
| mawk and busybox awk in place of GNU awk | 619 of 619 each |

New groups: `baseline` (40), `longrun` (42), `environment` (55).

## Revision 8: one place for jq line endings; the per-site handling removed

**Your session's report is right, and the fault was mine.** The read that broke is one I introduced when I rewrote the guard: one jq call feeding eleven `read`s at the top of `pre-tool-use.sh`. Git Bash drops the CR at the end of a `$(jq ...)`, so the hooks that read one value at a time worked, and that read kept a CR on every line but the last. The guard then recognised no tool, so its protections were off on that machine while verdicts were refused for want of a ticket. The report's one-line patch would have cured that read; revision 7's shim cures every read, so the patch is not needed.

**Treat pipelines already run on that machine under this set, before revision 7, as not having had the guard.** Verdict recording failed closed, but ledger protection, verdict-file protection and commit gating in `pre-tool-use.sh` were not acting.

**Cleanup: 14 places that stripped CR from jq output are gone.** `hooks/jq-compat.sh` (from revision 9: `hooks/env-compat.sh`) is now the only place that deals with it, and its header states the rule: call `jq` plainly and trust its output.

| File | Removed |
|---|---|
| `phase-gate.sh` | 3: each line of a gate list re-cleaned through `printf | tr` inside a loop (one extra process per gate, per run) |
| `pre-tool-use.sh` | 4: two of the same loops, and `| tr -d '\r'` on the two `allowed-paths.json` reads |
| `pipeline-report.sh` | 5: `| tr -d '\r'` on gate-list and completed-phase reads |
| `gate-rules-lib.sh` | 1 |
| `contract-validate.sh` | 1 |

**Kept, because they clean data, not jq's line endings:**

| Where | What it cleans |
|---|---|
| `pre-tool-use.sh`, field reader (`gsub("[\r\n]"; " ")`) | CR or LF inside a value, such as a file path, so each value is one line |
| `pre-tool-use.sh`, lexer (`gsub(/\r/, "", s)`) | CR in the text of a command |
| `pre-tool-use.sh`, network notice; `gate-rules-lib.sh`, first finding; `work-guard.sh` (2) | Flattening multi-line text into one line for a message |
| `pre-tool-use.sh`, agent state file; binding-file reads (`tr -d '[:space:]'`, 5 places) | Reading a small file, not jq |
| `emit-gate-verdict.sh`, test count | Output of python, which a native Windows python also ends with CR LF |

**The guard no longer goes quiet if the shim is absent or wrong.** No value it reads can contain a CR, so a CR there means jq is writing CR LF unhandled. The guard then asks the shim to examine jq again and re-reads; if that does not cure it (for example `jq-compat.sh` was not copied with the rest of the hooks), it refuses every call with a message saying what to copy. Before this, that state allowed every call.

**The shim.** Restructured into functions, with `jq_compat_reprobe` for the guard to call. It now finds jq with `type -P`, so it always examines the program and never its own function.

**Test suite on Windows.** The harness now sources the shim too, since it reads jq output itself, and links the jq that is in use into its reduced-PATH tests. On a machine whose jq writes CR LF it tests the real jq and skips the imitations. `TEST_JQ_FORCE=1` imitates such a machine elsewhere.

| Run | Result |
|---|---|
| Linux, normal jq | 482 of 482 |
| Every jq call on the machine writing CR LF, jq knows `--binary` | 465 of 465 |
| The same, jq does not know `--binary` | 465 of 465 |

(465 because the imitation checks are skipped when the machine's own jq already writes CR LF.) Two failures in the first such run were the harness's, not the hooks': it copied the guard without its shim, and linked a different jq from the one in use. Both fixed.

**New checks in `jqcompat` (23 in all):** no hook strips CR from jq output itself; every hook that calls jq sources the shim; an out-of-date remembered answer is corrected by the guard; a missing shim with a CR LF jq is refused, with the message; an LF jq with the shim missing still works.

**Limits.** Still imitated on Linux: I have not run a real Windows jq, and the imitation does not drop the trailing CR the way Git Bash does (it is the stricter case). Which mode your jq gets is in `~/.claude/state/jq-eol` after the first hook run.

## Revision 7: the network notice names what tripped it; a Windows jq hazard closed

**The report.** "Network operation detected: cd /c/src/PDFE" on a local change of directory.

**Not reproduced as stated.** A change of directory on its own does not trip the check in this set or in your original hooks, in any arrangement I could build: with mawk, GNU awk (what Git Bash has) and busybox awk; with case folding on; with a jq that writes CR LF. What both sets do is check the WHOLE command and then print only its first 80 characters. So when a command starts with `cd <dir>` and something later in it matches, the notice shows the `cd`.

| Command | Original hooks | This set |
|---|---|---|
| `cd DIR` | allowed | allowed |
| `cd DIR && git status` | allowed | allowed |
| `cd DIR && grep -rn 'ssh ' .` | **asks** (matches the text `ssh ` anywhere) | allowed |
| `cd DIR`, then on the next line `git commit -m 'add fetch of curl results'` | **asks** (matches text inside the message) | allowed |
| `cd DIR && make fetch`, `cd DIR && ./scripts/fetch.sh` | allowed | allowed |
| `cd DIR && git fetch origin` | asks | asks |

If the machine was running your original hooks, the cause was most likely the second kind: text somewhere after the `cd`. This set has matched on command words, not text, since revision 2. If it was running this set, something after the `cd` was a command on the list (`curl`, `wget`, `fetch`, `ssh`, `scp`, `git fetch`, `npm install|i|ci|update`, `pip install`, and the other installers), and the notice hid which.

**Fix.** The notice now names the match and shows the command on one line, up to 160 characters:

`Network operation detected: 'git fetch' in: cd /c/src/PDFE && git fetch origin -- approval needed.`

The match is also in `pipeline-log.jsonl` (`rule=network-command`, `match=`). If it trips again on something local, that line says exactly what to take off the list. `pre-tool-use.sh`, section C.

**Found while testing this: a jq that writes CR LF switches the guard off.** A jq built as a native Windows program ends its lines with CR LF unless given `--binary`. Every value a hook reads from it then ends in a CR, nothing compares equal, and the result is silence, not an error: with such a jq, 253 of the 459 checks failed. The guard stopped asking about network calls (WebFetch included), and 18 toolset-protection checks and 20 shell-command checks failed with it. Your original hooks read jq the same way, so a machine where they work has a jq that writes LF (the MSYS2 one does). I do not know which jq your Windows machines have. To check one: `jq -n '"a"' | od -c | head -1`; a `\r` in the output means it is affected.

- New `hooks/jq-compat.sh`, sourced by every hook script that calls jq (one added line at the top of each of 22 scripts). On Linux and macOS it does nothing. On Windows it examines jq once per machine, remembers the answer in `~/.claude/state/jq-eol`, and from then on either passes `--binary` to every jq call or strips the CR. Exit codes are kept.
- With it, the whole suite passes with the hooks given a CR LF jq, in both modes (475 of 475).
- This is the one change that touches scripts of yours I had otherwise left alone: `stop-work-guard.sh`, `heartbeat.sh`, `hook-liveness-guard.sh`, `precompact-marker.sh`, `record-session.sh`, `require-pipeline.sh` and `pipeline-progress-lib.sh` each gain that one line and nothing else.

**Tests.** `network` gains 12 checks (a `cd` alone, `cd` then local commands, text that mentions network tools, a later-line match, a match past the shown part). New group `jqcompat` (16 checks). The suite also now passes under GNU awk and busybox awk as well as mawk.

**Limits.** The CR LF jq is imitated on Linux; I have not run a real Windows jq. I could not confirm which command produced your notice.

## Revision 6: the status line shows current, account-wide usage

**What I could and could not see.** The `settings.json` in the archive you gave me has `statusLine` set to `jq -r '.workspace.project_dir'`, which prints only a path. The line you pasted (`[Fable] playbook | 5h: 5% | 7d: 0%`) comes from a script or setting that is not in that archive, so I could not read why yours freezes. The documented behaviour gives three reasons a line like it goes stale, and the replacement deals with each:

| Reason (code.claude.com/docs/en/statusline) | In your case | What the replacement does |
|---|---|---|
| The command re-runs on events in the main session (a new assistant message, a mode change, a window reaching its reset time). Those go quiet while the main session waits on background agents | Your line showed 9 background tasks | `refreshInterval: 30` in `settings.json` re-runs it every 30 seconds as well |
| `rate_limits` in the input is what the server sent with that session's own last API response | Sessions side by side each show a different, older figure | Every run records its session's figures; the line shows the newest any session on the machine has |
| A run that is still going when the next update arrives is cancelled, and a failing run blanks the line | Unknown without your script | No network call; about 25 ms; always prints a line and exits 0 |

**Files.** `hooks/statusline.sh` (new). `settings.json`: `statusLine` is now `{"type":"command","command":"bash ~/.claude/hooks/statusline.sh","refreshInterval":30}`. `refreshInterval` is in the settings schema of the installed 2.1.333 (minimum 1, seconds).

**Output.** The same shape as yours: `[Model] project | 5h: 12% | 7d: 3%`. With no subscription figures (API-key use) it prints `[Model] project`.

**How the account-wide figure is worked out.**
- Each run writes `~/.claude/state/usage/<session-id>.json` with the two windows as that session was given them, and the time that session last had an API response.
- The line shows, per window, the highest figure among records of the latest window (latest `resets_at`). Within one window usage only goes up, so the highest is the newest; a record of a later window replaces an earlier one even if its figure is lower. A window whose reset time has passed, with nothing newer on record, shows 0%.
- A new session shows the account's figures at once, before its own first response.
- If the newest record is more than 15 minutes old the line says so: `(as of 22m ago)`.

**How accurate that is.** The figure is as fresh as the last API response of any session on that machine. Use from another machine or from the Claude apps appears when a session on this machine next gets a response. That "within a window usage only goes up" is my assumption from the windows having a fixed reset time; the docs do not state it.

**What I did not do: ask the server directly.** The installed program has a usage endpoint that its `/usage` screen calls. It is not a documented interface, it needs the login token from the credentials file, and a network call in a status line gets cancelled under load. I did not build on it. If you want it anyway, the safe form is a separate, rate-limited refresher that writes one more record into the same directory; the status line would pick it up unchanged.

**"Update when a phase or pipeline completes."** Claude Code decides when the command runs; a hook cannot trigger it. A phase completing produces an assistant message, which is one of the triggers, and the 30-second timer covers the rest.

**Switches.** `STATUSLINE_STALE_SECS` (default 900), `STATUSLINE_SHARED=0` (this session's figures only), `CLAUDE_USAGE_DIR`.

**Limits.** Tested with constructed inputs on Linux, not in a live session, and not on Windows or macOS. On Windows the command runs through Git Bash when it is installed (docs), which the hooks need anyway. On a Claude Code version without `refreshInterval` the line still works and updates on events only; I have not checked which version added it.

**Tests.** New group `statusline` (27 checks): two sessions agree on the higher figure; a new session shows the account's figures; a later window replaces an earlier one; an ended window; the age note; unchanged input does not rewrite the record; a damaged record; no figures; Windows path; bad input; a session id cannot name a file outside the store.

## Revision 5: a pipeline runs through its phases without pausing

**The fault.** Sessions paused at phase boundaries in spite of STOP=FAIL, until they were told to read the hook scripts. Three causes, all reproduced in the sandbox against your original hooks (`docs/phase-transition-test.txt`):

| # | Cause | Evidence |
|---|---|---|
| 1 | After the commit, nothing advanced the phase and nothing was said. The gate hook looks for the commit only on Stop and SubagentStop, so the ledger kept showing the committed phase until the turn ended or a later gate returned. A session that had read the hooks knew it could carry straight on; nothing told the others | `phase-gate.sh` advance loop; `docs/straight-on-test.txt`: the ledger stays on phase 1 through the first edits and a worker subagent, until the next gate returns |
| 2 | Both Stop hooks stand aside when `stop_hook_active` is true, and Claude Code keeps that flag true for the rest of a turn once any Stop hook has continued it. So the first boundary of a turn was handled and every later one was not: the commit was not detected, the phase did not advance, nothing was said, the turn ended | Installed Claude Code 2.1.332: the flag is set on a Stop-hook continuation and is in the loop state that every following step copies; only the per-step counters are reset. Sandbox case C2: ledger stays on phase 2 |
| 3 | What the gate hook concluded at a turn end went to the user's screen only (`systemMessage`), and from a subdirectory the gate hook did nothing at all | Sandbox cases A, B, D. Cause 3 was already fixed in revision 2 |

Revisions 2 to 4 fixed cause 3 and part of cause 1 (the model is told to commit when the last gate returns). Causes 1 and 2 were still present in revision 4, so from the second phase boundary of a turn onward it would have paused the same way.

**What changed.**

| Change | File |
|---|---|
| New hook, PostToolUse on `Bash` and `PowerShell`. When the phase is waiting for its commit and HEAD has moved, it runs the gate hook's advance check there and then, and tells the model: commit seen, now in phase N, first action. It parses no command; it compares HEAD with the commit marker, so the spelling of the commit does not matter. Subagent shell calls are ignored | `post-commit.sh` (new), `settings.json` |
| The gate hook no longer stands aside on `stop_hook_active`. It always does its bookkeeping (commit detection, advance). It continues the turn, with the state and next action, only when something has changed since the model was last told: the phase, the set of passed gates, the commit marker, the number of verdicts submitted, or the working tree. No change, no continuation, which is what prevents a loop | `phase-gate.sh` |
| The state block says what follows the commit: "then start phase N+1 in this same turn", or "then the pipeline is complete". If the commit is already in, it says so instead of repeating "commit now" | `gate-rules-lib.sh` |
| Rule 8 added to the re-emitted rules: a finished phase is not a finished pipeline; a turn ends early only for a user decision or a real blocker, and says which | `gate-rules-lib.sh` |
| The turn-end notice says a real stop is fine and will not be held again for the same state | `phase-gate.sh` |
| New section "Phase boundaries: why a pipeline does not need to pause" | `GATE-RULES.md` |
| The report states how many phases advanced straight after the commit and how many turn ends were continued | `pipeline-report.sh` |

**What a run looks like now.** Last gate returns: told to commit and that the next phase follows in the same turn. Commit command returns: phase advances, told the next phase and its first action. If the turn ends anyway at any point with the pipeline unfinished, it is continued once with the state. If it ends again with nothing changed, it is allowed to end; that is the path for a real question to you.

**What is not changed.** `stop-work-guard.sh` is yours and untouched. It still stands aside when `stop_hook_active` is true, so it opposes a stop at most once per user prompt (and three times per phase). The gate hook now covers the later stops. If you want the stop guard to rely on its own per-phase counter instead of the flag, that is a small change; say so.

**Switches.** `GATE_POST_COMMIT=0` turns the new hook off (the phase then advances at the next Stop or gate, as before). `GATE_STOP_CONTEXT=0` turns the turn-end continuation off, as before.

**Cost.** The new hook adds about 14 ms to a shell call when the session has no pipeline, and one run of the gate hook after each phase's commit.

**Limits.**
- Tested by feeding the hooks the payloads Claude Code sends, not in a live session. That Stop-hook context continues a turn, and that PostToolUse context reaches the model, are from the current docs and from the 2.1.332 program text.
- The hooks now remove every mechanical reason to pause and say what to do at each point where a pause used to happen. Whether a model then stops anyway is its behaviour; a second stop with nothing changed is deliberately let through.
- Claude Code itself ends a turn after 8 consecutive Stop-hook continuations with no tool call between them (`CLAUDE_CODE_STOP_HOOK_BLOCK_CAP`). The once-per-change rule keeps well under it.
- In a workspace root that is not a git repository there is no commit to wait for when the shell is at the root; the phase advances when its last gate returns, as before.

**Tests.** New group `nopause` (36 checks): told at the commit; ledger advances with no turn ended; a stop straight after is continued once and then let go; a later boundary in the same turn (flag true) still advances and continues; work done since counts as a change; a paused pipeline is not pushed; the last phase; both switches; a commit of a tree the gates did not see does not advance and says why.

## Revision 4: the user-level CLAUDE.md is protected; a matching CLAUDE.md is supplied

**Guard.** `~/.claude/CLAUDE.md` is now on the guard's protected list, with the hooks, agents, skills, commands and settings. A session can read it and cannot write, edit, append to, move, replace or delete it, with any file tool or shell command the guard already recognises for the rest of the toolset. Reason: the file is loaded into every session on the machine, so a session that could rewrite it could rewrite its own standing rules. `pre-tool-use.sh`, `is_toolset_path`.

- Project instruction files (`<project>/CLAUDE.md`, `<project>/.claude/CLAUDE.md`, `CLAUDE.local.md`) are not affected. Sessions keep editing those.
- On Windows and macOS the path is compared without regard to case, like the rest of the list.
- To edit the file from a session on purpose, start that session with `CLAUDE_TOOLSET_MAINTENANCE=1`, the same switch as for the rest of the toolset. Editing it in your own editor is unaffected.
- What you will notice: asking a session to "add this to my user instructions" is refused with rule `toolset-write`, and the refusal is in `pipeline-log.jsonl` when a pipeline is active.
- Not covered: `~/.claude/rules/` (personal rules, loaded at launch the same way; docs: code.claude.com/docs/en/memory) and any file the CLAUDE.md pulls in with an `@path` import. Your file has no imports. Say if you want the rules directory added.

**Commits in a workspace-rooted pipeline: no change.** Your decision was that commits wait for the phase's gates, which is what revision 3 already does. `docs/workspace-commit-test.txt` in this archive is the evidence.

**`CLAUDE.proposed.md`** (top of the archive; not one of the four things the set replaces) is your CLAUDE.md corrected to match this set. It replaces `~/.claude/CLAUDE.md` when you are satisfied with it. `docs/claude-md-review.md` lists every difference from your file and why.

**Tests.** 13 new checks in the `toolset` group: write, edit, append, `sed -i`, `cd` then redirect, move over, delete, and the lower-case spelling are refused; reading is allowed; project instruction files stay writable; the maintenance switch works.

## 0. Revision 3: full test suite in the last phase

**Why.** After a fix, only the current phase's gates run again, and the test gate runs scoped to what that phase touched. Completed phases are never re-tested, so a change in a late phase could break early work without any gate seeing it.

**What happens now.**

| Step | Mechanism | File |
|---|---|---|
| The last phase has a test gate | If any phase of the plan lists `test-runner`, the validator adds it to the last phase (before `claim-check`) when the pipeline starts. The planner is told to plan for it | `validate-pipeline.sh`, `agents/pipeline/planner.md` |
| There it runs everything | `test-runner` reads the plan: in the last phase it runs the whole suite, with no path or name filter and no stop-at-first-failure, and submits with `--scope full`. In earlier phases it stays targeted and submits `--scope targeted`. The gate is told which applies when it starts | `agents/pipeline/test-runner.md`, `subagent-start.sh` |
| A targeted run is not accepted there | In the last phase the gate hook counts a `test-runner` PASS only if the verdict says `scope: full` | `phase-gate.sh`, `emit-gate-verdict.sh`, `contracts/gate-verdict.v1.json` |
| The orchestrator knows | The state block says "This is the FINAL phase: test-runner runs the FULL test suite here" | `gate-rules-lib.sh`, `GATE-RULES.md` |
| You can check afterwards | Each test verdict records its scope and the number of tests in its XML. The report confirms the full run, fails a finished pipeline that has none on record, and warns when a "full" run holds fewer tests than an earlier targeted one, or when no phase ran tests at all | `pipeline-report.sh` |

**What you will notice.**

- The last phase takes one full suite run longer. If a gate in the last phase fails and the code is fixed, the full suite runs again, because the fix cancels the PASS.
- Failures that belong to earlier phases surface in the last phase and are fixed there. Earlier phases are not reopened.
- A plan with no `test-runner` in any phase is left alone, so projects without tests are not held at the end. The report warns about such a pipeline.
- A pipeline already running picks the rule up when it reaches its last phase, if that phase lists `test-runner`. The validator does not add the gate to a plan that is already past its first phase. If a pipeline is already in its last phase with a targeted test PASS on record, that PASS stops counting at the next hook check and the test gate has to run again, in full.

**Limit.** "Full" is what the gate agent declares. The hook checks that the declaration is there and that the XML is green; it does not run the tests itself. The test count in the report is the cross-check. Having the launcher run the suite itself is part of the lane join step.

**Switch.** `GATE_FINAL_REGRESSION` = `auto` (default, as above), `required` (the last phase always gets `test-runner`, even if no other phase has it) or `off`.

**Tests.** A new group, `final` (20 checks): the gate is added; a targeted or undeclared run is recorded as not counted in the last phase, with the reason in the log; a full run counts; the report confirms, warns and fails as described.

Everything was built and tested on Linux only (bash 5.2, mawk, jq 1.7, git 2.43). Windows/msys2, macOS, bash 3.2 and BSD awk were not available to me. Section 1.7 lists what you need to verify.

## 1. This revision

### 1.1 Install

1. Copy `hooks/`, `agents/`, `skills/` and `settings.json` over the existing ones, all four together.
2. If you did not do it for the first set, delete `agents/development/#Untitled-1#` and `agents/architecture/network-infrastructure-analyst.md` at the destination.
3. Run `bash ~/.claude/hooks/tests/run-tests.sh` on each machine and each operating system. It should end with `failed: 0`. Send me any failures.
4. `settings.json` sets `bypassPermissions` and registers one more hook (PostToolUse on the Agent tool). Set `defaultMode` back to `auto` on any machine you want to hold back.

Pipelines already running are not disturbed: their ledger is adopted as it stands, and verdicts without a tree fingerprint are counted as before.

### 1.2 Your three decisions, as built

| Decision | What the hooks do now |
|---|---|
| Gating stays on in subdirectories, everywhere | Every hook finds the session's pipeline from the current directory or any directory above it (`pl_find_root` in `pipeline-lib.sh`). From `src/` a commit with no gate run is refused, the gate hook records and advances, and the emitter, resume hook and `pipeline-ctl.sh` all resolve the same pipeline. Only the session's own pipeline is found; another session's is never adopted |
| A change after a PASS invalidates that PASS | Each verdict records a fingerprint of the working tree (tracked and untracked files; ignored files and `.claude/` left out). The gate hook counts a PASS only while the tree still has that fingerprint, re-checks every verdict of the phase when any gate returns and at every Stop, and the commit guard refuses a commit when the tree differs from what the gates saw, naming the changed paths. Committing does not change the fingerprint |
| Do all, with logging | Sections 1.3 to 1.5 |

### 1.3 The ten fixes

| # | Fix | Files |
|---|---|---|
| H1 | Pipeline found by walking up from the current directory | `pipeline-lib.sh`, all hooks |
| H2 | Monitor is treated as a shell everywhere (gate block, commit guard, ledger guard, network question). While a gate is pending, an MCP tool is refused unless its name says it only reads, or it is listed in `GATE_MCP_ALLOW` | `pre-tool-use.sh` |
| H3 | A second plan signature covers gate lists and acceptance criteria; changing either resets all progress. A reset now moves the old verdict files aside, so they cannot be re-derived into PASSes at the next Stop (before, "all completions invalidated" left them counting). A phase with no gates can never pass, and a commit in one is refused. Optional `GATE_REQUIRED="karen validator"` puts named gates back into every phase the way `claim-check` is | `validate-pipeline.sh`, `phase-gate.sh`, `pre-tool-use.sh` |
| H4 | While the pipeline is unfinished: `pipeline-ctl.sh bind`, `reattach` and `init` are refused (by the guard and by the script itself); the session's binding file cannot be written; the pipeline directory and the directories above it inside `.claude` cannot be removed or renamed. New `pipeline-ctl.sh abandon <session-id>` is how you retire a pipeline, from your own terminal | `pre-tool-use.sh`, `pipeline-ctl.sh` |
| H5 | A commit is recognised after wrappers, inside `bash -c "…"`, with the command word quoted or backslashed, behind any global option, through a git alias, and inside a script file the command runs. Optional repository-level guard (`pipeline-ctl.sh git-guard install`, or `GATE_GIT_GUARD=1` at `init`): a git `reference-transaction` hook that refuses to move the checked-out branch while gates are pending, whatever command is used and whichever session runs it | `pre-tool-use.sh`, `pipeline-ctl.sh` |
| H6 | Tree fingerprint, as in 1.2. Optional `GATE_STRICT_ADVANCE=1` also requires the commit to contain everything the gates saw before the phase advances (intended for lanes; off by default because untracked scratch files would hold a phase) | `pipeline-lib.sh`, `emit-gate-verdict.sh`, `phase-gate.sh`, `pre-tool-use.sh` |
| H7 | A gate agent that is shadowed by a project-level agent file of the same name is not launched, unless you list the file under `gate_agent_overrides` in `~/.claude/allowed-paths.json`. Project-level `.claude/agents`, `skills`, `commands` and `hooks` are write-protected like the user-level ones | `pre-tool-use.sh` |
| H8 | Repairs to my first set: the marker file that switched tickets on is gone (the ledger flag decides); `GATE_PROVENANCE=required` refuses any unlabelled emitter call with no state file involved; relative paths are resolved for the protected files, and a `cd` inside a command is followed; the checks for the ledger, unlock and ticket names also run on the command's words with quotes removed | `phase-gate.sh`, `pre-tool-use.sh` |
| H9 | The emitter call is never refused by the "gate pending" rule, and the gate agent in flight may run shell commands when Claude Code labels its calls. A second judgment gate now submits on its first run. Where labels arrive, the five-minute unlock is no longer used, so it does not open the shell for the orchestrator or a worker | `pre-tool-use.sh` |
| H10 | Starting a nested `claude` run from inside an unfinished pipeline is refused (`--version` and `--help` are not) | `pre-tool-use.sh` |

### 1.4 What the model is told, and when

One generator, `gate-rules-lib.sh`, produces everything. It leads with state computed from the ledger: the phase, each gate as passed, failed (with its first finding) or not run, and one "NEXT:" action. Seven standing rules follow. The explanations moved to `hooks/GATE-RULES.md`, which the model is told to read before explaining why the pipeline did something.

| When | Hook | To whom |
|---|---|---|
| Every prompt | `inject-gate-rules.sh` | Orchestrator: STOP=FAIL, then state and rules (about 2,000 characters, was 4,200 to 5,500) |
| Session start, resume, after compaction | `session-resume.sh` | Orchestrator: state and rules. Works from a subdirectory |
| A gate agent returns | `post-agent.sh` (new, PostToolUse on Agent) | Orchestrator: what was recorded and the next action |
| Stop, when the state changed since the last Stop | `phase-gate.sh` | Orchestrator: state and next action, as hook feedback. The `systemMessage` for you is unchanged |
| No prompt for 25 minutes | `pre-tool-use.sh` | Orchestrator: state and rules, attached to the next tool call. `GATE_REMIND_SECS` sets the interval, 0 turns it off |
| A gate agent starts | `subagent-start.sh` | The gate: its emit command, and that the orchestrator's prompt is a claim to check, not evidence |
| Any other subagent starts | `subagent-start.sh` | The worker: do not commit, do not touch pipeline state, stay in the project, how to report |
| A call is refused | `pre-tool-use.sh` | The caller: the rule and what to do. A worker subagent is told to stop and report, not to "invoke the gate" |

Feedback on Stop keeps the turn going, which is the intent when a gate is pending or a commit is due. It is sent once per change of state, not when you have paused the pipeline (`work-guard.sh pause`), and not when `stop_hook_active` is set. `GATE_STOP_CONTEXT=0` turns it off.

The evidence-gate "order trap" is gone: a judgment gate that passed before the test XML existed is counted automatically once the XML is green, because every verdict of the phase is re-checked when a gate returns.

### 1.5 Logging and the post-run report

Every hook appends to `<pipeline-dir>/pipeline-log.jsonl`, one JSON object per line. `GATE_LOG=off` disables it.

| Event | Written by | Carries |
|---|---|---|
| `deny`, `ask`, `allow` | tool guard | rule id, tool, caller type, agent id, the command or path (allows only for tools that change things) |
| `gate-launched`, `ticket-issued`, `guard-crash` | tool guard | agent, phase |
| `verdict-submitted` | emitter | phase, agent, verdict, findings count, tree |
| `gate-recorded`, `gate-rederived`, `verdict-stale`, `gate-sent-back` | gate hook | result and why; for a cancelled PASS, the paths that changed |
| `phase-parked`, `phase-advanced`, `advance-held`, `stop-check`, `ledger-busy`, `phase-has-no-gates`, `plan-changed` | gate hook | phase, HEAD, tree, results |
| `ledger-reset`, `plan-signature-adopted`, `mechanism-gate-appended`, `plan-malformed` | validator | the reason, where the pipeline was, where old verdicts were moved |
| `told-model`, `told-subagent` | every emitter | which event, how many characters |
| `refused`, `abandoned` | `pipeline-ctl.sh` | verb, session |

`gate-history.jsonl` (every submission) is unchanged and now includes the tree.

After a run:

```
bash ~/.claude/hooks/pipeline-report.sh <pipeline-directory>
bash ~/.claude/hooks/pipeline-report.sh --all          # from the project root
```

It prints a summary, a list of checks marked OK, WARN or FAIL, refusals by rule, a per-phase table and the FAILs on record. It exits 1 if any check fails. A FAIL means the records contradict each other in a way the hooks should have prevented: a completed phase with a gate that has no PASS on file, a counted verdict with no ticket, gates of one phase that judged different trees, a phase that advanced while the log shows a gate not passed, a phase marked complete that the gate hook never advanced, a PASS recorded that nobody submitted, a guard crash. A WARN is something to look at: a refused attempt on the ledger or the toolset, a reset mid-run, cancelled PASSes, gates that had to be sent back, submissions from unlabelled callers.

### 1.6 What will behave differently

- **Fix first, then gate.** Any edit after a gate passes sends that gate, and the ones before it, back to "not counted". If a build or test run writes files that are not git-ignored, they change the fingerprint and gates will keep being cancelled. The refusal and the log name the paths; add them to `.gitignore`. `GATE_TREE_CHECK=off` is the escape.
- **A root that is not a git repository** has no fingerprint, so nothing is invalidated there and the phase advances as before.
- **Multi-repository workspaces.** Gating now stays on inside a component repository's directory. Commits to a component repository are still free, because the commit guard compares repositories. A component repository outside the project directory must be in `allowed-paths.json`, as before.
- **A verdict submitted by hand does not count**, because it has no ticket. From your own terminal use `PIPELINE_ADMIN=1 bash ~/.claude/hooks/emit-gate-verdict.sh …`.
- **Turns continue after a Stop** when the pipeline state changed, with the next action stated.
- **MCP tools** that do not look read-only are refused while a gate is pending. The test is on the tool's name (`get*`, `list*`, `read*`, `search*`, `query*` and similar). List exceptions in `GATE_MCP_ALLOW`.
- **Project-level agents, skills, commands and hooks** cannot be written from a session without `CLAUDE_TOOLSET_MAINTENANCE=1`.
- **The git guard, if you install it,** applies to everyone using that checkout, you included, and to every pipeline in it. An old pipeline left unfinished will hold the branch until you `abandon` it. Override for one command: `GATE_GIT_ADMIN=1 git …`.

### 1.7 What stays open

Measured with `bypass-tests.sh` (results in `bypass-tests-results.txt`): of the 17 routes in the review, 13 are closed by default, 3 more by an option, and 1 stays open. "Closed" means the route as a session would ordinarily take it is refused. Where the control is a check on command text (the protected files, the binding, the pipeline directory), a session that deliberately hides a name behind a wildcard or a variable can still get past it; the report is the backstop for that.

| Route | Status |
|---|---|
| A second session in the same checkout commits | Open by default. Closed by the git guard |
| A commit spelled through a variable or an interpreter, or a branch moved by `merge`, `reset`, `commit-tree` | Open by default. Closed by the git guard |
| The plan weakened in phase 1 (gates dropped) | Open by default: the reset costs nothing there. Closed for the gates you name in `GATE_REQUIRED`. Rewritten acceptance criteria cannot be prevented; the reset is logged and the report flags it |
| The ledger rewritten through a wildcard or a variable | Open. No text check closes it. The report detects it afterwards (a phase marked complete that the gate hook never advanced) |
| An MCP tool whose name looks read-only but writes | Open |
| A gate told what to conclude by the orchestrator's prompt | Mitigated by the gate's start-up text only |
| A hand-written or stale test XML | Open. The hook parses the XML; it does not run the tests |
| Anything a same-user process can do to files the hooks can write | Open by nature |

The last row is why the hooks cannot be the whole answer. Two measures outside the session remain yours to take: put the hooks in managed settings (`managed-settings.example.json`, sent alongside this set, shows the shape; untested), so that a project file cannot switch them off; and have the final check run where the session cannot reach it (CI, or the lane join step).

### 1.8 Switches

Set in the environment Claude Code starts from, or in the `env` block of `settings.json`. The guard refuses `PIPELINE_ADMIN` inside a command.

| Variable | Default | Effect |
|---|---|---|
| `GATE_PROVENANCE` | `auto` | `required`: an unlabelled emitter call is always refused. Set this once you have seen labels arrive: an `allow` or `ticket-issued` line with a non-empty `agent_id` in a pipeline log proves it. `off`: no provenance rule |
| `GATE_REQUIRED` | empty | Gate agents every phase must list, space-separated |
| `GATE_FINAL_REGRESSION` | `auto` | Full test suite in the last phase (section 0). `required` or `off` |
| `GATE_TREE_CHECK` | on | `off`: no fingerprint, no invalidation |
| `GATE_STRICT_ADVANCE` | 0 | 1: advance only when the commit holds everything the gates saw |
| `GATE_MCP_ALLOW` | empty | MCP tool names (shell patterns) exempt from the pending-gate rule |
| `GATE_STOP_CONTEXT` | 1 | 0: no model feedback on Stop |
| `GATE_REMIND_SECS` | 1500 | Interval of the timed reminder; 0 disables |
| `GATE_FINISH_CHECK` | 1 | 0: do not send a gate back when it stops without submitting |
| `GATE_LOG` | on | `off`: no pipeline log |
| `GATE_GIT_GUARD` | 0 | 1: `pipeline-ctl.sh init` installs the git guard |
| `GATE_GIT_ADMIN` | 0 | 1, for one git command: pass the git guard |
| `PIPELINE_ADMIN` | 0 | 1: the user's override for re-binding, abandoning, and submitting a verdict by hand |
| `CLAUDE_TOOLSET_MAINTENANCE` | 0 | 1: allow writes to the toolset for this session |
| `GUARD_FAIL_OPEN` | 0 | 1: a crash in the guard is a non-blocking error again |
| `PIPELINE_ROOT` | unset | Absolute pipeline root; reserved for lanes |

### 1.9 Tests

`hooks/tests/run-tests.sh`: 663 checks in 30 groups, all passing here, including from the unpacked revision 11 archive. Groups added in revision 2: `subdir`, `tools`, `inflight`, `tree`, `plan`, `tie`, `commit`, `tell`, `report`. Added in revision 3: `final`.

Old guard against new over the same 688 decisions: 111 differ, all intended. One is new in this revision (the emitter call is allowed while a gate is pending). No ordinary build, test, git or search command in the set became blocked.

Guard run time on this Linux sandbox: about 21 ms a call with no pipeline, 56 ms for a shell command with a pipeline active, 23 ms for a Read. The fingerprint costs about 13 ms on a small repository; it runs when a gate submits, when the gate hook runs and at a commit. Measure both on Windows.

### 1.10 Not tested, and what to verify

Platforms as before: nothing ran on Windows/msys2, macOS, bash 3.2 or BSD awk.

Claude Code behaviour this revision relies on, taken from the documentation and present in the 2.1.332 binary, but not executed:

| Relied on | If it does not hold |
|---|---|
| Hook processes run in the session's current directory | Nothing breaks: the walk-up starts from wherever the hook runs |
| PostToolUse fires for the Agent tool, after the gate's SubagentStop | The orchestrator is not told at once; the Stop feedback and the reminder still tell it |
| `additionalContext` on Stop continues the turn; on PreToolUse it reaches the model | The model is told less often; nothing is blocked |
| Tool calls inside a subagent carry `agent_id` and `agent_type` | The gate in flight is not recognised, so the five-minute unlock is used as before. The emitter call is allowed either way |
| A git `reference-transaction` hook behaves on Windows and macOS as it does here | Do not install the git guard there until you have tried it |

After the first real pipeline on each platform, run `pipeline-report.sh` on it and send me the output if anything is marked FAIL or looks wrong.

## 2. Earlier stages (first set), as they stand now

### Stage 0: hygiene

- 70 files converted from CRLF to LF; 7 given a final newline.
- Stray file and duplicate agent removed (install step 2).
- Hook commands in `settings.json` invoked as `bash ~/.claude/hooks/<name>.sh`, so a lost execute bit cannot switch a hook off. The emitter is shown to agents with `bash` as well. `work-guard.sh` and `pipeline-ctl.sh` are still shown by direct path in several prompts and rely on the execute bit.

### Stage 1: guard fixes and bypass mode

- `pre-tool-use.sh` v4: no `grep -P`; every path is brought to one form (slashes, drive letters, `~` and `$HOME`, relative paths resolved, `..` collapsed, case folded on Windows and macOS) and compared on a directory boundary. Quoted paths, option values, assignments, redirect targets, Glob patterns, NotebookEdit, Monitor and commands handed to an inner shell are checked.
- Fails closed for tools that change things.
- Portable hashing and file times, so the gate hooks run where `sha256sum` is missing (stock macOS).
- Atomic ledger writes and one locked section for read, decide and write. Duplicate phase entries under concurrent hooks: 7 to 8 in 30 runs before, 0 after.
- `session-resume.sh` reads `source`; it had never fired.
- Skills take the session id from `$CLAUDE_CODE_SESSION_ID`.
- Evidence gates write their XML inside the pipeline, not to `/tmp/gtest-results.xml`.
- `bypassPermissions` on; `Read` deny rules for `~/.ssh`, `~/.aws`, `~/.gnupg`. No deny rules for the toolset, because production is read-only by file permission and a deny rule cannot be lifted for maintenance.

Paths: all of `/usr`, `/sbin`, `/lib`, `/lib64`, a few read-only system facts, `~/.local/bin`, `~/.local/lib`, `~/.rustup`, and the macOS system directories are allowed. A project that reaches a sibling directory by relative path needs it in `.claude/allowed-paths.json`. Entries there match a directory and its contents; a prefix needs a trailing `*`. A machine-level `~/.claude/allowed-paths.json` is read as well.

### Stage 2: result contract (Option C)

- The emitter takes named flags, resolves pipeline, phase and agent itself, requires a finding for a FAIL, checks the result against `hooks/contracts/gate-verdict.v1.json` and writes nothing if it cannot find the pipeline. The positional form still works.
- Every submission is appended to `gate-history.jsonl`.
- SubagentStart hands the gate its exact command; a gate that stops without submitting is sent back once.
- A verdict is accepted only from the gate agent it names, and counts only with a ticket issued by the guard.

Correction to the first set's notes: tickets and provenance as first delivered could be switched off by deleting a marker file or a state file. Both are repaired in H8. They still do not stop a session that rewrites the ledger itself; see 1.7.

## 3. Not changed

- Everything specific to lanes: the launcher, the `/lane` skill, `join-reviewer`, the planner changes, lane-mode git policy.
- `"continue": false` in some gate hook outputs, and its effect in headless runs.
- The breadth of the network list; sandbox settings; `ask` rules.
- All agents other than the five pipeline gates and `karen`; `planner.md`; `stop-work-guard.sh`, `work-guard.sh`, `hook-liveness-guard.sh`.

## 4. Security checks on this set

Run on the working copy before packaging, per your standing protocol, and run again for revisions 4 to 11 with the same result. No `.git` directories. No swap, temp, backup or editor files. No CRLF. Secret scan: 1,849 keyword hits, almost all in agent documentation; the twelve value-shaped hits are documented examples (AWS's published example key, truncated JWT headers, a base64 placeholder, a token-format placeholder, two grep patterns for key headers). No live credential found. No `security-audit.sh`, `.claude-security.json` or `CLAUDE.md` was added: this is your existing toolset, not a new project.
