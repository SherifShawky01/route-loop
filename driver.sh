#!/usr/bin/env bash
# route driver — owns Sol's lifecycle independently of Opus 5.
# Survives Opus 5 quota exhaustion: watchdog sees a stale heartbeat and
# flips Sol into unattended self-review mode.
#
# Usage:  bash driver.sh <project-root>
# State:  <project-root>/.route/

set -uo pipefail

ROOT="${1:-$PWD}"
R="$ROOT/.route"

# Sol runs commands through the OS shell, not this bash. On Windows a git-bash
# path like /c/Users/... is meaningless to it, so every path we put INSIDE a
# prompt must be the native form. $ROOT/$R stay POSIX for the driver's own IO.
if command -v cygpath >/dev/null 2>&1; then
  NROOT=$(cygpath -w "$ROOT"); NR=$(cygpath -w "$R")
else
  NROOT="$ROOT"; NR="$R"
fi
MODEL="${ROUTE_MODEL:-gpt-5.6-sol}"
# Sol ladder: low|medium|high|xhigh|max|ultra. `high` is the fast-thinking depth
# tier; xhigh/max/ultra trade a lot of wall-clock for marginal depth.
EFFORT="${ROUTE_EFFORT:-high}"
MAX_ROUNDS="${ROUTE_MAX_ROUNDS:-8}"
OPUS_TIMEOUT="${ROUTE_OPUS_TIMEOUT:-900}"     # heartbeat silence => Opus 5 gone
VERDICT_WAIT="${ROUTE_VERDICT_WAIT:-1800}"    # max wait for an Opus 5 verdict
POLL="${ROUTE_POLL:-2}"                       # verdict poll interval, seconds
STALL_WARN="${ROUTE_STALL_WARN:-120}"         # log-only: Sol quiet this long
MAX_RETRY="${ROUTE_MAX_RETRY:-10}"            # transient Sol failures
RETRY_WAIT="${ROUTE_RETRY_WAIT:-5}"
# `codex exec` is stateless, so the ~80 skills under ~/.agents/skills are
# re-read on EVERY call — twice per round. The route loop already imposes its
# own plan/build/review discipline, so that preamble is pure latency here.
# ROUTE_SKILLS=1 restores it.
SKILLS="${ROUTE_SKILLS:-0}"

mkdir -p "$R/mail/opus" "$R/mail/sol" "$R/log"
: > "$R/tokens.log"

# The driver's own state must be invisible to git and to Sol's review, or Sol
# spends its round reporting our scratch files as project pollution.
printf '*\n' > "$R/.gitignore"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$R/log/driver.log" >&2; }

opus_alive() {
  [ -f "$R/heartbeat" ] || return 1
  local hb now
  hb=$(cat "$R/heartbeat" 2>/dev/null | tr -dc '0-9')
  [ -n "$hb" ] || return 1
  now=$(date +%s)
  [ $(( now - hb )) -lt "$OPUS_TIMEOUT" ]
}

# Alive relative to a moment, rather than in absolute staleness: has the
# heartbeat been written at or after it?
#
# Absolute staleness is the wrong question immediately after a build. Opus 5 gets
# no turn while Sol works — the harness only wakes it when something completes —
# so it cannot refresh anything however present it is. Measuring staleness across
# a 47-minute build therefore sent every long build straight to solo mode without
# ever asking for a verdict, which is exactly what happened on the first real run.
opus_alive_since() {
  [ -f "$R/heartbeat" ] || return 1
  local hb
  hb=$(cat "$R/heartbeat" 2>/dev/null | tr -dc '0-9')
  [ -n "$hb" ] || return 1
  [ "$hb" -ge "$1" ]
}

set_state() { printf '%s\n' "$1" > "$R/state"; }

# codex exec logs echo the whole prompt back before the answer. Never scan the
# raw log for control strings — the prompt itself contains them, which silently
# makes every check match. Extract only the final assistant message: the block
# after the last bare `codex` line, up to the `tokens used` footer.
extract_final() {
  awk '/^codex$/ {buf=""; next} /^tokens used/ {exit} {buf=buf $0 "\n"} END {printf "%s", buf}' "$1"
}

# `git add -A` would sweep build artefacts into the round commits in any repo
# whose .gitignore does not already cover them. Exclude the usual suspects.
# ROUTE_JUNK adds more, space-separated (git pathspec syntax, without the ':!').
JUNK_DEFAULT='__pycache__ *.pyc *.pyo .pytest_cache .mypy_cache .ruff_cache
              node_modules .venv venv *.egg-info .DS_Store *.log dist build
              target .tox coverage .coverage htmlcov'

commit_round() {
  # Long form `:(exclude)` only. The short `:!` form misparses any pattern
  # starting with an underscore: `:!__pycache__` dies with
  # "Unimplemented pathspec magic '_'".
  local -a spec=( ':(exclude).route' )
  local j
  for j in $JUNK_DEFAULT ${ROUTE_JUNK:-}; do
    spec+=( ":(exclude)**/$j" ":(exclude)$j" )
  done

  if ! git -C "$ROOT" add -A -- "${spec[@]}" >/dev/null 2>&1; then
    # Never silently fall back to a bare `add -A` — that is how build artefacts
    # end up in the history unnoticed. Stage only what git already tracks.
    log "WARN: exclude pathspec rejected; staging tracked files only"
    git -C "$ROOT" add -u >/dev/null 2>&1
  fi
  git -C "$ROOT" reset -q -- .route >/dev/null 2>&1
  git -C "$ROOT" diff --cached --quiet && return 0
  git -C "$ROOT" commit -q -m "route: round $1 (driver)" >/dev/null 2>&1 \
    && log "committed round $1"
}

# Watch Sol's output file. Never kills Sol — a slow model is still a working
# model. Only records staleness so the state file tells you Sol is thinking,
# not dead.
stall_watch() {
  local out="$1" pid="$2" last=0 now age
  while kill -0 "$pid" 2>/dev/null; do
    now=$(date +%s)
    last=$(stat -c %Y "$out" 2>/dev/null || echo "$now")
    age=$(( now - last ))
    if [ "$age" -ge "$STALL_WARN" ]; then
      printf 'sol quiet %ss (still running, NOT killed)\n' "$age" > "$R/sol-stall"
    else
      rm -f "$R/sol-stall"
    fi
    sleep 10
  done
  rm -f "$R/sol-stall"
}

# $1 = prompt file, $2 = mode (write|read), $3 = log tag
# Sol is never subject to a timeout. It runs until it exits on its own.
run_sol() {
  local pf="$1" mode="$2" tag="$3" out="$R/log/$3.log" rc
  local -a args=( exec --model "$MODEL" --skip-git-repo-check
                  -c model_reasoning_effort="$EFFORT"
                  -c approval_policy="never" )
  [ "$SKILLS" = 0 ] && args+=( -c skills.include_instructions=false )
  [ "$mode" = write ] && args+=( -s workspace-write )
  [ "$mode" = read ]  && args+=( -s read-only )
  args+=( - )

  log "sol start ($tag, $mode, effort=$EFFORT)"
  local attempt=0 quota=0
  while :; do
    : > "$out"
    codex "${args[@]}" < "$pf" > "$out" 2>&1 &
    local spid=$!
    echo "$spid" > "$R/sol.pid"
    stall_watch "$out" "$spid" &
    local wpid=$!
    wait "$spid"; rc=$?
    kill "$wpid" 2>/dev/null; rm -f "$R/sol-stall" "$R/sol.pid"

    [ $rc -eq 0 ] && break
    [ -f "$R/STOP" ] && return 1

    if grep -qiE 'quota|rate.?limit|429|usage limit' "$out"; then
      quota=$((quota+1))
      # Sol's own quota is the one thing worth waiting out slowly.
      [ $quota -gt 5 ] && { log "sol quota exhausted after 5 waits"; return $rc; }
      log "sol quota/rate-limit, wait $((quota*60))s (${quota}/5)"
      sleep $((quota*60)); continue
    fi

    # Transient: network blip, dropped stream, crash. Retry fast — never exit
    # the driver on one bad roll of the dice.
    attempt=$((attempt+1))
    if [ $attempt -le "$MAX_RETRY" ]; then
      log "sol rc=$rc (transient) retry $attempt/$MAX_RETRY in ${RETRY_WAIT}s"
      tail -n 3 "$out" >> "$R/log/driver.log" 2>/dev/null
      sleep "$RETRY_WAIT"; continue
    fi
    log "sol failed rc=$rc after $MAX_RETRY retries ($tag)"
    return $rc
  done
  # codex prints the count on the line AFTER the "tokens used" label.
  local tk
  tk=$(grep -iA1 'tokens used' "$out" 2>/dev/null | tr -dc '0-9\n' | grep -m1 '[0-9]')
  printf '%s\t%s\n' "$tag" "${tk:-unknown}" >> "$R/tokens.log"
  log "sol done ($tag)"
  return 0
}

# Shared preamble: this is what makes the loop parallel rather than turn-based.
mailbox_rules() {
  cat <<EOF
COLLABORATION PROTOCOL — you are not working alone.
A reviewer ("Opus 5") is reading your changes WHILE you write them and drops
notes into $NR/mail/opus/ as it finds things. You must:
  1. Before starting each significant step, run:  ls $NR/mail/opus/
     and read any file you have not read yet. Treat those notes as binding
     corrections to your current work — apply them in this same run, do not
     defer them.
  2. After each significant step, append a short progress note to
     $NR/mail/sol/<timestamp>-progress.md saying what you just changed and which
     files. This is what lets the reviewer read your work early instead of
     waiting for you to finish. Do this eagerly, not at the end.
  3. Never wait or poll in a sleep loop. Check the mailbox, act, continue.
EOF
}

# Notes are per-round. Left in place they pile up, and Sol re-reads corrections
# it already applied — wasted tokens, and misleading when a later round
# supersedes an earlier note. Archived, not deleted: the audit trail survives.
rotate_mail() {
  # Declare separately: under `set -u`, a var is not yet visible to later
  # assignments in the same `local` statement.
  local prev="$1"
  local dest="$R/mail/consumed/r$prev"
  local moved=0 f
  mkdir -p "$dest"
  for f in "$R/mail/opus"/* "$R/mail/sol"/*; do
    [ -e "$f" ] || continue
    mv -f "$f" "$dest/$(basename "$(dirname "$f")")-$(basename "$f")" 2>/dev/null \
      && moved=$((moved+1))
  done
  [ "$moved" -gt 0 ] && log "archived $moved note(s) from round $prev"
  return 0
}

round=1
while [ "$round" -le "$MAX_ROUNDS" ]; do
  [ -f "$R/STOP" ] && { log "STOP sentinel, exiting"; break; }
  [ "$round" -gt 1 ] && rotate_mail "$((round-1))"

  # ---- build / fix -------------------------------------------------------
  pf="$R/log/prompt-r$round.txt"
  {
    if [ "$round" -eq 1 ]; then
      echo "Implement the following agreed plan. Work in $NROOT."
      echo
      cat "$R/plan.md" 2>/dev/null
    else
      echo "Address EVERY numbered finding below in $NROOT. Do not argue, fix."
      echo
      cat "$R/findings-r$((round-1)).md" 2>/dev/null
    fi
    echo
    mailbox_rules
  } > "$pf"

  set_state "round=$round phase=build"
  run_sol "$pf" write "build-r$round" || { log "sol unrecoverable, exiting"; exit 1; }
  build_end=$(date +%s)

  # ---- verdict: Opus 5 if alive, else Sol self-review ----------------------
  # The wait is always entered. Whether Opus 5 is present is decided from the end
  # of the build onwards, never from staleness accumulated during it — see
  # opus_alive_since. Opus is given OPUS_TIMEOUT from build_end to check in at
  # all, and VERDICT_WAIT in total to produce the verdict.
  set_state "round=$round phase=await-opus"
  log "waiting for Opus 5 verdict r$round (grace ${OPUS_TIMEOUT}s, cap ${VERDICT_WAIT}s)"
  waited=0
  while [ ! -f "$R/verdict-r$round.md" ]; do
    [ -f "$R/STOP" ] && break
    sleep "$POLL"; waited=$((waited+POLL))
    if [ "$waited" -ge "$VERDICT_WAIT" ]; then
      log "no verdict within ${VERDICT_WAIT}s — falling back to solo"
      break
    fi
    if [ "$waited" -ge "$OPUS_TIMEOUT" ] && ! opus_alive_since "$build_end"; then
      log "Opus 5 has not checked in since the build ended — falling back to solo"
      break
    fi
  done

  if [ -f "$R/verdict-r$round.md" ]; then
    if grep -qi '^APPROVED' "$R/verdict-r$round.md"; then
      log "Opus 5 APPROVED at round $round"
      commit_round "$round"; set_state "done approved-by-opus"; break
    fi
    cp "$R/verdict-r$round.md" "$R/findings-r$round.md"
  else
    # -------- SOLO MODE: Sol reviews its own work, read-only ---------------
    log "SOLO: Opus 5 unavailable, Sol self-critique r$round"
    set_state "round=$round phase=solo-review"
    spf="$R/log/selfreview-r$round.txt"
    {
      echo "Read-only adversarial review of the uncommitted changes in $NROOT."
      echo "IGNORE the .route/ directory entirely — it is the harness's own"
      echo "scratch state, not project code. Never report it as a finding."
      echo "You wrote this code. Review it as a hostile reviewer who wants it rejected."
      echo "Run 'git -C $NROOT diff' and 'git -C $NROOT status' to see the changes."
      echo "Run the project's tests yourself; do not assume they pass."
      echo "Probe: correctness on normal input, edge/boundary cases, wrong"
      echo "assumptions, dead or contradictory logic, abuse input and failure"
      echo "paths that must not crash, and regressions against the plan below."
      echo
      echo "--- PLAN ---"; cat "$R/plan.md" 2>/dev/null; echo "--- END PLAN ---"
      echo
      echo "Output ONLY one of:"
      echo "  NO FINDINGS"
      echo "or a numbered list of findings, each with the exact input/scenario"
      echo "that exposes it. Do not edit any file."
    } > "$spf"
    run_sol "$spf" read "selfreview-r$round" || { log "self-review failed, exiting"; exit 1; }
    extract_final "$R/log/selfreview-r$round.log" > "$R/findings-r$round.md"
    # Only the extracted final answer is scanned — see extract_final.
    if grep -qi 'NO FINDINGS' "$R/findings-r$round.md"; then
      log "SOLO: clean at round $round"
      commit_round "$round"; set_state "done approved-solo"; break
    fi
    log "SOLO: findings at round $round: $(head -c 200 "$R/findings-r$round.md" | tr '\n' ' ')"
  fi

  # commit-per-round: every unattended change stays revertable
  commit_round "$round"

  round=$((round+1))
done

[ "$round" -gt "$MAX_ROUNDS" ] && { log "hit MAX_ROUNDS=$MAX_ROUNDS without converging"; commit_round "final"; }

log "driver finished: $(cat "$R/state" 2>/dev/null)"
log "sol tokens:"; cat "$R/tokens.log" 2>/dev/null | tee -a "$R/log/driver.log" >&2
