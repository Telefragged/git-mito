#!/usr/bin/env bash
# Claude Code hook for the WorktreeCreate, WorktreeRemove and SubagentStop
# events.
#
# WorktreeCreate creates worktrees where Claude Code creates them without a
# hook: in <main worktree>/.claude/worktrees/<name>, on the branch
# worktree-<name>, starting at origin's default branch. In a repository with
# a mito base the worktree is a snapshot made by `git mito add`; elsewhere it
# is a `git worktree add` checkout. WorktreeRemove removes a worktree and
# deletes its branch. Claude Code runs no WorktreeRemove for the worktrees of
# subagents, so SubagentStop removes the one of a subagent that left no
# changes and no commits in it.
#
# Requires jq. README.md has the settings that run it.
set -euo pipefail

# Exit status 2 blocks a SubagentStop, so every failure exits with 1.
trap '[[ $? == 0 ]] || exit 1' EXIT

worktrees=.claude/worktrees

die() {
  echo "mito-worktree-hook: $*" >&2
  exit 1
}

command -v jq >/dev/null || die "jq is not on PATH"
input=$(cat)

# Prints the string field $1 of the hook input.
field() {
  jq -er --arg field "$1" '.[$field] | strings | select(. != "")' <<<"$input"
}

# Prints the main worktree of the repository in the current directory.
main_worktree() {
  local worktree attribute
  { IFS= read -r -d '' worktree && IFS= read -r -d '' attribute; } \
    < <(git worktree list --porcelain -z) || return 1
  [[ $worktree == "worktree "* && $attribute != bare ]] || return 1
  printf '%s\n' "${worktree#worktree }"
}

# Prints the values of the worktree.$1 setting, one per line and the one of
# the highest precedence last. The settings files are those of the user, of
# main worktree $2, of the directory that Claude Code started in, and of the
# machine. Settings from the command line are not available to hooks.
setting() {
  local file files=()
  for file in "${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/settings.json" \
    "$2/.claude/settings.json" "$2/.claude/settings.local.json" \
    "${CLAUDE_PROJECT_DIR:-$2}/.claude/settings.json" \
    "${CLAUDE_PROJECT_DIR:-$2}/.claude/settings.local.json" \
    /etc/claude-code/managed-settings.json \
    "/Library/Application Support/ClaudeCode/managed-settings.json"; do
    [[ ! -f $file ]] || files+=("$file")
  done
  ((${#files[@]})) || return 0
  jq -r --arg key "$1" \
    '.worktree[$key]? // empty | if type == "array" then .[] else . end | strings' \
    "${files[@]}" || true
}

# Runs the git fetch "$@" so that it cannot prompt.
without_prompt() {
  local ssh
  ssh=${GIT_SSH_COMMAND:-$(git config core.sshCommand || echo ssh)}
  GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="$ssh -o BatchMode=yes" "$@" >&2
}

# Prints origin's default branch as a commit-ish, and fails in a repository
# without one. Fetches the branch first when the last fetch in this worktree
# is over a day old; that fetch ends after five seconds.
default_branch() {
  local head
  head=$(git symbolic-ref -q refs/remotes/origin/HEAD) || return 1
  if [[ -z $(find "$(git rev-parse --git-path FETCH_HEAD)" -mmin -1440 2>/dev/null) ]]; then
    without_prompt timeout 5 git fetch --quiet origin "${head#refs/remotes/origin/}" || true
  fi
  git rev-parse -q --verify "$head^{commit}" >/dev/null || return 1
  printf '%s\n' "${head#refs/remotes/}"
}

# Prints the head commit of pull request or merge request $1 of origin.
request_head() {
  local ref
  for ref in "refs/pull/$1/head" "refs/merge-requests/$1/head"; do
    if without_prompt git fetch --quiet origin "$ref"; then
      git rev-parse FETCH_HEAD
      return
    fi
  done
  return 1
}

# Succeeds when git-mito is installed and the repository has a base. The
# mito/base branch exists for as long as the base does.
has_mito_base() {
  command -v git-mito >/dev/null &&
    git rev-parse -q --verify refs/heads/mito/base >/dev/null
}

# Succeeds when worktree $1 has branch $2 checked out and contains no changed
# or untracked files.
is_untouched() {
  [[ $(git -C "$1" symbolic-ref -q --short HEAD) == "$2" &&
    -z $(git -C "$1" status --porcelain) ]]
}

# Copies into worktree $2 the files of main worktree $1 that both
# .worktreeinclude and git's ignore rules match.
copy_included() {
  local root=$1 path=$2 file
  [[ -f $root/.worktreeinclude ]] || return 0
  while IFS= read -r -d '' file; do
    mkdir -p "$(dirname "$path/$file")"
    cp -pP "$root/$file" "$path/$file"
  done < <(
    git -C "$root" ls-files -z --others --ignored --exclude-from=.worktreeinclude |
      git -C "$root" check-ignore -z --stdin || true
  )
}

# Links into worktree $2 the directories of main worktree $1 that the
# worktree.symlinkDirectories setting lists.
link_directories() {
  local root=$1 path=$2 dir
  while IFS= read -r dir; do
    dir=${dir%/}
    [[ $dir != /* && ! $dir =~ (^|/)\.\.(/|$) && -d $root/$dir ]] || continue
    [[ ! -e $path/$dir && ! -L $path/$dir ]] || continue
    mkdir -p "$(dirname "$path/$dir")"
    ln -s "$root/$dir" "$path/$dir"
  done < <(setting symlinkDirectories "$root")
}

# Removes worktree $2 of main worktree $1 and deletes its branch.
delete() {
  local root=$1 path=$2 branch=worktree-${2##*/}
  cd "$root"
  # git-mito deletes the subvolume of a snapshot in one step.
  if ! { [[ -d $path ]] && has_mito_base && git mito remove --force "$path" >&2; }; then
    git worktree remove --force "$path" >&2 || [[ ! -e $path ]] || die "$path was not removed"
  fi
  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git branch -D "$branch" >&2
  fi
}

create() {
  local name cwd root path branch request='' head='' start sparse
  name=$(field name) || die "the hook input contains no name"
  if cwd=$(field cwd); then
    cd "$cwd"
  fi
  root=$(main_worktree) || die "$PWD is not in a git repository with a main worktree"
  name=${name//\//+}
  [[ $name != . && $name != .. ]] || die "$name is not a worktree name"
  path=$root/$worktrees/$name
  branch=worktree-$name
  # Claude Code passes the name pr-<number> for `claude --worktree "#<number>"`.
  if [[ $name =~ ^pr-([0-9]+)$ ]]; then
    request=${BASH_REMATCH[1]}
  elif [[ $(setting baseRef "$root" | tail -n 1) == head ]]; then
    head=1
  fi

  if [[ -d $path && $(git -C "$path" rev-parse --show-toplevel 2>/dev/null) == "$path" ]]; then
    # The worktree exists. It moves to origin's default branch when it has no
    # changes and no commits of its own.
    if [[ -z $request$head ]] && start=$(default_branch) && is_untouched "$path" "$branch" &&
      git merge-base --is-ancestor "$branch" "$start"; then
      git -C "$path" merge --quiet --ff-only "$start" >&2
    fi
  else
    if [[ -n $request ]]; then
      start=$(request_head "$request") || die "request $request was not fetched from origin"
    elif [[ -n $head ]] || ! start=$(default_branch); then
      start=HEAD
    fi
    sparse=$(setting sparsePaths "$root")
    mkdir -p "$root/$worktrees"
    if has_mito_base && git mito add -B "$branch" "$path" "$start" >&2; then
      [[ -z $sparse ]] || git -C "$path" sparse-checkout set --cone --stdin <<<"$sparse" >&2
    elif [[ -n $sparse ]]; then
      git worktree add --no-checkout -B "$branch" "$path" "$start" >&2
      git -C "$path" sparse-checkout set --cone --stdin <<<"$sparse" >&2
      git -C "$path" reset --quiet --hard
    else
      git worktree add -B "$branch" "$path" "$start" >&2
    fi
    copy_included "$root" "$path"
    link_directories "$root" "$path"
  fi
  printf '%s\n' "$path"
}

remove() {
  local path name root
  path=$(field worktree_path) || die "the hook input contains no worktree_path"
  name=${path##*/}
  root=${path%"/$worktrees/$name"}
  [[ -n $name && $root != "$path" ]] || die "$path is not in a $worktrees directory"
  delete "$root" "$path"
}

# Claude Code creates the worktree of subagent <id> under the name agent-<id>.
stop() {
  local id cwd root path branch
  id=$(field agent_id) || return 0
  cwd=$(field cwd) && cd "$cwd" 2>/dev/null || return 0
  root=$(main_worktree 2>/dev/null) || return 0
  path=$root/$worktrees/agent-$id
  branch=worktree-agent-$id
  [[ -d $path ]] && is_untouched "$path" "$branch" || return 0
  # The branch has commits of its own when no other ref contains its tip.
  [[ -z $(git rev-list -n 1 "$branch" --not --exclude="$branch" --branches --remotes --tags) ]] ||
    return 0
  delete "$root" "$path"
}

event=$(field hook_event_name) || die "the hook input contains no hook_event_name"
case $event in
  WorktreeCreate) create ;;
  WorktreeRemove) remove ;;
  SubagentStop) stop ;;
  *) die "$event is not an event of this hook" ;;
esac
