#!/bin/bash
# Rescue a leftover worktree on an issue's branch.
#
#   scripts/rescue-worktree.sh <branch> <run-id>     (run inside the repo)
#
# Finds the worktree whose checked-out branch is <branch>. If it has
# uncommitted work, commits everything (untracked files included, ignored
# ones not) as "WIP: recovered from stopped run <run-id>". If <remote>/<branch>
# doesn't contain HEAD, pushes <branch> (never force, never main). On success removes the worktree and
# prunes. On push failure the worktree is left as it was.
#
# stdout (one line):  WIP pushed to <branch> (<n> files)
#                     unpushed commits pushed to <branch> (<n> commits)
#                     no uncommitted work
# exit 0 = ok, 1 = commit or push failed (stdout: message with path and error),
# 2 = bad usage or refused (e.g. main, or the main checkout),
# 3 = pushed, but the worktree could not be removed (it remains; WIP is on
#     the remote).
set -uo pipefail

BRANCH=${1:-}
RUN_ID=${2:-}
REMOTE=${RESCUE_REMOTE:-origin}

DEFAULT_BRANCH="${FACTORY_DEFAULT_BRANCH:-main}"   # project.default_branch; the gate passes it
if [ -z "$BRANCH" ] || [ -z "$RUN_ID" ]; then
  echo "usage: rescue-worktree.sh <branch> <run-id>" >&2
  exit 2
fi
case "$BRANCH" in
  main | master | "$DEFAULT_BRANCH" | "refs/heads/$DEFAULT_BRANCH" | */"$DEFAULT_BRANCH" | */main)
    echo "refusing to rescue branch '$BRANCH'" >&2
    exit 2
    ;;
esac

git worktree prune

# Walk the porcelain list; the first entry is the main checkout.
WT="" CUR="" FIRST=1 IS_MAIN=0
while IFS= read -r line; do
  case "$line" in
    "worktree "*)
      CUR=${line#worktree }
      if [ $FIRST -eq 1 ]; then MAIN_PATH=$CUR; fi
      FIRST=0
      ;;
    "branch refs/heads/$BRANCH")
      WT=$CUR
      [ "$WT" = "${MAIN_PATH:-}" ] && IS_MAIN=1
      ;;
  esac
done < <(git worktree list --porcelain)

if [ -z "$WT" ]; then
  git worktree prune
  echo "no uncommitted work"
  exit 0
fi
if [ $IS_MAIN -eq 1 ]; then
  echo "refusing: $BRANCH is checked out in the main checkout ($WT)" >&2
  exit 2
fi

# A worktree locked by an agent run: the reason reads "claude agent <name> (pid <n> start <date>)". When that process is
# gone, or the pid now belongs to a process that started later (a reused pid), the lock is stale and is released just
# before the removal below. A lock held by a live process, or one of any other form, is never released.
to_epoch() {  # to_epoch <date text>: epoch seconds, or nothing when the text is in no known format
  local d="$1" f e
  for f in '%Y-%m-%dT%H:%M:%S%z' '%Y-%m-%dT%H:%M:%SZ' '%Y-%m-%d %H:%M:%S' '%a %b %e %T %Y' '%a %b %d %T %Y'; do
    e=$(date -j -f "$f" "$d" +%s 2>/dev/null) && { printf '%s' "$e"; return; }
  done
}
lock_is_stale() {  # lock_is_stale <reason>
  local reason="$1" pid start rec live now_start
  case "$reason" in
    "claude agent "*" (pid "[0-9]*" start "*")") ;;
    *) return 1 ;;
  esac
  pid=${reason##*(pid }; pid=${pid%% *}
  start=${reason##* start }; start=${start%)}
  kill -0 "$pid" 2>/dev/null || return 0                 # no such process: stale
  live=$(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//;s/  */ /g')
  [ -n "$live" ] || return 0
  rec=$(to_epoch "$start"); now_start=$(to_epoch "$live")
  [ -n "$rec" ] && [ -n "$now_start" ] || return 1       # cannot compare: treat the process as the lock's owner
  [ "$now_start" -gt $((rec + 60)) ]                     # started after the lock was taken: the pid was reused
}
LOCK_REASON=$(git worktree list --porcelain | awk -v p="$WT" '
  $0 == "worktree " p { inwt = 1; next }
  /^worktree / { inwt = 0 }
  inwt && /^locked/ { sub(/^locked ?/, ""); print; exit }')

COUNT=$(git -C "$WT" status --porcelain --untracked-files=all | wc -l | tr -d ' ')
COMMITTED=0
if [ "$COUNT" -gt 0 ]; then
  git -C "$WT" add -A \
    && git -C "$WT" commit -q --no-verify -m "WIP: recovered from stopped run $RUN_ID" \
    || { echo "could not commit WIP in $WT"; exit 1; }
  COMMITTED=1
fi

git -C "$WT" fetch -q "$REMOTE" 2>/dev/null
# Unpushed unless $REMOTE/$BRANCH already contains HEAD. With no remote branch
# yet, only commits beyond $REMOTE/$DEFAULT_BRANCH count (a fresh branch has nothing to push).
if git -C "$WT" rev-parse -q --verify "refs/remotes/$REMOTE/$BRANCH" >/dev/null 2>&1; then
  NCOMMITS=$(git -C "$WT" rev-list --count "refs/remotes/$REMOTE/$BRANCH..HEAD")
else
  NCOMMITS=$(git -C "$WT" rev-list --count HEAD --not "refs/remotes/$REMOTE/$DEFAULT_BRANCH")
fi
NEED_PUSH=0
[ "$NCOMMITS" -gt 0 ] && NEED_PUSH=1

if [ $NEED_PUSH -eq 1 ]; then
  if ERR=$(git -C "$WT" push "$REMOTE" "HEAD:refs/heads/$BRANCH" 2>&1); then
    :
  else
    # Undo our commit so the worktree is as we found it.
    [ $COMMITTED -eq 1 ] && git -C "$WT" reset -q HEAD~1
    echo "push of $BRANCH failed; worktree left at $WT: $(echo "$ERR" | tr '\n' ' ')"
    exit 1
  fi
fi

if [ -n "$LOCK_REASON" ] && lock_is_stale "$LOCK_REASON"; then git worktree unlock "$WT" 2>/dev/null; fi
if ! RERR=$(git worktree remove "$WT" 2>&1); then
  echo "pushed to $BRANCH, but could not remove worktree at $WT: $(echo "$RERR" | tr '\n' ' ')"
  exit 3
fi
git worktree prune

if [ $NEED_PUSH -eq 1 ]; then
  if [ $COMMITTED -eq 1 ]; then
    echo "WIP pushed to $BRANCH ($COUNT files)"
  else
    echo "unpushed commits pushed to $BRANCH ($NCOMMITS commits)"
  fi
else
  echo "no uncommitted work"
fi
