#!/usr/bin/env bash
# Where releases come from.
#
# Tags are read with `git ls-remote`, not the GitHub API. That is the one place
# the bash implementation is genuinely simpler than its siblings rather than
# merely different: no token, no rate limit, no JSON, and it works against any
# git remote rather than only GitHub. goselfupdate needs the API because it has
# to find a release *asset*, the binary. A bash tool's release is the tag itself.

# The remote every function reads releases from unless its caller names
# another. It is the name `git clone` gives the repository it cloned from.
BASHSELFUPDATE_DEFAULT_REMOTE="origin"

# How long reading the remote's tags may run, in seconds. It is one small round
# trip, and the notify path runs it in front of the command the user typed. So
# it gets the five seconds goselfupdate gives its whole check.
# BASHSELFUPDATE_FETCH_SECONDS in lib/update.sh bounds the other network call.
BASHSELFUPDATE_REMOTE_READ_SECONDS=5

# Runs git in a checkout. Every git call in lib/ goes through here.
#
# Usage: _bashselfupdate_git <directory> <git arguments...>
#        _bashselfupdate_git --within <seconds> <directory> <git arguments...>
#
# Returns git's own status, and each caller decides what a failure means for
# its own question. stderr is discarded because no caller prints git's errors:
# the notify path stays silent, and `update` reports a failure by its status.
# This is the one place a timeout or an environment change for git attaches.
#
# GIT_TERMINAL_PROMPT=0 makes git fail rather than ask for a username or a
# password. A prompt would stall the notify path at the user's terminal.
#
# --within stops git once it has run for that many seconds, and then returns
# 124. A remote that accepts a connection and never answers would otherwise
# hold the caller until the operating system gives up on it. macOS ships no
# timeout(1), so a watchdog subshell sends TERM to git's children, such as its
# ssh, and then to git. git leaves its ssh running when it is ended, so the
# children go first. pkill finds them on both macOS and Linux. Where pkill is
# missing, git still ends, and its transport runs on to its own timeout
# without holding the caller. The watchdog's streams go to
# /dev/null, so a command substitution around this function never waits on
# the watchdog's sleep.
_bashselfupdate_git() {
  local seconds=""
  if [[ "$1" == --within ]]; then
    seconds="$2"
    shift 2
  fi
  local directory="$1"
  shift

  if [[ -z "$seconds" ]]; then
    GIT_TERMINAL_PROMPT=0 git -C "$directory" "$@" 2>/dev/null
    return
  fi

  # A simple command run with & is exec'd in the forked child, so $! is git.
  GIT_TERMINAL_PROMPT=0 git -C "$directory" "$@" 2>/dev/null &
  local git_pid=$!
  # The watchdog exits 124 once it has stopped git, and 0 when it is ended
  # first. Stopping git before its children are ended keeps git from opening a
  # new connection in between.
  (
    trap 'kill "$sleep_pid" 2>/dev/null; exit 0' TERM
    sleep "$seconds" &
    sleep_pid=$!
    wait "$sleep_pid"
    trap '' TERM
    kill -STOP "$git_pid"
    pkill -TERM -P "$git_pid"
    kill -TERM "$git_pid"
    kill -CONT "$git_pid"
    exit 124
  ) >/dev/null 2>&1 &
  local watchdog_pid=$!

  local status=0
  wait "$git_pid" 2>/dev/null || status=$?

  local watchdog_status=0
  kill -TERM "$watchdog_pid" 2>/dev/null
  wait "$watchdog_pid" 2>/dev/null || watchdog_status=$?

  # git's own status cannot say it was stopped. Once its ssh is ended, git exits
  # 128 as for any broken connection, before its own TERM lands.
  if ((watchdog_status == 124 && status != 0)); then
    return 124
  fi
  return "$status"
}

# Echoes the tag a checkout is sitting exactly on, or returns non-zero.
#
# `git tag --points-at HEAD`, never a `git describe` string, and this is the
# whole dev-checkout gate. It is tempting to describe the checkout and reject
# the result by its shape, but `git describe` on an untagged commit produces
# `v1.2.3-4-gabc1234`, which is a *perfectly valid* semantic version:
# `4-gabc1234` is a legal pre-release identifier, so it parses and sorts below
# v1.2.3. A version string cannot answer "am I on a release".
#
# git can. `--points-at HEAD` lists only tags on the current commit and lists
# nothing at all otherwise, which is the question actually being asked. This
# mirrors pyselfupdate reading uv's receipt rather than inspecting a version:
# ask the tool that recorded the fact.
#
# `--points-at`, not `describe --exact-match`, because one commit can carry
# several tags and describe returns an arbitrary one of them. On a commit
# tagged both v0.1.0 and v0.2.0, a checkout installed at v0.2.0 that reports
# v0.1.0 is told on every run that v0.2.0 is available. Taking the highest by
# this library's own comparator is the only answer that matches what was
# installed.
#
# Usage: bashselfupdate_current_version <dir>
bashselfupdate_current_version() {
  local directory="$1"
  _bashselfupdate_highest < <(_bashselfupdate_git "$directory" tag --points-at HEAD)
}

# Echoes a human-readable description of a checkout, tagged or not.
#
# For reporting only -- `v1.2.3-4-gabc1234` on an untagged commit. Never feed
# this to the gate; see bashselfupdate_current_version for why.
#
# Usage: bashselfupdate_describe <dir>
bashselfupdate_describe() {
  local directory="$1"
  _bashselfupdate_git "$directory" describe --tags --always
}

# Echoes every v* tag the remote publishes, one per line.
#
# Returns git's non-zero status when the remote cannot be read, 124 when it
# gave no answer within BASHSELFUPDATE_REMOTE_READ_SECONDS, and 0 with no
# output when it publishes no v* tag. ls-remote's output is captured before it
# is parsed, because a pipeline returns its last command's status. A failed
# read piped straight into the parser would return 0 and read as a remote with
# no releases.
#
# The 'v*' pattern only narrows what the remote sends. _bashselfupdate_highest
# still checks each tag against _bashselfupdate_is_release_tag.
#
# --refs strips the ^{} peeled entries an annotated tag adds, which would
# otherwise appear as a second, identically named candidate.
#
# Usage: bashselfupdate_remote_tags <dir> [remote]
bashselfupdate_remote_tags() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local listing
  listing=$(_bashselfupdate_git --within "$BASHSELFUPDATE_REMOTE_READ_SECONDS" "$directory" \
    ls-remote --tags --refs "$remote" 'v*') || return
  [[ -n "$listing" ]] || return 0
  printf '%s\n' "$listing" | awk '{print $2}' | sed 's|^refs/tags/||'
}

# Echoes the newest tag the remote publishes.
#
# Returns 1 when the remote publishes no release, 2 when the remote could not
# be read, and 3 when it gave no answer within
# BASHSELFUPDATE_REMOTE_READ_SECONDS. An installer or a notice can then name
# the cause.
#
# Pre-releases are skipped unless BASHSELFUPDATE_ALLOW_PRERELEASE is set. This
# matches the siblings, where the same default is spelled `AllowPrerelease` and
# `allow_prerelease` -- and GitHub's own /releases/latest, which excludes them.
# Precedence alone would happily offer v2.0.0-rc.1 to someone on v1.1.0.
#
# Usage: bashselfupdate_latest_tag <dir> [remote]
bashselfupdate_latest_tag() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local skip_prereleases=skip-prereleases
  [[ -z ${BASHSELFUPDATE_ALLOW_PRERELEASE+x} ]] || skip_prereleases=""

  local tags status=0
  tags=$(bashselfupdate_remote_tags "$directory" "$remote") || status=$?
  case "$status" in
    0) ;;
    124) return 3 ;;
    *) return 2 ;;
  esac
  _bashselfupdate_highest "$skip_prereleases" <<<"$tags"
}

# Whether a tag names a release: a leading v, then a valid version.
#
# The one definition of a release tag. bashselfupdate_is_valid_version also
# accepts a bare 1.2.3, because version comparison is shared with the siblings,
# but a release is always published as a v* tag.
_bashselfupdate_is_release_tag() {
  [[ "$1" == v* ]] && bashselfupdate_is_valid_version "$1"
}

# Reads tags on stdin, one per line, and echoes the highest release tag among
# them. Returns non-zero when none is a release tag.
#
# Usage: _bashselfupdate_highest [skip-prereleases]
#
# Any non-empty argument also drops pre-releases. Both the current version and
# the newest release are chosen here, so the two answers come from one rule.
#
# Ranked with this library's own comparator, never `sort -V` or git's
# `--sort=-v:refname`; the header of lib/version.sh says why. Picking the
# maximum by comparison is O(n) and keeps all three libraries agreeing on what
# "newest" means.
_bashselfupdate_highest() {
  local skip_prereleases="${1:-}"

  local best="" tag
  while IFS= read -r tag; do
    [[ -n "$tag" ]] || continue
    _bashselfupdate_is_release_tag "$tag" || continue
    if [[ -n "$skip_prereleases" ]] && bashselfupdate_is_prerelease "$tag"; then
      continue
    fi
    if [[ -z "$best" ]] || [[ "$(bashselfupdate_compare_versions "$tag" "$best")" == "1" ]]; then
      best="$tag"
    fi
  done

  [[ -n "$best" ]] || return 1
  echo "$best"
}
