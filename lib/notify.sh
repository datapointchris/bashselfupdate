#!/usr/bin/env bash
# Telling the user a newer release exists, and nothing else.
#
# This layer never updates. `<tool> update` updates, and `<tool> update` is
# where errors are printed; a failure here is recorded in the state file and
# swallowed. That single rule is what keeps a dev checkout from printing an
# update failure on every invocation.

BASHSELFUPDATE_DEFAULT_INTERVAL=86400

# Whether a check may run at all, ignoring the interval.
#
# Echoes the skip reason and returns non-zero when it may not, so a caller can
# report why a tool has gone quiet. Returns 0 and echoes nothing when it may.
# The reasons are invalid-tool-name, disabled, dev-checkout, not-a-tty and ci.
#
# Note that the terminal check reads *this* call's stdout. Capturing the reason
# with $(...) therefore reports not-a-tty, because a command substitution is a
# pipe -- ask about a tool that has gone quiet from a terminal, or set
# BASHSELFUPDATE_INTERACTIVE to state the answer.
#
# Usage: bashselfupdate_enabled <tool> <dir>
bashselfupdate_enabled() {
  if _bashselfupdate_gate "$1" "$2"; then
    return 0
  fi
  echo "$BASHSELFUPDATE_SKIP_REASON"
  return 1
}

# The gate itself. Sets BASHSELFUPDATE_SKIP_REASON and returns non-zero when a
# check may not run; prints nothing.
#
# Separate from bashselfupdate_enabled because printing and gating cannot share
# one function. notify has to discard the reason, and the only ways to discard a
# function's stdout -- `>/dev/null` or `$(...)` -- both replace stdout, which is
# exactly what the terminal check below reads. A gate called behind such a
# redirect answers not-a-tty every time, and notify would never print. A test
# that sets BASHSELFUPDATE_INTERACTIVE cannot see that, because the variable
# decides before stdout is read.
_bashselfupdate_gate() {
  local tool="$1" directory="$2"
  BASHSELFUPDATE_SKIP_REASON=""

  # First, because the tool name becomes a variable name and a path below. A
  # name of any other shape is the calling tool's mistake, and is refused
  # rather than read.
  if ! _bashselfupdate_is_tool_name "$tool"; then
    BASHSELFUPDATE_SKIP_REASON=invalid-tool-name
    return 1
  fi

  # Presence-only, any value including empty -- the NO_COLOR convention -- so
  # that NO_AUTO_UPDATE=0 cannot mean "on". ${VAR+x} is the only spelling of
  # "set, even to the empty string" in bash. The per-tool variable is read by
  # indirect expansion, so the tool name is never parsed as code.
  local opt_out
  opt_out="$(_bashselfupdate_env_prefix "$tool")_NO_AUTO_UPDATE"
  if [[ -n ${NO_AUTO_UPDATE+x} || -n ${!opt_out+x} ]]; then
    BASHSELFUPDATE_SKIP_REASON=disabled
    return 1
  fi

  # Then the order the siblings share: the opt-out, the dev checkout, the
  # terminal, CI. So a working copy gives that reason wherever it runs.
  #
  # Failing closed: a checkout that cannot be read, or that sits on an untagged
  # commit, is treated as a dev checkout. A false negative here would print a
  # wrong notice on every command in a working copy.
  local current
  current=$(bashselfupdate_current_version "$directory" 2>/dev/null) || {
    BASHSELFUPDATE_SKIP_REASON=dev-checkout
    return 1
  }
  if ! bashselfupdate_is_valid_version "$current"; then
    BASHSELFUPDATE_SKIP_REASON=dev-checkout
    return 1
  fi

  # Both streams, so `tool list > out 2>&1` stays clean. `tool list | jq` is
  # also suppressed, which is the conservative reading and matches gh.
  #
  # BASHSELFUPDATE_INTERACTIVE overrides the detection: set it to 0 from a tool
  # that already knows it is writing somewhere a human will not read -- into a
  # pager, a log, a structured-output mode -- since nothing about the streams
  # themselves reveals that. It is also how the suite tests the rest of this
  # gate without allocating a pty, since neither stream of a test runner or a CI
  # step is a terminal.
  if ! _bashselfupdate_is_interactive; then
    BASHSELFUPDATE_SKIP_REASON=not-a-tty
    return 1
  fi

  if [[ -n ${CI+x} || -n ${BUILD_NUMBER+x} || -n ${RUN_ID+x} || -n ${GITHUB_ACTIONS+x} || -n ${CODESPACES+x} ]]; then
    BASHSELFUPDATE_SKIP_REASON=ci
    return 1
  fi

  return 0
}

# Checks at most once per interval and prints one line when behind.
#
# Never fails: the caller's command must not break because an update notice
# could not be produced. Always returns 0.
#
# The line tells the user to run `<tool> <verb>`. This library cannot see the
# caller's commands, so the caller names its self-update verb, and `update` is
# the default.
#
# Usage: bashselfupdate_notify <tool> <dir> [remote] [verb]
bashselfupdate_notify() {
  local tool="$1" directory="$2" remote="${3:-$BASHSELFUPDATE_DEFAULT_REMOTE}" verb="${4:-update}"

  # _bashselfupdate_gate, not bashselfupdate_enabled: the gate has to be
  # evaluated against this caller's stdout, and any way of discarding the
  # reason bashselfupdate_enabled prints would replace it. See the note there.
  if ! _bashselfupdate_gate "$tool" "$directory"; then
    return 0
  fi

  local interval
  interval=$(_bashselfupdate_interval "$tool")
  bashselfupdate_state_is_due "$tool" "$interval" || return 0

  local current
  current=$(bashselfupdate_current_version "$directory" 2>/dev/null) || return 0

  # Stamped before the network call, not after. gh stamps only on success, so a
  # rate-limited or offline user retries on every single invocation until the
  # window resets. An interval exists to bound the request rate, and only this
  # ordering actually does that.
  #
  # The stamp says the check did not finish. Every outcome below overwrites it,
  # so it survives only a check that was interrupted, and that one never reads
  # as healthy.
  bashselfupdate_state_write "$tool" "$current" "" "the check did not finish"

  local latest status=0
  latest=$(bashselfupdate_latest_tag "$directory" "$remote" 2>/dev/null) || status=$?
  case "$status" in
    0) ;;
    1)
      bashselfupdate_state_write "$tool" "$current" "" "no v* release published on $remote"
      return 0
      ;;
    3)
      bashselfupdate_state_write "$tool" "$current" "" \
        "no answer from $remote within ${BASHSELFUPDATE_REMOTE_READ_SECONDS}s"
      return 0
      ;;
    *)
      bashselfupdate_state_write "$tool" "$current" "" "could not read tags from $remote"
      return 0
      ;;
  esac

  bashselfupdate_state_write "$tool" "$current" "$latest" ""

  if [[ "$(bashselfupdate_compare_versions "$latest" "$current")" == "1" ]]; then
    # The backticked command is built here rather than inlined in the format
    # string: single quotes are correct for a printf format, but shellcheck reads
    # the backticks inside them as an unexpanded command substitution (SC2016).
    local suggestion="\`${tool} ${verb}\`"
    printf '%s %s available (running %s) — run %s\n' "$tool" "$latest" "$current" "$suggestion" >&2
  fi
  return 0
}

_bashselfupdate_is_interactive() {
  case "${BASHSELFUPDATE_INTERACTIVE:-}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  [[ -t 1 && -t 2 ]]
}

# Case conversion via tr rather than the parameter expansion that does it in
# one step: that expansion is bash 4.0+, and macOS ships bash 3.2 and always
# will -- so a stranger on a stock Mac would get "bad substitution" on every
# invocation. The siblings keep a deliberately low floor for the same reason;
# this is bash's version of that. The grep pattern in the "No bash 4+ only
# constructs" step of .github/workflows/cross-platform.yml lists the exact
# forms to avoid.
_bashselfupdate_env_prefix() {
  local tool="$1"
  tool="${tool//-/_}"
  printf '%s' "$tool" | tr '[:lower:]' '[:upper:]'
}

# Seconds between checks. A per-tool variable outranks the every-tool one, and
# both accept 30s, 45m, 12h, 7d or a bare number of seconds.
#
# The per-tool variable is read by indirect expansion, so its value and the
# tool name stay data. A tool name that cannot prefix a variable name has no
# per-tool interval.
_bashselfupdate_interval() {
  local tool="$1"
  local name raw="" parsed

  if _bashselfupdate_is_tool_name "$tool"; then
    name="$(_bashselfupdate_env_prefix "$tool")_AUTO_UPDATE_INTERVAL"
    raw="${!name:-}"
  fi
  [[ -n "$raw" ]] || raw="${AUTO_UPDATE_INTERVAL:-}"
  [[ -n "$raw" ]] || {
    echo "$BASHSELFUPDATE_DEFAULT_INTERVAL"
    return 0
  }

  if parsed=$(_bashselfupdate_parse_interval "$raw"); then
    echo "$parsed"
  else
    echo "$BASHSELFUPDATE_DEFAULT_INTERVAL"
  fi
}

_bashselfupdate_parse_interval() {
  local raw
  raw=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  local number="${raw%[smhd]}"
  local unit="${raw:${#number}}"

  [[ "$number" =~ ^[0-9]+$ ]] || return 1
  # bash reads a leading zero as octal, so 08 is an error and 010 is 8.
  number=$((10#$number))

  case "$unit" in
    s | '') echo "$number" ;;
    m) echo $((number * 60)) ;;
    h) echo $((number * 3600)) ;;
    d) echo $((number * 86400)) ;;
    *) return 1 ;;
  esac
}
