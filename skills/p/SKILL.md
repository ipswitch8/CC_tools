---
name: p
description: Explicitly invoke planner first, then execute phased pipeline from registry shards
argument-hint: <task description>
disable-model-invocation: true
user-invocable: true
allowed-tools: Read, Grep, Glob, Bash, Agent
---

Read ~/.claude/agents/registry/manifest.json to identify which shards are relevant to this
task. Always load the pipeline and meta shards. Load additional shards
based on the task domain.

Then:

1. Create the pipeline namespace. Your session id is in the environment of
   every Bash call as $CLAUDE_CODE_SESSION_ID. Use it; "the newest transcript
   file" belongs to whichever session wrote last, which is the wrong one when
   two sessions share a project.
       ~/.claude/hooks/pipeline-ctl.sh init "$CLAUDE_CODE_SESSION_ID"
   Only if that variable is empty (an older Claude Code), fall back to the
   newest ~/.claude/projects/<encoded-project-dir>/*.jsonl basename minus
   `.jsonl`, and say that you did.
   The pipeline-id defaults to the session id.

2. Invoke the `planner` agent with this task description: "$ARGUMENTS", telling
   it to write pipeline.json INTO `.claude/pipelines/<pipeline-id>/`. Wait for
   planner to confirm it is written and report the phase count and sequence.

3. Read `.claude/pipelines/<pipeline-id>/pipeline.json`. For each phase in the
   order it defines:
   a. Use appropriate agents from the loaded registry shards to complete
      the phase work.
   b. After phase work, invoke that phase's gate agents one at a time in the
      listed order, giving each the pipeline id and the phase id. Each gate
      agent submits its own verdict as its final action, with
          bash ~/.claude/hooks/emit-gate-verdict.sh --verdict PASS|FAIL ...
      The exact command is handed to the gate agent when it starts, so you do
      not need to put it in the prompt, and you never run it yourself.
      A gate passes ONLY via that artifact (verdict PASS) — never from prose,
      and never from a verdict file written by anyone but the gate agent.
      On a FAIL, read the findings in
      `.claude/pipelines/<pipeline-id>/gate-artifacts/<phase-id>/<agent>.json`.
   c. Do not advance until all gate agents have passed (artifact-verified).

4. After all gates pass for a phase, COMMIT YOURSELF: git add, then
   git commit -F <msgfile> (or git -C <clone> commit -F <msgfile> for a
   component repo). /g is user-invocable only and never the required route.
   The phase advances on the next Stop. See CLAUDE.md "Phased Execution
   Protocol" for full detail.

Do not begin phase work until pipeline.json exists in the namespace and is confirmed.
