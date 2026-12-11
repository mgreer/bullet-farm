"""Tests for the no-factory.yaml branch of stop-run-tests.sh. Run: uv run python -m unittest discover -s .claude/hooks"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest

HOOK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "stop-run-tests.sh")


def git(cwd: str, *args: str) -> None:
    subprocess.run(
        ["git", "-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "init.defaultBranch=main", *args],
        cwd=cwd, check=True, capture_output=True,
    )


class StopHookNoConfigTest(unittest.TestCase):
    """A repo shaped like this one (scripts/check.sh, check-hygiene.sh, .claude/hooks) but with a stub check.sh."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = os.path.realpath(tmp.name)
        self.repo = os.path.join(self.root, "repo")
        os.makedirs(os.path.join(self.repo, "scripts"))
        os.makedirs(os.path.join(self.repo, ".claude", "hooks"))
        open(os.path.join(self.repo, "scripts", "check-hygiene.sh"), "w").close()
        self.counter = os.path.join(self.root, "calls")
        self.set_check(0)
        git(self.repo, "init", "-q")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "init")
        git(self.repo, "update-ref", "refs/remotes/origin/main", "HEAD")

    def set_check(self, rc: int) -> None:
        path = os.path.join(self.repo, "scripts", "check.sh")
        with open(path, "w") as f:
            f.write(f'#!/bin/bash\necho "$@" >> "{self.counter}"\necho check-output\nexit {rc}\n')
        os.chmod(path, 0o755)

    def calls(self) -> list[str]:
        if not os.path.exists(self.counter):
            return []
        with open(self.counter) as f:
            return f.read().splitlines()

    def run_hook(self, cwd: str | None = None, **extra: object) -> subprocess.CompletedProcess[str]:
        payload = json.dumps({"cwd": cwd or self.repo, **extra})
        return subprocess.run(["bash", HOOK], input=payload, capture_output=True, text=True, check=False)

    def edit(self, text: str = "x") -> None:
        with open(os.path.join(self.repo, "new.txt"), "w") as f:
            f.write(text)

    def test_nothing_changed_runs_nothing(self) -> None:
        self.assertEqual(self.run_hook().returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_changed_files_run_quick_check_once_per_state(self) -> None:
        self.edit()
        self.assertEqual(self.run_hook().returncode, 0)
        self.assertEqual(self.calls(), ["--quick"])
        self.assertEqual(self.run_hook().returncode, 0)
        self.assertEqual(self.calls(), ["--quick"])
        self.edit("y")
        self.assertEqual(self.run_hook().returncode, 0)
        self.assertEqual(len(self.calls()), 2)

    def test_failing_check_blocks_with_output(self) -> None:
        self.edit()
        self.set_check(1)
        r = self.run_hook()
        self.assertEqual(r.returncode, 2)
        self.assertIn("check-output", r.stderr)

    def test_already_blocked_once_lets_the_session_stop(self) -> None:
        self.edit()
        self.set_check(1)
        self.assertEqual(self.run_hook(stop_hook_active=True).returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_linked_worktree_is_skipped(self) -> None:
        wt = os.path.join(self.root, "wt")
        git(self.repo, "worktree", "add", "-q", "-b", "feature", wt)
        with open(os.path.join(wt, "new.txt"), "w") as f:
            f.write("x")
        self.set_check(1)
        self.assertEqual(self.run_hook(cwd=wt).returncode, 0)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
