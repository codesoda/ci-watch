#!/usr/bin/env bash
# watch.sh — block until a PR's GitHub CI checks finish, then print a slim verdict.
#
# The point: ONE blocking call instead of an agent re-running `gh pr checks` over
# and over. It watches one or more PRs at once, waits out the brief post-push
# window where no checks exist yet, rides through transient gh/network errors,
# and writes the full JSON + failing-job logs to a temp file (path printed last)
# so logs never pollute stdout.
#
# Usage:
#   watch.sh [PR ...] [options]
#     PR    PR number(s), URL(s), or branch name(s). If omitted, resolves the
#           current branch's PR via `gh pr view`.
#
# Options (env var fallback in parens):
#   --repo OWNER/NAME   repo for bare PR numbers/branches      (default: cwd repo)
#   --interval DUR      poll spacing      (default 30s; CI_WATCH_INTERVAL)
#   --timeout  DUR      max total wait    (default 30m; CI_WATCH_TIMEOUT) -> exit 124
#   --grace    DUR      how long to wait for checks to appear before declaring
#                       "no checks"       (default 90s; CI_WATCH_GRACE)
#   --fail-fast         return as soon as any check fails (CI_WATCH_FAIL_FAST=1)
#   -h, --help          show this help
#   DUR is plain seconds or a suffixed value: 45s, 30m, 1h.
#
# Output (stdout — slim, one block per PR):
#   PR #<n> — CI <PASS|FAIL|TIMEOUT|NO CHECKS|ERROR> (<passed>/<total>, <wallclock>)
#     <symbol> <name>  <bucket>  <duration>         (job URL appended for failures)
#   ...
#   Full details: <tmpfile>      (full JSON for every PR + log-failed for failures)
#
# Exit code (worst outcome across all PRs):
#   0   all passed   (skipped/neutral count as pass; "no checks" is non-fatal)
#   1   >=1 check failed (or was cancelled)
#   124 timed out before checks finished
#   2   setup/usage error (bad args, missing gh/jq, PR not found), or a watched
#       PR became unreadable mid-run (ERROR verdict: deleted PR, auth/repo loss)
#
# Progress heartbeats go to stderr; stdout is only the summary + details path.

# `arr[$i]` reads fine and is clearer than `arr[i]` — skip the drop-$ style nit.
# shellcheck disable=SC2004
set -uo pipefail

# ----------------------------------------------------------------------------
# helpers
# ----------------------------------------------------------------------------
die() { printf 'ci-watch: %s\n' "$*" >&2; exit 2; }
log_progress() { printf '[ci-watch] %s\n' "$*" >&2; }

# Print the leading comment block (everything from line 2 up to the first
# non-comment line) as help text, stripping the leading "# ".
usage() { awk 'NR==1 { next } /^#/ { sub(/^#[ ]?/, ""); print; next } { exit }' "$0"; }

# Parse a duration ("45", "45s", "30m", "1h") into whole seconds. Validates the
# numeric part before any arithmetic so junk fails cleanly instead of becoming 0.
parse_dur() {
  local v mult n
  v=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
  case "$v" in
    *h) mult=3600; n=${v%h} ;;
    *m) mult=60;   n=${v%m} ;;
    *s) mult=1;    n=${v%s} ;;
    *)  mult=1;    n=$v ;;
  esac
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$((n * mult))"
}

# Pretty-print a whole-second count: 12s / 3m20s / 1h05m.
fmt_secs() {
  local d=${1:-0}
  if   [ "$d" -ge 3600 ]; then printf '%dh%02dm' $((d / 3600)) $(((d % 3600) / 60))
  elif [ "$d" -ge 60 ];   then printf '%dm%02ds' $((d / 60)) $((d % 60))
  else printf '%ds' "$d"
  fi
}

# ISO-8601 (…Z) -> epoch seconds. Tries GNU date then BSD date.
iso_to_epoch() {
  local ts="${1:-}"
  case "$ts" in ''|null) return 1 ;; esac
  date -d "$ts" +%s 2>/dev/null && return 0
  date -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null && return 0
  return 1
}

# Duration between two ISO timestamps. Both parse in the same tz so the offset
# cancels — the difference is correct on GNU and BSD alike. "-" if unknown.
fmt_dur() {
  local s e d
  s=$(iso_to_epoch "${1:-}") || { printf -- '-'; return; }
  e=$(iso_to_epoch "${2:-}") || { printf -- '-'; return; }
  d=$((e - s)); [ "$d" -lt 0 ] && d=0
  fmt_secs "$d"
}

# Classify one PR's checks JSON. Sets PC_TOTAL / PC_RUN / PC_FAIL / PC_PASS,
# the rendered PC_LINES block, and PC_FAILJOBS (space-separated Actions job ids).
# We decide state from `bucket`, never from a command exit code.
process_checks() {
  PC_TOTAL=0; PC_RUN=0; PC_FAIL=0; PC_PASS=0; PC_LINES=""; PC_FAILJOBS=""
  local bucket name st en link sym dur line jobid
  while IFS=$'\t' read -r bucket name st en link; do
    [ -z "$bucket" ] && continue
    PC_TOTAL=$((PC_TOTAL + 1))
    dur=$(fmt_dur "$st" "$en")
    case "$bucket" in
      pass)     sym='✓'; PC_PASS=$((PC_PASS + 1)) ;;
      skipping) sym='⊘'; PC_PASS=$((PC_PASS + 1)) ;;   # skipped/neutral count as pass
      fail)     sym='✗'; PC_FAIL=$((PC_FAIL + 1)) ;;
      cancel)   sym='⊗'; PC_FAIL=$((PC_FAIL + 1)) ;;   # cancelled = not a pass
      pending)  sym='·'; PC_RUN=$((PC_RUN + 1)) ;;     # queued / in_progress / pending
      *)        sym='?'; PC_RUN=$((PC_RUN + 1)) ;;     # unknown -> treat as running
    esac
    if [ "$bucket" = fail ] || [ "$bucket" = cancel ]; then
      line=$(printf '  %s %s  %s  %s  %s' "$sym" "$name" "$bucket" "$dur" "$link")
      jobid=$(printf '%s' "$link" | grep -oE '/job/[0-9]+' | grep -oE '[0-9]+' | head -1)
      [ -n "$jobid" ] && PC_FAILJOBS="$PC_FAILJOBS $jobid"
    else
      line=$(printf '  %s %s  %s  %s' "$sym" "$name" "$bucket" "$dur")
    fi
    PC_LINES="${PC_LINES}${line}"$'\n'
  done < <(printf '%s' "${1:-[]}" | jq -r '
      sort_by(({"fail":0,"cancel":1,"pending":2,"pass":3,"skipping":4}[.bucket]) // 5)
      | .[]
      | [.bucket, .name, (.startedAt // ""), (.completedAt // ""), (.link // "")]
      | @tsv' 2>/dev/null)
}

# Fetch one PR's checks. On success sets FETCH_JSON to a JSON array (possibly []).
# On failure sets LAST_ERR. Returns: 0 ok, 1 transient (retry), 2 fatal (give up).
# We never trust gh's exit code — `gh pr checks` exits non-zero on pending OR
# failing checks — so success is "stdout parses as a JSON array". $2, if
# non-empty, is the repo as OWNER/NAME.
FIELDS='name,state,bucket,link,startedAt,completedAt'
fetch_checks() {
  local sel="$1" repo="${2:-}" out errf
  errf=$(mktemp "${TMPDIR:-/tmp}/ci-watch-err-XXXXXX")
  if [ -n "$repo" ]; then
    out=$(gh pr checks "$sel" --repo "$repo" --json "$FIELDS" 2>"$errf")
  else
    out=$(gh pr checks "$sel" --json "$FIELDS" 2>"$errf")
  fi
  if printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    FETCH_JSON="$out"; rm -f "$errf"; return 0
  fi
  if grep -qi 'no checks' "$errf"; then          # freshly pushed / no CI configured
    FETCH_JSON='[]'; rm -f "$errf"; return 0
  fi
  LAST_ERR=$(tr '\n' ' ' < "$errf" | sed 's/  */ /g'); rm -f "$errf"
  # Permanent failures won't fix themselves on a retry — bail instead of looping
  # until the timeout. Anything else (network blips, 5xx, timeouts) is transient.
  case "$LAST_ERR" in
    *[Cc]ould\ not\ resolve\ to\ a*|*"no pull requests found"*|*"Not Found"*|\
    *"HTTP 404"*|*"HTTP 401"*|*"Bad credentials"*|*[Aa]uthentication*|*"gh auth login"*)
      return 2 ;;
  esac
  return 1
}

# Resolve a PR selector to its number (validates existence). Retries a few times
# so a transient blip at startup doesn't abort. Echoes the number, or fails.
# NB: we request `number,state`, not just `number` — gh echoes a bare `number`
# straight from the input (exit 0 even for a nonexistent PR), so an API-backed
# field like `state` is what actually forces validation.
resolve_num() {
  local sel="${1:-}" r="${2:-}" out tries=0
  while :; do
    if   [ -n "$sel" ] && [ -n "$r" ]; then out=$(gh pr view "$sel" --repo "$r" --json number,state -q .number 2>/dev/null)
    elif [ -n "$sel" ];                 then out=$(gh pr view "$sel"            --json number,state -q .number 2>/dev/null)
    elif [ -n "$r" ];                   then out=$(gh pr view       --repo "$r" --json number,state -q .number 2>/dev/null)
    else                                     out=$(gh pr view                   --json number,state -q .number 2>/dev/null)
    fi
    [ -n "$out" ] && { printf '%s' "$out"; return 0; }
    tries=$((tries + 1)); [ "$tries" -ge 3 ] && return 1
    sleep 2
  done
}

CWD_REPO=""
get_cwd_repo() {
  [ -n "$CWD_REPO" ] && { printf '%s' "$CWD_REPO"; return; }
  CWD_REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
  printf '%s' "$CWD_REPO"
}

# Extract OWNER/NAME (U_REPO) and number (U_NUM) from a PR URL.
parse_url() {
  case "$1" in
    *github.com/*/pull/*)
      local rest="${1#*github.com/}" n
      U_REPO="${rest%%/pull/*}"
      n="${rest#*/pull/}"; n="${n%%/*}"
      case "$n" in ''|*[!0-9]*) return 1 ;; esac
      U_NUM="$n"; return 0 ;;
  esac
  return 1
}

# ----------------------------------------------------------------------------
# main
# ----------------------------------------------------------------------------
main() {
  for c in gh jq; do command -v "$c" >/dev/null 2>&1 || die "$c not found in PATH"; done

  local REPO_FLAG="" FAIL_FAST="${CI_WATCH_FAIL_FAST:-0}"
  local INTERVAL_RAW="${CI_WATCH_INTERVAL:-30s}"
  local TIMEOUT_RAW="${CI_WATCH_TIMEOUT:-30m}"
  local GRACE_RAW="${CI_WATCH_GRACE:-90s}"
  PR_ARGS=()

  while [ $# -gt 0 ]; do
    case "$1" in
      --repo)       REPO_FLAG="${2:-}"; [ -z "$REPO_FLAG" ] && die "--repo needs OWNER/NAME"; shift 2 ;;
      --repo=*)     REPO_FLAG="${1#*=}"; shift ;;
      --interval)   INTERVAL_RAW="${2:-}"; shift 2 ;;
      --interval=*) INTERVAL_RAW="${1#*=}"; shift ;;
      --timeout)    TIMEOUT_RAW="${2:-}"; shift 2 ;;
      --timeout=*)  TIMEOUT_RAW="${1#*=}"; shift ;;
      --grace)      GRACE_RAW="${2:-}"; shift 2 ;;
      --grace=*)    GRACE_RAW="${1#*=}"; shift ;;
      --fail-fast)  FAIL_FAST=1; shift ;;
      -h|--help)    usage; exit 0 ;;
      --)           shift; while [ $# -gt 0 ]; do PR_ARGS+=("$1"); shift; done ;;
      -*)           die "unknown option: $1 (see --help)" ;;
      *)            PR_ARGS+=("$1"); shift ;;
    esac
  done

  local INTERVAL TIMEOUT GRACE
  INTERVAL=$(parse_dur "$INTERVAL_RAW") || die "bad --interval: $INTERVAL_RAW"
  TIMEOUT=$(parse_dur "$TIMEOUT_RAW")   || die "bad --timeout: $TIMEOUT_RAW"
  GRACE=$(parse_dur "$GRACE_RAW")       || die "bad --grace: $GRACE_RAW"
  [ "$INTERVAL" -lt 1 ] && INTERVAL=1
  [ "$TIMEOUT" -lt 1 ] && die "--timeout must be > 0"

  # --- build the watch list (parallel arrays indexed 0..N-1) ----------------
  SELECTORS=(); REPO_OF=(); NUMS=(); RDISP=()
  build_one() { SELECTORS+=("$1"); REPO_OF+=("$2"); NUMS+=("$3"); RDISP+=("$4"); }

  if [ ${#PR_ARGS[@]} -eq 0 ]; then
    local n rd
    n=$(resolve_num "" "$REPO_FLAG") || die "no PR found for the current branch — pass a PR number/URL or check out the PR's branch"
    rd="$REPO_FLAG"; [ -z "$rd" ] && rd=$(get_cwd_repo)
    build_one "$n" "$REPO_FLAG" "$n" "$rd"
  else
    # Don't gate on an upfront existence check: a bad PR surfaces fast as ERROR
    # in the poll loop (fatal fetch), and a transient startup blip there is
    # retried rather than aborting the whole watch.
    local a n rd
    for a in "${PR_ARGS[@]}"; do
      rd="$REPO_FLAG"; [ -z "$rd" ] && rd=$(get_cwd_repo)
      if parse_url "$a"; then
        build_one "$a" "" "$U_NUM" "${U_REPO:-$rd}"      # URL carries its number + repo
      else
        case "$a" in
          *[!0-9]*) n=$(resolve_num "$a" "$REPO_FLAG") || n="$a"  # branch: best-effort number
                    build_one "$a" "$REPO_FLAG" "$n" "$rd" ;;
          *)        build_one "$a" "$REPO_FLAG" "$a" "$rd" ;;     # bare number is its own label
        esac
      fi
    done
  fi

  local N=${#SELECTORS[@]}

  # --- per-PR state ---------------------------------------------------------
  SETTLED=(); SEEN=(); VERDICT=(); ELAPSED=(); OUT_LINES=(); OUT_PASS=(); OUT_TOTAL=(); JSON=(); FAILJOBS=(); STAT=()
  local i=0
  while [ "$i" -lt "$N" ]; do
    SETTLED[$i]=0; SEEN[$i]=0; VERDICT[$i]=""; ELAPSED[$i]=0
    OUT_LINES[$i]=""; OUT_PASS[$i]=0; OUT_TOTAL[$i]=0; JSON[$i]='[]'; FAILJOBS[$i]=""; STAT[$i]="starting"
    i=$((i + 1))
  done

  local plural=""; [ "$N" -gt 1 ] && plural="s"
  log_progress "watching $N PR$plural; interval $(fmt_secs "$INTERVAL"), timeout $(fmt_secs "$TIMEOUT"), grace $(fmt_secs "$GRACE")$([ "$FAIL_FAST" = 1 ] && printf ', fail-fast')"

  # --- poll loop ------------------------------------------------------------
  local START now elapsed alldone budget s fr
  START=$(date +%s)
  while :; do
    now=$(date +%s); elapsed=$((now - START))
    alldone=1
    i=0
    while [ "$i" -lt "$N" ]; do
      if [ "${SETTLED[$i]}" -eq 1 ]; then i=$((i + 1)); continue; fi
      fetch_checks "${SELECTORS[$i]}" "${REPO_OF[$i]}"; fr=$?
      if [ "$fr" -eq 0 ]; then
        process_checks "$FETCH_JSON"
        JSON[$i]="$FETCH_JSON"
        if [ "$PC_TOTAL" -gt 0 ]; then
          SEEN[$i]=1
          if [ "$PC_RUN" -eq 0 ]; then
            finalize_pr "$i" "$elapsed"
          elif [ "$FAIL_FAST" = 1 ] && [ "$PC_FAIL" -gt 0 ]; then
            finalize_pr "$i" "$elapsed"            # bail early; remaining checks stay pending
          else
            STAT[$i]="$((PC_PASS + PC_FAIL))/$PC_TOTAL done, $PC_RUN running"
            alldone=0
          fi
        else
          if [ "${SEEN[$i]}" -eq 1 ]; then
            STAT[$i]="checks vanished, retrying"; alldone=0       # blip — keep waiting
          elif [ "$elapsed" -ge "$GRACE" ]; then
            VERDICT[$i]="NO CHECKS"; OUT_LINES[$i]="  (no checks reported after $(fmt_secs "$GRACE") grace)"$'\n'
            ELAPSED[$i]=$elapsed; SETTLED[$i]=1; STAT[$i]="NO CHECKS"
          else
            STAT[$i]="awaiting checks"; alldone=0                 # within grace window
          fi
        fi
      elif [ "$fr" -eq 2 ]; then                  # permanent error — stop watching this PR
        VERDICT[$i]="ERROR"; OUT_LINES[$i]="  (error: ${LAST_ERR:-could not read checks})"$'\n'
        OUT_PASS[$i]=0; OUT_TOTAL[$i]=0; ELAPSED[$i]=$elapsed; SETTLED[$i]=1; STAT[$i]="ERROR"
        log_progress "#${NUMS[$i]}: fatal — ${LAST_ERR:-error}; giving up on this PR"
      else
        STAT[$i]="gh error, retrying"; alldone=0
        log_progress "#${NUMS[$i]}: transient gh error (${LAST_ERR:-unknown}) — retrying next poll"
      fi
      i=$((i + 1))
    done

    [ "$alldone" -eq 1 ] && break

    now=$(date +%s); elapsed=$((now - START))
    if [ "$elapsed" -ge "$TIMEOUT" ]; then
      i=0
      while [ "$i" -lt "$N" ]; do
        if [ "${SETTLED[$i]}" -eq 0 ]; then
          process_checks "${JSON[$i]}"
          OUT_LINES[$i]="$PC_LINES"; OUT_PASS[$i]=$PC_PASS; OUT_TOTAL[$i]=$PC_TOTAL
          VERDICT[$i]="TIMEOUT"; ELAPSED[$i]=$elapsed; SETTLED[$i]=1
        fi
        i=$((i + 1))
      done
      break
    fi

    log_progress "$(progress_summary "$elapsed" "$N")"

    budget=$((TIMEOUT - elapsed)); s=$INTERVAL
    [ "$s" -gt "$budget" ] && s=$budget; [ "$s" -lt 1 ] && s=1
    sleep "$s"
  done

  # --- details file ---------------------------------------------------------
  local LABEL="multi"; [ "$N" -eq 1 ] && LABEL="${NUMS[0]}"
  local DETAILS; DETAILS=$(mktemp "${TMPDIR:-/tmp}/ci-watch-${LABEL}-XXXXXX")
  write_details "$N" > "$DETAILS" 2>&1

  # --- slim summary to stdout ----------------------------------------------
  local any_fail=0 any_err=0 any_to=0
  i=0
  while [ "$i" -lt "$N" ]; do
    printf 'PR #%s — CI %s (%s/%s, %s)\n' \
      "${NUMS[$i]}" "${VERDICT[$i]}" "${OUT_PASS[$i]}" "${OUT_TOTAL[$i]}" "$(fmt_secs "${ELAPSED[$i]}")"
    printf '%s' "${OUT_LINES[$i]}"
    case "${VERDICT[$i]}" in
      FAIL) any_fail=1 ;;
      ERROR) any_err=1 ;;
      TIMEOUT) any_to=1 ;;
    esac
    i=$((i + 1))
  done
  printf 'Full details: %s\n' "$DETAILS"
  # Worst outcome wins: failure (1) > error (2) > timeout (124) > all-clear (0).
  if   [ "$any_fail" -eq 1 ]; then exit 1
  elif [ "$any_err" -eq 1 ];  then exit 2
  elif [ "$any_to" -eq 1 ];   then exit 124
  else exit 0
  fi
}

# Mark PR $1 terminal using the most recent process_checks globals; $2 = elapsed.
finalize_pr() {
  local i="$1" el="$2"
  OUT_LINES[$i]="$PC_LINES"; OUT_PASS[$i]=$PC_PASS; OUT_TOTAL[$i]=$PC_TOTAL
  FAILJOBS[$i]="$PC_FAILJOBS"; ELAPSED[$i]=$el; SETTLED[$i]=1
  if [ "$PC_FAIL" -gt 0 ]; then VERDICT[$i]="FAIL"; STAT[$i]="FAIL"; else VERDICT[$i]="PASS"; STAT[$i]="PASS"; fi
}

progress_summary() {
  local el="$1" n="$2" i=0 parts=""
  while [ "$i" -lt "$n" ]; do parts="$parts  #${NUMS[$i]}:${STAT[$i]}"; i=$((i + 1)); done
  printf '+%s%s' "$(fmt_secs "$el")" "$parts"
}

# Full JSON for every PR, plus log-failed output for each failing Actions job.
write_details() {
  local n="$1" i=0 jid r logout
  printf 'ci-watch details — %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null || printf 'now')"
  while [ "$i" -lt "$n" ]; do
    printf '\n===== PR #%s (%s) — %s =====\n' "${NUMS[$i]}" "${RDISP[$i]:-?}" "${VERDICT[$i]}"
    printf 'checks (JSON):\n'
    printf '%s\n' "${JSON[$i]}" | jq '.' 2>/dev/null || printf '%s\n' "${JSON[$i]}"
    if [ -n "${FAILJOBS[$i]}" ]; then
      r="${REPO_OF[$i]}"; [ -z "$r" ] && r="${RDISP[$i]}"
      for jid in ${FAILJOBS[$i]}; do
        printf '\n--- failing job %s: gh run view --job %s --log-failed ---\n' "$jid" "$jid"
        # Key the fallback off whether output came back, not gh's exit code —
        # some checks emit logs while still exiting non-zero.
        if [ -n "$r" ]; then logout=$(gh run view --job "$jid" --repo "$r" --log-failed 2>&1)
        else                 logout=$(gh run view --job "$jid"            --log-failed 2>&1); fi
        if [ -n "$logout" ]; then printf '%s\n' "$logout"; else printf '(no failed-log output for job %s)\n' "$jid"; fi
      done
    fi
    i=$((i + 1))
  done
}

# Run main only when executed directly — lets tests source the helpers above.
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  main "$@"
fi
