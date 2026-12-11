#!/bin/bash
# Tests for rescue-worktree.sh, using throwaway repos and remotes.
#
#   scripts/test-rescue-worktree.sh
set -uo pipefail

RESCUE="$(cd "$(dirname "$0")" && pwd)/rescue-worktree.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/rescue-worktree-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FAILS=0
BR=dev/acm-1-thing

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

check() {
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; FAILS=$((FAILS + 1)); fi
}
contains() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

# setup <name>: bare origin with main, a clone ($REPO), and a worktree ($WT) on $BR.
setup() {
  local d="$TMP/$1"
  mkdir -p "$d"
  git init -q --bare -b main "$d/origin.git"
  git clone -q "$d/origin.git" "$d/repo" 2>/dev/null
  echo one > "$d/repo/a.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -qm one && git -C "$d/repo" push -q origin HEAD:main
  git -C "$d/repo" worktree add -q --no-track -b "$BR" "$d/wt" origin/main 2>/dev/null
  REPO="$d/repo"; WT="$d/wt"; ORIGIN="$d/origin.git"
}
run() { OUT=$(cd "$REPO" && "$RESCUE" "$@" 2>&1); RC=$?; }
remote_has() { git -C "$ORIGIN" rev-parse -q --verify "refs/heads/$1" >/dev/null; }

# dirty: modified, staged and untracked files, plus an ignored file
setup dirty
echo ignored.log > "$WT/.gitignore"; git -C "$WT" add .gitignore
echo two > "$WT/a.txt"; echo new > "$WT/b.txt"; echo junk > "$WT/ignored.log"
run "$BR" w-test-1
check "dirty: exit 0" test $RC -eq 0
check "dirty: says WIP pushed with count (3 files)" contains "$OUT" "WIP pushed to $BR (3 files)"
check "dirty: branch on remote" remote_has "$BR"
check "dirty: WIP commit message" contains "$(git -C "$ORIGIN" log -1 --format=%s "$BR")" "WIP: recovered from stopped run w-test-1"
check "dirty: untracked file committed" git -C "$ORIGIN" cat-file -e "$BR:b.txt"
check "dirty: ignored file not committed" bash -c "! git -C '$ORIGIN' cat-file -e '$BR:ignored.log'"
check "dirty: worktree removed" test ! -d "$WT"
check "dirty: main untouched" test "$(git -C "$ORIGIN" rev-parse main)" = "$(git -C "$REPO" rev-parse origin/main)"

# clean: nothing to rescue
setup clean
run "$BR" w-test-2
check "clean: exit 0" test $RC -eq 0
check "clean: says no uncommitted work" contains "$OUT" "no uncommitted work"
check "clean: worktree removed" test ! -d "$WT"
check "clean: nothing pushed" bash -c "! git -C '$ORIGIN' rev-parse -q --verify 'refs/heads/$BR' >/dev/null"

# clean with an unpushed commit: must not be lost
setup unpushed
echo c > "$WT/c.txt"; git -C "$WT" add -A; git -C "$WT" commit -qm "real work"
run "$BR" w-test-3
check "unpushed: says commits pushed with count" contains "$OUT" "unpushed commits pushed to $BR (1 commits)"
check "unpushed: not reported as WIP" bash -c "! echo '$OUT' | grep -q 'WIP pushed'"
check "unpushed: commit pushed" contains "$(git -C "$ORIGIN" log -1 --format=%s "$BR" 2>&1)" "real work"
check "unpushed: worktree removed" test ! -d "$WT"

# another remote branch contains HEAD, but not origin/$BR: still pushed
setup otherbranch
echo d > "$WT/d.txt"; git -C "$WT" add -A; git -C "$WT" commit -qm "other work"
git -C "$WT" push -q origin HEAD:refs/heads/some-other-branch
run "$BR" w-test-8
check "otherbranch: pushed to own branch" contains "$(git -C "$ORIGIN" log -1 --format=%s "$BR" 2>&1)" "other work"

# push ok but worktree can't be removed (locked): exit 3, WIP on remote
setup locked
echo two > "$WT/a.txt"
git -C "$REPO" worktree lock "$WT"
run "$BR" w-test-9
check "locked: exit 3" test $RC -eq 3
check "locked: reports path" contains "$OUT" "$(cd "$WT" && pwd -P)"
check "locked: WIP on remote" remote_has "$BR"
check "locked: worktree remains" test -d "$WT"

# locked by an agent run whose process is gone: rescued and removed
setup deadlock
echo two > "$WT/a.txt"
git -C "$REPO" worktree lock --reason "claude agent agent-x (pid 999999 start 2020-01-01 00:00:00)" "$WT"
run "$BR" w-test-10
check "deadlock: exit 0" test $RC -eq 0
check "deadlock: WIP on remote" remote_has "$BR"
check "deadlock: worktree removed" test ! -d "$WT"

# locked by a live process (a sleep started now): kept, whatever else is true
sleep 120 & LIVE=$!
LIVE_START=$(ps -o lstart= -p "$LIVE" | sed 's/^ *//;s/  */ /g')
setup livelock
echo two > "$WT/a.txt"
git -C "$REPO" worktree lock --reason "claude agent agent-y (pid $LIVE start $LIVE_START)" "$WT"
run "$BR" w-test-11
check "livelock: exit 3, WIP pushed" test $RC -eq 3
check "livelock: worktree kept and still locked" bash -c "test -d '$WT' && git -C '$REPO' worktree list --porcelain | grep -q '^locked'"

# the pid is alive but started long after the lock was taken (reused pid): stale
setup reusedpid
echo two > "$WT/a.txt"
git -C "$REPO" worktree lock --reason "claude agent agent-z (pid $LIVE start 2020-01-01 00:00:00)" "$WT"
run "$BR" w-test-12
check "reusedpid: exit 0 and worktree removed" bash -c "test $RC -eq 0 && test ! -d '$WT'"

# a live pid with a start date in no known format: kept
setup oddlock
echo two > "$WT/a.txt"
git -C "$REPO" worktree lock --reason "claude agent agent-w (pid $LIVE start sometime)" "$WT"
run "$BR" w-test-13
check "oddlock: unreadable start date, live pid: kept" bash -c "test $RC -eq 3 && test -d '$WT'"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null

# none: no worktree on the branch
setup none
git -C "$REPO" worktree remove "$WT"
run "$BR" w-test-4
check "none: exit 0" test $RC -eq 0
check "none: says no uncommitted work" contains "$OUT" "no uncommitted work"

# prune: worktree directory deleted by hand
setup pruned
rm -rf "$WT"
run "$BR" w-test-5
check "pruned: exit 0" test $RC -eq 0
check "pruned: stale entry gone" bash -c "! git -C '$REPO' worktree list | grep -q wt"

# push failed: remote rejects; worktree stays, dirty state restored
setup pushfail
echo two > "$WT/a.txt"; echo new > "$WT/b.txt"
printf '#!/bin/sh\necho "rejected by test" >&2\nexit 1\n' > "$ORIGIN/hooks/pre-receive"
chmod +x "$ORIGIN/hooks/pre-receive"
BEFORE=$(git -C "$WT" rev-parse HEAD)
run "$BR" w-test-6
check "pushfail: exit 1" test $RC -eq 1
check "pushfail: reports path" contains "$OUT" "$(cd "$WT" && pwd -P)"
check "pushfail: reports error" contains "$OUT" "rejected by test"
check "pushfail: worktree kept" test -d "$WT"
check "pushfail: HEAD restored" test "$(git -C "$WT" rev-parse HEAD)" = "$BEFORE"
check "pushfail: changes still there" test "$(git -C "$WT" status --porcelain | wc -l | tr -d ' ')" = 2
check "pushfail: nothing on remote" bash -c "! git -C '$ORIGIN' rev-parse -q --verify 'refs/heads/$BR' >/dev/null"

# refuses main
setup main
run main w-test-7
check "main: refused" test $RC -eq 2

if [ $FAILS -eq 0 ]; then echo "all passed"; else echo "$FAILS failed"; exit 1; fi
