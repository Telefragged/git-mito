#!/usr/bin/env bash
# End-to-end test of contrib/mito-worktree-hook.sh. Runs in a fresh
# directory on btrfs:
#
#   tests/mito-worktree-hook.sh <empty-dir-on-btrfs> [<hook>]
#
# Requires `git-mito` and `jq` on PATH. Used by the NixOS VM test and runnable
# locally.
set -euo pipefail

work=${1:?usage: mito-worktree-hook.sh <empty-dir-on-btrfs> [<hook>]}
hook=$(realpath "${2:-$(dirname "$0")/../contrib/mito-worktree-hook.sh}")
mkdir -p "$work"
work=$(cd "$work" && pwd)
cd "$work"

export GIT_AUTHOR_NAME=mito GIT_AUTHOR_EMAIL=mito@example.com
export GIT_COMMITTER_NAME=mito GIT_COMMITTER_EMAIL=mito@example.com
export GIT_CONFIG_GLOBAL=/dev/null
# The settings of the user and of a surrounding Claude Code session stay out.
export CLAUDE_CONFIG_DIR=$work/config
unset CLAUDE_PROJECT_DIR

step() { printf '\n=== %s\n' "$*"; }
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
assert_eq() { [[ $1 == "$2" ]] || fail "expected '$2', got '$1' ($3)"; }
assert_clean() { assert_eq "$(git -C "$1" status --porcelain)" "" "$1 is clean"; }
is_subvolume() { [[ $(stat -c %i "$1") == 256 ]]; }
has_branch() { git show-ref --verify --quiet "refs/heads/$1"; }

# Run the hook as Claude Code does, with the event's input on stdin. create's
# whole stdout is the path of the worktree.
create() {
  jq -n --arg name "$1" --arg cwd "$PWD" \
    '{hook_event_name: "WorktreeCreate", name: $name, cwd: $cwd}' | "$hook"
}
remove() {
  jq -n --arg path "$1" '{hook_event_name: "WorktreeRemove", worktree_path: $path}' | "$hook"
}
stop() {
  jq -n --arg id "$1" --arg cwd "$2" \
    '{hook_event_name: "SubagentStop", agent_id: $id, cwd: $cwd}' | "$hook"
}
# Runs "$@" while `git mito add` fails for the lack of a base pointer.
without_base_pointer() {
  local status=0
  mv .mito/base .mito/base.aside
  "$@" || status=$?
  mv .mito/base.aside .mito/base
  return "$status"
}

step "set up a repository with a remote"
git init -q -b main upstream
(
  cd upstream
  printf 'target/\n.env\ndeps\n' >.gitignore
  mkdir src docs
  echo one >file
  echo a >src/a
  echo b >docs/b
  git add -A
  git commit -qm one
)
git clone -q upstream repo
cd repo
repo=$work/repo
git commit -q --allow-empty -m local

step "without a base, create runs git worktree add"
a=$(create a)
assert_eq "$a" "$repo/.claude/worktrees/a" "path of a"
is_subvolume "$a" && fail "a is a subvolume"
assert_eq "$(git -C "$a" branch --show-current)" worktree-a "branch of a"
assert_eq "$(git -C "$a" rev-parse HEAD)" "$(git rev-parse origin/main)" "a starts at origin's default branch"
[[ -e .mito ]] && fail "create without a base left mito state behind"

step "create enters an existing worktree with its changes"
echo change >>"$a/file"
assert_eq "$(create a)" "$a" "path of a"
assert_eq "$(git -C "$a" status --porcelain)" " M file" "a keeps its changes"

step "remove deletes a dirty worktree and its branch"
remove "$a"
[[ -e $a ]] && fail "a still exists"
has_branch worktree-a && fail "the branch of a still exists"

step "with a base, create snapshots it"
echo /.mito.toml >>.git/info/exclude
printf '[base]\non-update = "mkdir -p target && echo artifact >target/out"\n' >.mito.toml
git mito update
b=$(create b)
assert_eq "$b" "$repo/.claude/worktrees/b" "path of b"
is_subvolume "$b" || fail "b is not a subvolume"
assert_eq "$(git -C "$b" branch --show-current)" worktree-b "branch of b"
assert_eq "$(git -C "$b" rev-parse HEAD)" "$(git rev-parse origin/main)" "b starts at origin's default branch"
assert_eq "$(cat "$b/target/out")" artifact "the snapshot contains the artifact"
assert_clean "$b"
remove "$b"
[[ -e $b ]] && fail "b still exists"
has_branch worktree-b && fail "the branch of b still exists"

step "create runs git worktree add when git mito add fails"
fallback=$(without_base_pointer create fallback)
is_subvolume "$fallback" && fail "fallback is a subvolume"
assert_eq "$(git -C "$fallback" branch --show-current)" worktree-fallback "branch of fallback"
remove "$fallback"
[[ -e $fallback ]] && fail "fallback still exists"

step "a slash in the name becomes a plus"
nested=$(create feat/x)
assert_eq "$nested" "$repo/.claude/worktrees/feat+x" "path of feat/x"
assert_eq "$(git -C "$nested" branch --show-current)" worktree-feat+x "branch of feat/x"
remove "$nested"
has_branch worktree-feat+x && fail "the branch of feat/x still exists"

step "create copies the ignored files that .worktreeinclude matches"
echo /.worktreeinclude >>.git/info/exclude
printf '.env\ntarget/cache\nnotes\n' >.worktreeinclude
echo secret >.env
mkdir -p target && echo cached >target/cache && echo other >target/other
echo untracked >notes
c=$(create c)
assert_eq "$(cat "$c/.env")" secret "ignored file copied"
assert_eq "$(cat "$c/target/cache")" cached "file in an ignored directory copied"
[[ -e $c/target/other ]] && fail "copied an ignored file that .worktreeinclude does not match"
[[ -e $c/notes ]] && fail "copied a file that git does not ignore"
rm .worktreeinclude notes

step "remove keeps another branch that the worktree has checked out"
git -C "$c" switch -q -c other
git -C "$c" commit -q --allow-empty -m other
remove "$c"
[[ -e $c ]] && fail "c still exists"
has_branch worktree-c && fail "the branch of c still exists"
has_branch other || fail "remove deleted a branch that is not the worktree's own"
git branch -q -D other

step "create fetches origin's default branch when the last fetch is over a day old"
git -C ../upstream commit -q --allow-empty -m two
git fetch -q origin main
git -C ../upstream commit -q --allow-empty -m three
recent=$(create recent)
assert_eq "$(git -C "$recent" rev-parse HEAD)" "$(git -C ../upstream rev-parse main~1)" "no fetch after a recent one"
touch -d '2 days ago' .git/FETCH_HEAD
stale=$(create stale)
assert_eq "$(git -C "$stale" rev-parse HEAD)" "$(git -C ../upstream rev-parse main)" "fetch after an old one"
is_subvolume "$stale" || fail "a worktree at a commit other than the base's is not a subvolume"
assert_clean "$stale"

step "create moves an existing worktree without changes or commits to origin's default branch"
assert_eq "$(create recent)" "$recent" "path of recent"
assert_eq "$(git -C "$recent" rev-parse HEAD)" "$(git rev-parse origin/main)" "recent moved"
assert_clean "$recent"
git -C "$recent" commit -q --allow-empty -m own
own=$(git -C "$recent" rev-parse HEAD)
git -C ../upstream commit -q --allow-empty -m four
git fetch -q origin main
create recent >/dev/null
assert_eq "$(git -C "$recent" rev-parse HEAD)" "$own" "a worktree with a commit of its own stays"
remove "$recent"

step "remove of a worktree whose directory is gone deletes its branch"
rm -rf "$stale"
remove "$stale"
has_branch worktree-stale && fail "the branch of stale still exists"

step "the name pr-<number> starts at the head of that pull request"
request=$(git -C ../upstream commit-tree -p main -m request 'main^{tree}')
git -C ../upstream update-ref refs/pull/7/head "$request"
pr=$(create pr-7)
assert_eq "$(git -C "$pr" rev-parse HEAD)" "$request" "pr-7 starts at the head of pull request 7"
assert_clean "$pr"
remove "$pr"
create pr-8 && fail "create of a pull request that origin does not have succeeded"
[[ -e .claude/worktrees/pr-8 ]] && fail "the failed create left a worktree behind"

step "create follows the worktree settings"
mkdir deps && echo lib >deps/lib
cat >.claude/settings.json <<'JSON'
{"worktree": {"baseRef": "head", "symlinkDirectories": ["deps"], "sparsePaths": ["src"]}}
JSON
configured=$(create configured)
is_subvolume "$configured" || fail "configured is not a subvolume"
assert_eq "$(git -C "$configured" rev-parse HEAD)" "$(git rev-parse HEAD)" "baseRef head starts at HEAD"
[[ -L $configured/deps ]] || fail "deps is not a symlink"
assert_eq "$(cat "$configured/deps/lib")" lib "deps leads to the main worktree"
[[ -e $configured/src/a && -e $configured/file ]] || fail "the sparse checkout lacks src or the root files"
[[ -e $configured/docs ]] && fail "the sparse checkout contains docs"
assert_clean "$configured"
remove "$configured"
plain=$(without_base_pointer create plain)
is_subvolume "$plain" && fail "plain is a subvolume"
[[ -e $plain/src/a && -e $plain/file ]] || fail "the sparse checkout lacks src or the root files"
[[ -e $plain/docs ]] && fail "the sparse checkout contains docs"
assert_clean "$plain"
remove "$plain"
rm .claude/settings.json

step "a subagent's worktree without changes or commits is removed when the subagent stops"
agent=$(create agent-abc)
is_subvolume "$agent" || fail "agent-abc is not a subvolume"
[[ -e $agent/docs/b ]] || fail "a worktree after a sparse one is not whole"
stop abc "$agent"
[[ -e $agent ]] && fail "agent-abc still exists"
has_branch worktree-agent-abc && fail "the branch of agent-abc still exists"

step "a subagent's worktree with changes or commits stays"
committed=$(create agent-committed)
git -C "$committed" commit -q --allow-empty -m work
stop committed "$committed"
[[ -e $committed ]] || fail "the stop removed a worktree with a commit"
has_branch worktree-agent-committed || fail "the stop deleted a branch with a commit"
changed=$(create agent-changed)
touch "$changed/new"
stop changed "$changed/src"
[[ -e $changed/new ]] || fail "the stop removed a worktree with an untracked file"
remove "$committed"
remove "$changed"

step "the stop of a subagent without a worktree does nothing"
stop none "$repo"
stop none /
assert_eq "$(git worktree list | wc -l)" 2 "the main worktree and the base"

step "remove refuses a path outside .claude/worktrees"
git worktree add -q -b elsewhere ../elsewhere
remove "$work/elsewhere" && fail "removed a worktree outside .claude/worktrees"
[[ -e ../elsewhere ]] || fail "the worktree outside .claude/worktrees is gone"
remove "$repo" && fail "removed the main worktree"
[[ -e $repo/file ]] || fail "the main worktree is gone"
git worktree remove ../elsewhere
git branch -q -D elsewhere

step "a failure exits with 1"
status=0
jq -n '{hook_event_name: "Stop"}' | "$hook" || status=$?
assert_eq "$status" 1 "exit status for an event of another hook"

step "worktree bookkeeping is consistent"
git worktree prune --dry-run -v 2>&1 | grep -q . && fail "stale worktree registrations"
assert_eq "$(git branch --list 'worktree-*')" "" "no worktree branches left"

step "without a remote, create starts at HEAD of the current worktree"
cd "$work"
git init -q -b main solo
cd solo
git commit -q --allow-empty -m one
first=$(create first)
assert_eq "$first" "$work/solo/.claude/worktrees/first" "path of first"
assert_eq "$(git -C "$first" rev-parse HEAD)" "$(git rev-parse main)" "first starts at HEAD"
git -C "$first" commit -q --allow-empty -m two
second=$(cd "$first" && create second)
assert_eq "$second" "$work/solo/.claude/worktrees/second" "path of second"
assert_eq "$(git -C "$second" rev-parse HEAD)" "$(git -C "$first" rev-parse HEAD)" "second starts at HEAD of first"
remove "$second"
remove "$first"
has_branch worktree-first && fail "the branch of first still exists"
[[ -e .mito ]] && fail "the hook left mito state behind in a repository without a base"

echo
echo "hook test passed"
