#!/usr/bin/env bash
# Checking for and applying updates.
#
# A bash tool's install is a git checkout, so updating it is moving that
# checkout to the newest published tag. There is no download, no archive and no
# checksum: git's transport already authenticates and verifies what it fetches.

BASHSELFUPDATE_RELEASE_BRANCH="release"

# How long a fetch may run, in seconds. A fetch moves objects, so it gets the
# sixty seconds goselfupdate's HTTP client gives a download.
BASHSELFUPDATE_FETCH_SECONDS=60

# Echoes "<current> <latest>" when a newer tag exists, nothing when current.
# Returns non-zero when the checkout or the remote cannot be read.
#
# Usage: bashselfupdate_check <dir> [remote]
bashselfupdate_check() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local current latest
  current=$(bashselfupdate_current_version "$directory") || return 1
  bashselfupdate_is_valid_version "$current" || return 1

  latest=$(bashselfupdate_latest_tag "$directory" "$remote") || return 1

  if [[ "$(bashselfupdate_compare_versions "$latest" "$current")" == "1" ]]; then
    echo "$current $latest"
  fi
  return 0
}

# Moves a checkout to the newest published tag.
#
# Echoes "<from> <to>" when it moved, nothing when already current.
#
# Returns a status for each cause of failure, so a caller can name it:
#   1  the remote publishes no release
#   2  the remote could not be read
#   3  the remote gave no answer within the deadline
#   4  HEAD sits on no release tag, so the checkout is a working copy
#   5  git refused the checkout, because it would overwrite uncommitted edits
# 1 to 3 are the statuses bashselfupdate_latest_tag returns.
#
# Moves with fetch and `checkout -B`, never `git pull`, so it works on a branch
# and on a detached HEAD alike. `-B release` keeps HEAD attached to a branch,
# where a plain `git checkout <tag>` would detach it. Neither state has an
# upstream, so `git pull` fails on both: "You are not currently on a branch"
# when detached, "There is no tracking information for the current branch" on
# `release`. That is why an installer calls bashselfupdate_checkout_latest
# rather than pulling.
#
# Usage: bashselfupdate_update <dir> [remote]
bashselfupdate_update() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local before
  before=$(bashselfupdate_current_version "$directory") || return 4

  local latest
  latest=$(_bashselfupdate_fetch_latest "$directory" "$remote") || return

  if [[ "$before" == "$latest" ]]; then
    return 0
  fi
  if bashselfupdate_is_valid_version "$before" \
    && [[ "$(bashselfupdate_compare_versions "$latest" "$before")" != "1" ]]; then
    return 0
  fi

  _bashselfupdate_checkout_release "$directory" "$latest" || return

  echo "$before $latest"
}

# Moves a checkout to the newest published tag from any starting commit.
#
# Echoes the tag. Unlike bashselfupdate_update this does not ask what HEAD sits
# on: the checkout may be on a branch, on an older tag, or on an untagged commit.
# It fails with bashselfupdate_update's statuses 1, 2, 3 and 5.
#
# This is the installer's operation, not the user's. `bashselfupdate_update`
# refuses a checkout that is not sitting exactly on a tag, which is right for
# `<tool> update` -- a working copy with commits past a release must not
# silently self-update. An installer needs the opposite: a fresh `git clone`
# lands on the default branch, and putting it on the latest release is the
# entire job.
#
# It exists here because every consumer's install.sh otherwise reimplements the
# checkout-onto-a-branch line, which is the one line this library exists to own.
#
# Usage: bashselfupdate_checkout_latest <dir> [remote]
bashselfupdate_checkout_latest() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local latest
  latest=$(_bashselfupdate_fetch_latest "$directory" "$remote") || return

  _bashselfupdate_checkout_release "$directory" "$latest" || return

  echo "$latest"
}

# Fetches the remote's tags and echoes the newest release among them.
#
# The fetch comes first so that the checkout holds the tag it is about to be
# moved to. A failed fetch returns 3 when it ran out of time and 2 otherwise.
# The tag read returns bashselfupdate_latest_tag's own status.
_bashselfupdate_fetch_latest() {
  local directory="$1" remote="$2"

  local status=0
  _bashselfupdate_git --within "$BASHSELFUPDATE_FETCH_SECONDS" "$directory" \
    fetch --tags --force --quiet "$remote" || status=$?
  case "$status" in
    0) ;;
    124) return 3 ;;
    *) return 2 ;;
  esac
  bashselfupdate_latest_tag "$directory" "$remote"
}

# Stands a checkout on a tag, on the release branch.
#
# `checkout -B` keeps HEAD attached to a branch; bashselfupdate_update says why
# that matters. It runs without --force, so git refuses, and this returns 5,
# when the tag would overwrite uncommitted edits.
_bashselfupdate_checkout_release() {
  local directory="$1" tag="$2"
  _bashselfupdate_git "$directory" checkout -B "$BASHSELFUPDATE_RELEASE_BRANCH" "$tag" --quiet || return 5
}

# Commit subjects between two tags, one per line, newest first.
#
# Read from the local checkout, which already has both tags after the fetch
# `bashselfupdate_update` performs. Silent on failure: a missing changelog must
# never fail an update that already succeeded.
#
# Usage: bashselfupdate_changelog <dir> <from> <to>
bashselfupdate_changelog() {
  local directory="$1" from="$2" to="$3"

  [[ -n "$from" && -n "$to" && "$from" != "$to" ]] || return 0
  bashselfupdate_is_valid_version "$from" || return 0

  _bashselfupdate_git "$directory" log --format='%s' "${from}..${to}" || true
}
