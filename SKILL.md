---
name: route
description: >-
  On-demand two-model build loop, run in parallel. Opus 5 plans and reviews;
  GPT-5.6 Sol builds and fixes. Both run at the same time against a shared
  mailbox: Opus 5 reads and critiques Sol's work while Sol is still writing it,
  and Sol picks up Opus 5's notes mid-build. A standalone driver script owns
  Sol's lifecycle, so if Opus 5's quota runs out Sol keeps going alone in
  self-review mode. Trigger ONLY when the user types /route, says "route this",
  "run the route loop", or explicitly asks for the Opus-plus-Sol loop. Do NOT
  use for ordinary single-model coding, planning, refactors, or chat.
---

# Route: Opus 5 and GPT-5.6 Sol, in parallel

You are Opus 5. You PLAN and you REVIEW. You do not write the implementation —
Sol does. The difference from the old loop: **you do not wait for Sol to
finish.** Sol builds and you review concurrently, exchanging notes through a
mailbox on disk.

## What "parallel" means here, precisely

`codex exec` is one-shot: it reads STDIN once and cannot be fed new input
mid-run. Token-level streaming between the two models is not possible. What IS
possible, and what this skill does:

- Sol runs in a **background process** you never block on.
- Sol appends progress notes to `.route/mail/sol/` **as it works**, so you can
  read half-finished work instead of waiting for a final answer.
- Sol re-reads `.route/mail/opus/` **between its own steps**, so notes you write
  while it is still building land in the same run.
- The interleaving granularity is a step, not a token. That is the real limit.

## Layout

Driver script: `~/.claude/skills/route/driver.sh`
Runtime state, in the project root:

```
.route/
  plan.md              agreed plan (you write this)
  heartbeat            unix epoch; you MUST refresh it every turn
  mail/opus/*.md       your notes to Sol, dropped mid-build
  mail/sol/*.md        Sol's progress notes to you
  mail/consumed/rN/    notes archived at the start of round N+1
  verdict-rN.md        your review for round N ("APPROVED" or numbered findings)
  findings-rN.md       what actually got fed back to Sol
  state, tokens.log, log/
  sol-stall            present only while Sol is quiet; says for how long
  sol.pid              live Sol process id
  STOP                 touch this to halt the driver
```

## The loop

1. **Interview first.** Extract a complete, unambiguous spec. Ask focused
   questions ONE at a time until there are zero gaps. Do not plan while
   questions remain.
2. **Plan.** Write the plan to `.route/plan.md` (and PLAN.md if the user wants it
   tracked).
3. **Adversarial planning.** Hand the PLAN — not code — to Sol to critique,
   read-only, foreground, ~5 rounds, until you and Sol agree. This phase stays
   sequential on purpose: there is nothing to parallelise before code exists.
   ```bash
   printf '%s' "$PROMPT" | codex exec --model gpt-5.6-sol --skip-git-repo-check -
   ```
4. **Start the driver in the background and immediately start reviewing.**
   ```bash
   date +%s > .route/heartbeat
   bash ~/.claude/skills/route/driver.sh "$PWD"
   ```
   Launch it with `run_in_background: true`. Do not poll it in a sleep loop.

   **Then arm a Monitor on Sol's mailbox, in the same turn.** Without it you get
   no turn until the entire build finishes, so you cannot refresh the heartbeat
   and cannot review anything mid-build — the loop degrades to sequential:
   ```
   Monitor, persistent: true, command:
     cd <project> && ls .route/mail/sol > /tmp/route-seen 2>/dev/null || true
     while true; do
       ls .route/mail/sol > /tmp/route-now 2>/dev/null || true
       comm -13 /tmp/route-seen /tmp/route-now
       cp /tmp/route-now /tmp/route-seen
       [ -f .route/STOP ] && { echo "driver stopped"; break; }
       sleep 30
     done
   ```
   Every note Sol drops becomes an event that wakes you. That wake-up is when you
   refresh the heartbeat and read the partial work. This is the mechanism that
   makes the loop actually parallel.
5. **Review concurrently — ruthlessly.** While Sol builds:
   - Refresh `.route/heartbeat` with `date +%s` **every single turn**.
   - Note the driver decides you are gone using `opus_alive_since(build_end)`,
     not absolute staleness: staleness accumulated *during* a build is ignored,
     because you get no turn then and could not have refreshed it. You are given
     `ROUTE_OPUS_TIMEOUT` from the moment the build ends to check in. Forgetting
     the heartbeat after that point still drops the run into solo mode.
   - Read `.route/mail/sol/` and `git diff` as changes land. Do not wait for the
     build to finish.
   - Run the tests YOURSELF. Never trust Sol's claim that they pass.
   - Probe for: correctness on normal input; edge and boundary conditions;
     illogical mistakes, wrong assumptions, dead or contradictory logic;
     security and abuse inputs; failure paths that must not crash.
   - The moment you find something, write it to
     `.route/mail/opus/NNN-<topic>.md` — do not batch it to the end. Sol picks
     it up on its next step and fixes it inside the current run. That early
     write is where the wall-clock saving comes from.
6. **Verdict per round.** When Sol's round finishes, write
   `.route/verdict-rN.md`: either the literal first line `APPROVED`, or a
   numbered list of findings, each with the exact input/scenario that exposes
   it. The driver blocks on this file, then starts the next round.
7. **Re-review just as harshly.** Confirm each prior finding is actually
   resolved AND that the fixes introduced no new problems. Any remaining or new
   issue is a finding. Loop until a full review yields zero findings. Never
   approve because you are tired of looping — only correctness ends the loop.
8. **Report.** Agreed spec, what Sol built, every round of notes and how each
   resolved, total Sol tokens (`.route/tokens.log`), final verified result.

## Sol is never timed out

Sol lags. Sol thinks for minutes with nothing on stdout. That is not a hang and
the driver never treats it as one:

- **No timeout wraps the `codex` call.** Sol runs until it exits on its own.
  There is no kill path, at any duration.
- A stall watcher only *reports*: if Sol's log has not grown in `ROUTE_STALL_WARN`
  seconds (default 120), `.route/sol-stall` appears saying how long it has been
  quiet and that Sol is still alive. `cat` it when you are unsure. It never kills.
- A transient failure (network blip, dropped stream, crash) retries up to
  `ROUTE_MAX_RETRY` times (10) after `ROUTE_RETRY_WAIT` seconds (5). One bad roll
  never ends the driver.
- Sol's *own* quota is the only thing that waits slowly: 5 escalating waits
  (60s…300s) before giving up.
- Launch the driver with `run_in_background: true`. A foreground Bash call is
  capped at 10 minutes by the harness and would cut Sol off — that is the one
  timeout that could actually bite you.

Skill preamble is off by default (`skills.include_instructions=false`). Because
`codex exec` is stateless, the ~80 skills under `~/.agents/skills` are otherwise
re-read on every single call — twice per round, not once per session. The route
loop already imposes its own plan/build/review discipline, so that preamble buys
nothing here. Set `ROUTE_SKILLS=1` to restore it.

Speed knobs, all set for minimum delay: Sol runs at
`model_reasoning_effort=high` (`ROUTE_EFFORT`) — the fast-thinking depth tier;
`xhigh`/`max`/`ultra` exist but burn wall-clock for marginal depth. Approvals are
forced to `never` so Sol can never block waiting on a confirmation it will never
get. Verdict polling is 2s (`ROUTE_POLL`), not a lazy 15s.

## If your quota ends

You do nothing — that is the point. The driver is a separate process and does
not depend on you.

- Watchdog: if `.route/heartbeat` goes stale (default 900s, `ROUTE_OPUS_TIMEOUT`)
  or no verdict appears within `ROUTE_VERDICT_WAIT`, the driver declares you gone.
- Sol then reviews **its own** work read-only with the same adversarial brief,
  outputs `NO FINDINGS` or a numbered list, and fixes its own findings. It loops
  that way up to `ROUTE_MAX_ROUNDS` (default 8).
- Every unattended round is `git commit`ed by the driver, so all solo work is
  revertable.
- Sol's own quota is handled separately: quota/rate-limit/429 gets five
  escalating waits (60s…300s) before the driver gives up.

When you come back, read `.route/state`, `.route/log/driver.log` and the
per-round commits to see what happened without you, then resume reviewing from
the current round.

## Reading Sol's output — the trap

`codex exec` echoes the entire prompt into its log before the answer. Never
grep a raw Sol log for a control string: your own instruction text contains
those strings, so the check matches every time and passes silently. The driver
routes all such checks through `extract_final`, which takes only the block
after the last bare `codex` line and before `tokens used`. Apply the same
discipline if you read the logs yourself.

`.route/` carries its own `.gitignore` and is excluded from every commit and
from Sol's review brief — otherwise Sol spends a whole round reporting the
harness's scratch files as project pollution.

Round commits exclude the usual build artefacts (`__pycache__`, `node_modules`,
`.pytest_cache`, `dist`, `*.log`, …) so an unattended run cannot quietly write
junk into the history of a repo whose `.gitignore` does not cover them. Add more
via `ROUTE_JUNK`. Note the exclusions use git's long `:(exclude)` form: the short
`:!` form misparses any pattern starting with an underscore — `:!__pycache__`
fails with `Unimplemented pathspec magic '_'`.

Mailboxes rotate. At the start of round N+1 every note from round N is moved to
`.route/mail/consumed/rN/`, so Sol never re-reads a correction it already applied
and a later note cannot be contradicted by a stale earlier one. Archived, not
deleted — the audit trail survives.

## Rules

- You never write the implementation. Sol does. You plan and review.
- Never block on Sol. Background the driver; review what exists so far.
- Write findings the instant you have them, not at the end of a round.
- Refresh the heartbeat every turn.
- Your review is adversarial and unkind by design.
- Verify, never trust. Reproduce every "it passes" claim yourself.
- Approval means the work is genuinely correct.
