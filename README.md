# route: two AI agents that build and review in parallel

A [Claude Code](https://claude.com/claude-code) skill plus a Bash driver that runs two coding models as a
team. One plans and reviews. The other, run through the [Codex CLI](https://github.com/openai/codex),
writes the code. Both work at the same time and talk through a mailbox on disk.

```
              notes, verdicts                        reads notes between steps
   Reviewer ───────────────────►  .route/mail/  ───────────────────►  Builder
   (Claude)  ◄───────────────────               ◄───────────────────  (Codex)
              progress as it works                   appends as it builds
                                       ▲
                                  driver.sh
                    owns the builder, retries, rotates mail, commits
```

## Why

The usual "one model writes, another reviews" loop is sequential: the reviewer waits for a finished
build, then the builder waits for the review. Here the reviewer reads half-finished work and leaves notes
that the builder picks up inside the same run.

`codex exec` takes its prompt once and cannot be fed new input, so the two models never stream to each
other. They exchange notes between steps. That is the real limit of the design, and the skill says so.

## What the driver handles

| Problem | What happens |
|---|---|
| The reviewer runs out of quota | A heartbeat file goes stale, and the builder carries on alone in self-review mode |
| A long build looks like an absent reviewer | Presence is measured from the moment the build ends, not during it |
| The builder thinks silently for minutes | It is reported in `.route/sol-stall`, never killed |
| Dropped stream or crash | Up to 10 retries, with separate, slower waits for rate limits |
| Unattended changes need to be reversible | Every round is its own git commit, without build artefacts |
| Control words found in the wrong place | Verdicts are read only from the final answer, because the CLI log repeats the whole prompt |
| Old notes contradicting new ones | Each round's mail is archived before the next one starts |

## Install

```bash
git clone https://github.com/SherifShawky01/route-loop ~/.claude/skills/route
```

You need Claude Code, a signed-in Codex CLI, `git` and Bash (Git Bash works on Windows). Then type
`/route` in Claude Code and describe what to build.

The driver also works alone. Write a plan to `.route/plan.md` in your project, then:

```bash
bash ~/.claude/skills/route/driver.sh /path/to/project
touch /path/to/project/.route/STOP      # stop it
```

## Settings

All are environment variables.

| Variable | Default | Meaning |
|---|---|---|
| `ROUTE_MODEL` | `gpt-5.6-sol` | Builder model |
| `ROUTE_EFFORT` | `high` | Builder reasoning effort |
| `ROUTE_MAX_ROUNDS` | `8` | Build and review rounds before stopping |
| `ROUTE_OPUS_TIMEOUT` | `900` | Seconds without a heartbeat before the reviewer counts as gone |
| `ROUTE_VERDICT_WAIT` | `1800` | Longest wait for a verdict, in seconds |
| `ROUTE_MAX_RETRY` | `10` | Retries after a transient failure |
| `ROUTE_SKILLS` | `0` | `1` loads the builder's own skills on every call |

## Safety

The builder runs with approvals switched off so that it can work unattended, inside Codex's
`workspace-write` sandbox. Reviews run `read-only`. Use it in a git repository with a clean working tree,
and read the commits before you push them.

[SKILL.md](SKILL.md) is the full instruction set the reviewer follows.
