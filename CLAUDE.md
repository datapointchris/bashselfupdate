# bashselfupdate — Claude Code instructions

A public bash library, not a CLI. Nothing here is executed directly except
`install.sh`; the rest is sourced by the bash tools listed under Consumers.

Unlike most repos here, this one is written to be used by strangers. Treat the
function names, the README and the header comments as the product — a change
that is merely convenient for its consumers is not automatically right.

It is the bash sibling of goselfupdate and pyselfupdate. The three
deliberately share conventions and version precedence. All three have a notify
layer — goselfupdate's is `autoupdate/autoupdate.go`. The state-file schema and
the environment-variable contract are shared across all three, so a rename in
one breaks the other two. They do **not** share an API, because "update" means
three different operations.

## Layout

| Path | Holds |
| --- | --- |
| `load.bash` | The entry point. Sources everything else |
| `lib/version.sh` | Semantic version comparison, replacing `sort -V` |
| `lib/source.sh` | `_bashselfupdate_git`, the one door to git, and reading tags from a remote |
| `lib/update.sh` | `check`, `update`, `changelog` |
| `lib/state.sh` | The shared `autoupdate-<machine>.json` schema, and the machine derivation that names it |
| `lib/notify.sh` | The gate, the interval, the notice |
| `install.sh` | Clone-and-pin. The only file run directly; every other script is sourced |

## Constraints that must not regress

The shell rules this library obeys:

- **No `set -euo pipefail` in a sourced file.** It would change the error
  handling of the program that sourced it.
- **Bash 3.2, never a bash 4 construct.** macOS ships 3.2, so a bash 4
  expansion is a "bad substitution" on every invocation on a stock Mac. The
  `No bash 4+ only constructs` step in `.github/workflows/cross-platform.yml`
  greps for the forbidden forms, and its pattern is the list of them.

The self-update rules it obeys, shared with both siblings:

- **The notify path's failure handling is pinned in `tests/notify.bats`**, by
  "records the failure and stays silent when the remote is unreachable" and "a
  failed check still consumes its interval". The comments in `lib/notify.sh`
  say why it is built that way.
- **The state schema is shared byte-for-byte across all three siblings**, so
  one reader can glob every tool's state with no per-tool knowledge.
- **Version comparison stays byte-compatible with the siblings**, so the three
  never disagree about which release is newer.

What is specific to this repo:

- **`install.sh` is executed, not sourced**, so it *does* set `-euo pipefail`;
  everything under `lib/` is sourced and must not.
- **The only hard dependencies are `git` and `jq`.** Both are already required
  by every consumer. No `curl`, no GitHub API, no token — which is also what
  keeps this a zero-third-party-dependency library.
- **Nothing here pulls.** `update`, `checkout_latest` and `install.sh` move a
  checkout with `fetch` and then `checkout -B release <tag>`. The
  `bashselfupdate_update` docstring in `lib/update.sh` says why a pull fails.
  `tests/update.bats` pins that HEAD stays on `release`, once for `update` and
  once for `checkout_latest`.
- **The machine in the state filename is derived identically in all three
  siblings** — bare hostname, domain dropped, lowercased, `unknown` when it
  cannot be read. A library deriving it differently puts one box's state under
  two names, and neither box then sees the other's. `tests/state.bats` asserts
  the same cases goselfupdate and pyselfupdate assert.
- `tests/version.bats` is where the shared ordering matrix is asserted for the
  bash implementation.

## Every external effect has one door

Anything that leaves the process goes through one named function, and every
caller uses it. A timeout, an environment change or a test stub then attaches
to that function once.

- **git** runs only through `_bashselfupdate_git` in `lib/source.sh`. It takes
  the checkout and git's arguments, discards stderr and returns git's status.
  Each caller decides what a failure means for its own question.
- **The network** is reached only by the two remote operations, both through
  that function: `ls-remote` in `bashselfupdate_remote_tags`, and `fetch` in
  `_bashselfupdate_fetch_latest`, which `update` and `checkout_latest` share. Notify reaches it only through
  `bashselfupdate_latest_tag`. Each runs through `_bashselfupdate_git --within`
  under a deadline: `BASHSELFUPDATE_REMOTE_READ_SECONDS` for ls-remote and
  `BASHSELFUPDATE_FETCH_SECONDS` for fetch. A git call that reaches the network
  takes `--within`.
- **The one file this library writes** is the state file, written only by
  `bashselfupdate_state_write` and read only by `bashselfupdate_state_read`.
- **`install.sh` is the one exception.** It calls git itself, because it
  sources the installed version it is replacing, and a version older than the
  door has no door to call.

## Where the three version traps are handled

Three ways a version check goes wrong without failing, and what this library
does about each:

- **`bashselfupdate_current_version` asks git, never a version string** — a
  `git describe` suffix is valid semver, so no string test can answer "am I on
  a release". Same move pyselfupdate makes by reading uv's receipt.
- **It uses `git tag --points-at HEAD`, not `describe --exact-match`**, and
  takes the highest by this library's own comparator. One commit can carry
  several tags, and `describe` returns an arbitrary one. Only a commit carrying
  two tags shows the difference, so `tests/update.bats` builds one.
- **`lib/version.sh` replaces `sort -V`**, and its header says why.

## Testing

bats, with `bats-support` and `bats-assert` loaded from `~/.local/lib/`.
Nothing is stubbed: git *is* the mechanism, so tests run against real local
repositories cloned over the filesystem, which exercises the same `ls-remote`,
`fetch` and `checkout` paths a real remote would.

**`make_repo` and `make_checkout` clear the inherited git environment.** `-C`
changes directory but does not override `GIT_INDEX_FILE`, and pre-commit
exports one — so `git add` in a throwaway repository builds a tree from *that*
index and dies on blobs it has never seen. The symptom is a corrupt-object
error naming an unrelated file, and it appears only under the commit hook.

**Terminal detection is overridden, never faked.** Neither stream of a test
runner or a CI step is a terminal. util-linux `script` can allocate a pty there,
with no controlling terminal, but the suite does not depend on it.
`BASHSELFUPDATE_INTERACTIVE` is the seam, and it mirrors pyselfupdate's
`notify(interactive=...)` — a real affordance for a tool piping into a pager,
not a test-only backdoor.

**Every skip test also asserts the state file was not written.** That absence is
the only observable proof the remote was never consulted.

## Releasing

Push a conventional commit to main; `go-semantic-release` tags it and writes the
GitHub release body from the commit subjects. Nothing commits a changelog file
back. No binaries are built — a bash library ships as a git tag, and the
tag is what `install.sh` and `bashselfupdate_latest_tag` resolve.

A tag can be moved, unlike a Go module version or a PyPI release, so this is the
one sibling where a bad release is recoverable. Do not rely on that.

## Consumers

`font`, `theme` and `zmk`. Each one's `install.sh` calls `install_bashselfupdate`
and then `bashselfupdate_checkout_latest`. Each one's `bin/` entry point sources
`load.bash` and calls `bashselfupdate_notify`, `_update`, `_current_version`
and `_describe`. Only `font` and `theme` also call `_changelog`. None keeps a
copy of the update logic.

This list is a copy, and the consumers' code is its source. Rebuild it before
relying on it: run `rg -l 'bashselfupdate_' --glob 'install.sh'` over the
checkouts of the bash tools that might use this library.

A consumer's installer moves its checkout with `checkout_latest`, never
`git pull`.
