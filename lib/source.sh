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

# Runs git in a checkout. Every git call in lib/ goes through here.
#
# Usage: _bashselfupdate_git <directory> <git arguments...>
#
# Returns git's own status, and each caller decides what a failure means for
# its own question. stderr is discarded because no caller prints git's errors:
# the notify path stays silent, and `update` reports a failure by its status.
# This is the one place a timeout or an environment change for git attaches.
_bashselfupdate_git() {
  local directory="$1"
  shift
  git -C "$directory" "$@" 2>/dev/null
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
bashselfupdate_current_version() {
  local directory="$1"
  _bashselfupdate_highest < <(_bashselfupdate_git "$directory" tag --points-at HEAD)
}

# Echoes a human-readable description of a checkout, tagged or not.
#
# For reporting only -- `v1.2.3-4-gabc1234` on an untagged commit. Never feed
# this to the gate; see bashselfupdate_current_version for why.
bashselfupdate_describe() {
  local directory="$1"
  _bashselfupdate_git "$directory" describe --tags --always
}

# Echoes every v* tag the remote publishes, one per line.
#
# Returns git's non-zero status when the remote cannot be read, and 0 with no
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
bashselfupdate_remote_tags() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local listing
  listing=$(_bashselfupdate_git "$directory" ls-remote --tags --refs "$remote" 'v*') || return
  [[ -n "$listing" ]] || return 0
  printf '%s\n' "$listing" | awk '{print $2}' | sed 's|^refs/tags/||'
}

# Echoes the newest tag the remote publishes.
#
# Returns 1 when the remote publishes no release, and 2 when the remote could
# not be read. An installer or a notice can then name the cause.
#
# Pre-releases are skipped unless BASHSELFUPDATE_ALLOW_PRERELEASE is set. This
# matches the siblings, where the same default is spelled `AllowPrerelease` and
# `allow_prerelease` -- and GitHub's own /releases/latest, which excludes them.
# Precedence alone would happily offer v2.0.0-rc.1 to someone on v1.1.0.
bashselfupdate_latest_tag() {
  local directory="$1"
  local remote="${2:-$BASHSELFUPDATE_DEFAULT_REMOTE}"

  local skip_prereleases=skip-prereleases
  [[ -z ${BASHSELFUPDATE_ALLOW_PRERELEASE+x} ]] || skip_prereleases=""

  local tags
  tags=$(bashselfupdate_remote_tags "$directory" "$remote") || return 2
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
