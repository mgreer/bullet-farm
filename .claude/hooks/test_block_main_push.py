"""Tests for block-main-push.py. Run: uv run python -m unittest discover -s .claude/hooks"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HOOK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "block-main-push.py")


def run(command: str, cwd: str) -> int:
    payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": cwd})
    return subprocess.run(
        [sys.executable, HOOK], input=payload, capture_output=True, text=True, check=False
    ).returncode


class Repo:
    """A throwaway git repo with a bare 'origin', on a chosen branch."""

    def __init__(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        root = self.tmp.name
        self.origin = os.path.join(root, "origin.git")
        self.path = os.path.join(root, "work")
        g = ["git", "-c", "init.defaultBranch=main"]
        subprocess.run([*g, "init", "-q", "--bare", self.origin], check=True)
        subprocess.run([*g, "init", "-q", self.path], check=True)
        self.git("remote", "add", "origin", self.origin)
        self.git("-c", "user.email=t@example.com", "-c", "user.name=t",
                 "commit", "-q", "--allow-empty", "-m", "init")
        self.git("push", "-q", "origin", "main")

    def git(self, *args: str) -> None:
        subprocess.run(["git", *args], cwd=self.path, check=True, capture_output=True)

    def close(self) -> None:
        self.tmp.cleanup()


class BlockMainPushTest(unittest.TestCase):
    def setUp(self) -> None:
        self.repo = Repo()
        self.addCleanup(self.repo.close)
        self.repo.git("checkout", "-q", "-b", "feature")

    def assertBlocked(self, command: str) -> None:
        self.assertEqual(run(command, self.repo.path), 2, f"should block: {command}")

    def assertAllowed(self, command: str) -> None:
        self.assertEqual(run(command, self.repo.path), 0, f"should allow: {command}")

    def test_push_to_main_forms(self) -> None:
        for cmd in [
            "git push origin main",
            "git push -u origin main",
            "git push origin HEAD:main",
            "git push origin feature:main",
            "git push origin feature:refs/heads/main",
            "git push origin +main",
            "git push origin :main",
            "git push --delete origin main",
            "git push https://github.com/example/acme.git main",
            "git push --all origin",
            "git push --mirror origin",
            "git -C . push origin main",
            "git -c push.default=current push origin main",
            "FOO=1 git push origin main",
            "cd web && git push origin main",
            "git status; git push origin main",
            "echo hi | git push origin main",
            "bash -c 'git push origin main'",
            "sh -c \"cd x && git push origin HEAD:main\"",
            "eval git push origin main",
            "env GIT_TRACE=1 git push origin main",
        ]:
            self.assertBlocked(cmd)

    def test_force_push_forms(self) -> None:
        for cmd in [
            "git push --force origin feature",
            "git push origin feature --force",
            "git push --force-with-lease origin feature",
            "git push --force-with-lease=feature:abc origin feature",
            "git push -f origin feature",
            "git push origin feature -f",
            "git push -uf origin feature",
            "git push origin +feature",
        ]:
            self.assertBlocked(cmd)

    def test_merge_forms(self) -> None:
        for cmd in [
            "gh pr merge 4",
            "gh pr merge --squash --auto 4",
            "gh -R example/acme pr merge 4",
            "gh api -X PUT repos/example/acme/pulls/4/merge",
            "gh api graphql -f query='mutation { mergePullRequest(input: {}) { clientMutationId } }'",
            "gh api graphql -f query='mutation { enablePullRequestAutoMerge(input: {}) { clientMutationId } }'",
        ]:
            self.assertBlocked(cmd)

    def test_bare_push_on_main_is_blocked(self) -> None:
        self.repo.git("checkout", "-q", "main")
        self.assertBlocked("git push")
        self.assertBlocked("git push origin")
        self.assertBlocked("git push origin HEAD")
        self.assertBlocked("git push origin @")

    def test_head_refspec_from_detached_head_is_blocked(self) -> None:
        self.repo.git("checkout", "-q", "--detach")
        self.assertBlocked("git push origin HEAD")
        self.assertBlocked("git push origin @")

    def test_bare_push_tracking_main_is_blocked(self) -> None:
        self.repo.git("branch", "-q", "--set-upstream-to=origin/main")
        self.assertBlocked("git push")
        self.assertBlocked("git push origin")
        self.assertBlocked("git push -u origin")

    def test_head_refspec_tracking_main_is_allowed(self) -> None:
        # `git checkout -b <branch> origin/main` makes origin/main the upstream, but
        # an explicit HEAD refspec pushes to the remote branch named like the current one.
        self.repo.git("branch", "-q", "--set-upstream-to=origin/main")
        for cmd in ["git push -u origin HEAD", "git push origin HEAD", "git push -q -u origin @"]:
            self.assertAllowed(cmd)
        self.assertBlocked("git push origin HEAD:main")

    def test_normal_work_is_allowed(self) -> None:
        for cmd in [
            "git push -u origin feature",
            "git push origin feature",
            "git push origin HEAD",
            "git push origin dev/acm-17-protect-the-main-branch",
            "git push origin feature 2>&1 | tail -3",
            "git status && git diff main...HEAD",
            "git log main --oneline",
            "git checkout main",
            "git merge main",
            "gh pr create --base main --title 'ACM-17 x' --body-file b.md",
            "gh pr view 4 --json mergeable",
            "gh pr list --state all",
            "gh api repos/example/acme/pulls/4",
            "gh api -X PATCH repos/example/acme/pulls/4 -F body=@b.md",
            "echo 'remember: never git push origin main'",
            "grep -rn 'push' .",
            "",
        ]:
            self.assertAllowed(cmd)

    # --- regression cases from the ACM-17 review ---------------------------------

    def test_review_bypasses_on_main(self) -> None:
        self.repo.git("checkout", "-q", "main")
        for cmd in [
            "git push origin 2>&1",
            "git push origin >/dev/null",
            "git push origin 2>/dev/null | tail -3",
            "BR=$(git branch --show-current); git push origin \"$BR\"",
            "git push origin \"$(git branch --show-current)\"",
            "git push origin `git branch --show-current`",
        ]:
            self.assertBlocked(cmd)

    def test_review_bypasses_anywhere(self) -> None:
        for cmd in [
            "( git push origin main )",
            "{ git push origin main; }",
            "if true; then git push origin main; fi",
            "for b in x; do git push origin main; done",
            "! git push origin main",
            "timeout 60 git push origin main",
            "nice -n 5 git push origin main",
            "caffeinate -i git push origin main",
            "git push \\\n  origin main",
            "git push origin \\\n main",
            "gh api -X PUT \\\n repos/o/r/pulls/5/merge -f merge_method=squash",
            "bash -lc 'git push origin main'",
            "zsh -lc \"git push origin main\"",
            "git push origin heads/main",
            "git push origin HEAD:heads/main",
            "git push origin :",
            "git push origin 'refs/heads/*'",
            "git push origin 'refs/heads/*:refs/heads/*'",
            "gh api repos/o/r/merges -f base=main -f head=feat",
            "gh api -X PATCH repos/o/r/git/refs/heads/main -f sha=abc -F force=true",
            "gh api graphql -f query='mutation { updateRef(input: {}) { clientMutationId } }'",
        ]:
            self.assertBlocked(cmd)

    def test_cd_into_checkout_on_main(self) -> None:
        other = Repo()
        self.addCleanup(other.close)  # `other` is on main
        self.assertBlocked(f"cd {other.path} && git push")
        self.assertBlocked(f"cd {other.path} && git push origin HEAD")
        self.assertBlocked(f"git -C {other.path} push")
        self.assertBlocked("cd $SOMEWHERE && git push")
        self.assertAllowed(f"cd {other.path} && git push origin feature-x")

    def test_review_false_positives_are_allowed(self) -> None:
        for cmd in [
            "git commit -m \"$(cat <<'EOF'\nACM-17 Block `git push origin main`\n\n- blocks `git push -f`\nEOF\n)\"",
            "gh pr create --title 'ACM-17 x' --body \"$(cat <<'EOF'\nBlocks `git push --force` and `gh pr merge`.\nEOF\n)\"",
            "cat > notes.md <<'EOF'\ngit push origin main\nEOF",
            "echo \"never run: git push --force; ok\"",
            "rg -n 'git push.*--force|-f' .claude",
            "gh api repos/o/r/pulls/5/merge",
            "gh api graphql -f query='{ viewer { pullRequests(states: MERGED, first: 5) { totalCount } } }'",
            "git push -o ci.skip origin feature",
        ]:
            self.assertAllowed(cmd)

    def test_bad_input_is_allowed(self) -> None:
        for payload in ["not json", json.dumps({"tool_input": "x"}), json.dumps([])]:
            rc = subprocess.run([sys.executable, HOOK], input=payload, capture_output=True,
                                text=True, check=False).returncode
            self.assertEqual(rc, 0)

    def test_bare_push_on_feature_with_own_upstream_is_allowed(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        self.assertAllowed("git push")
        self.assertAllowed("git push origin")

    # --- config that sends a bare push to main ----------------------------

    def test_bare_push_with_push_default_matching_is_blocked(self) -> None:
        self.repo.git("config", "push.default", "matching")
        for cmd in ["git push", "git push origin", "git push -u origin"]:
            self.assertBlocked(cmd)
        # an explicit refspec isn't affected by push.default
        self.assertAllowed("git push origin feature")
        self.assertAllowed("git push -u origin HEAD")

    def test_bare_push_with_matching_given_on_command_line_is_blocked(self) -> None:
        self.assertBlocked("git -c push.default=matching push")
        self.assertBlocked("git -c push.default=matching push origin")

    def test_bare_push_with_remote_push_to_main_is_blocked(self) -> None:
        self.repo.git("config", "remote.origin.push", "HEAD:refs/heads/main")
        self.assertBlocked("git push origin")
        self.assertBlocked("git push")
        self.assertAllowed("git push origin feature")

    def test_bare_push_with_remote_push_wildcard_or_matching_is_blocked(self) -> None:
        for spec in ["refs/heads/*:refs/heads/*", ":", "main"]:
            with self.subTest(spec=spec):
                self.repo.git("config", "--replace-all", "remote.origin.push", spec)
                self.assertBlocked("git push origin")

    def test_bare_push_with_remote_push_to_feature_is_allowed(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        self.repo.git("config", "remote.origin.push", "HEAD:refs/heads/feature")
        self.assertAllowed("git push")
        self.assertAllowed("git push origin")

    def test_remote_push_on_other_remote_does_not_block_origin(self) -> None:
        self.repo.git("remote", "add", "other", self.repo.origin)
        self.repo.git("config", "remote.other.push", "HEAD:refs/heads/main")
        self.repo.git("push", "-q", "-u", "origin", "feature")
        self.assertAllowed("git push origin")
        self.assertBlocked("git push other")
        self.repo.git("config", "remote.pushDefault", "other")
        self.assertBlocked("git push")

    # --- --repo makes every positional a refspec ---------------------------

    def test_push_with_repo_option_checks_all_positionals(self) -> None:
        for cmd in [
            "git push --repo=origin HEAD:main",
            "git push --repo origin HEAD:main",
            "git push --repo=origin main",
            "git push --rep=origin HEAD:main",
            "git push --rep origin HEAD:main",
            "git push --repo origin +feature",
        ]:
            with self.subTest(cmd=cmd):
                self.assertBlocked(cmd)

    def test_push_with_repo_option_to_feature_is_allowed(self) -> None:
        self.assertAllowed("git push --repo=origin HEAD:feature")
        self.assertAllowed("git push --rep origin feature")
        self.assertAllowed("git push --repo origin")

    def test_abbreviated_repo_option_still_checks_config_push(self) -> None:
        self.repo.git("config", "remote.origin.mirror", "true")
        self.assertBlocked("git push --rep=origin")
        self.assertBlocked("git push --rep origin")

    # --- remote.<name>.mirror and --mirror --------------------------------

    def test_bare_push_with_remote_mirror_is_blocked(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        for value in ["true", "yes", "1"]:
            with self.subTest(value=value):
                self.repo.git("config", "remote.origin.mirror", value)
                for cmd in ["git push origin", "git push", "git push -u origin"]:
                    self.assertBlocked(cmd)
        self.repo.git("config", "remote.origin.mirror", "false")
        self.assertAllowed("git push origin")

    def test_bare_push_with_remote_mirror_given_on_command_line_is_blocked(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        self.assertBlocked("git -c remote.origin.mirror=true push origin")
        self.assertBlocked("git -c remote.origin.mirror=true push")

    def test_remote_mirror_follows_resolved_push_remote(self) -> None:
        self.repo.git("remote", "add", "other", self.repo.origin)
        self.repo.git("config", "remote.other.mirror", "true")
        self.repo.git("push", "-q", "-u", "origin", "feature")
        self.assertAllowed("git push origin")
        self.assertAllowed("git push")
        self.assertBlocked("git push other")
        self.repo.git("config", "remote.pushDefault", "other")
        self.assertBlocked("git push")

    def test_mirror_flag_is_blocked(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        for cmd in [
            "git push --mirror",
            "git push --mirror origin",
            "git push origin --mirror",
            "git -C . push -q --mirror origin",
        ]:
            self.assertBlocked(cmd)

    # --- abbreviated long options and --repo ------------------------------

    def test_abbreviated_all_mirror_branches_are_blocked(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        for cmd in [
            "git push --mirr origin",
            "git push --al origin",
            "git push --bra origin",
            "git push --mi",
            "git push origin --branch",
        ]:
            self.assertBlocked(cmd)

    def test_repo_option_selects_remote_for_config_checks(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        self.repo.git("config", "remote.origin.mirror", "true")
        self.assertBlocked("git push --repo=origin")
        self.assertBlocked("git push --repo origin")
        self.repo.git("config", "remote.origin.mirror", "false")
        self.assertAllowed("git push --repo=origin")

    def test_abbreviated_value_options_skip_their_value(self) -> None:
        for opt in ["--push-opt", "--push-option", "--receive-p", "--exe"]:
            self.assertBlocked(f"git push {opt} x origin HEAD:main")
            self.assertAllowed(f"git push {opt} x origin feature")
        self.assertBlocked("git push --push-opt=x origin HEAD:main")

    def test_bare_push_with_default_config_on_feature_is_allowed(self) -> None:
        self.repo.git("push", "-q", "-u", "origin", "feature")
        for cmd in ["git push", "git push origin", "git push -u origin"]:
            self.assertAllowed(cmd)


WRAPPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "block-main-push.sh")


class WrapperFailsClosed(unittest.TestCase):
    """block-main-push.sh must refuse a push to main when uv is missing or cannot start the hook."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = os.path.join(self.tmp.name, "bin")
        os.mkdir(self.bin)
        # A PATH with only the tools the wrapper itself needs, and no uv.
        for tool in ["bash", "cat", "grep", "rm", "mktemp", "dirname", "env", "perl", "sleep"]:
            found = shutil.which(tool)
            if found:
                os.symlink(found, os.path.join(self.bin, tool))

    def run_wrapper(self, command: str, extra_path: str = "", **extra_env: str) -> subprocess.CompletedProcess:
        payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": self.tmp.name})
        env = {"PATH": self.bin + extra_path, "HOME": self.tmp.name, **extra_env}
        return subprocess.run([os.path.join(self.bin, "bash"), WRAPPER], input=payload, capture_output=True,
                              text=True, check=False, env=env)

    def fake_uv(self, body: str) -> None:
        path = os.path.join(self.bin, "uv")
        with open(path, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)

    def test_uv_missing_refuses_push_to_main(self) -> None:
        self.assertIsNone(shutil.which("uv", path=self.bin))
        for cmd in ["git push origin main", "git push origin HEAD:main", "git push --force origin x", "gh pr merge 5"]:
            r = self.run_wrapper(cmd)
            self.assertEqual(r.returncode, 2, cmd)
            self.assertIn("uv is not on PATH", r.stderr)

    def test_uv_missing_refuses_push_in_large_multiline_input(self) -> None:
        # Raw (not JSON-escaped) multi-line input with the match on the first line. A `printf | grep -q` pipe under
        # pipefail used to miss it when grep exited before printf finished writing (SIGPIPE).
        payload = "git push origin main\n" + ("filler line of text\n" * 25000)
        r = subprocess.run([os.path.join(self.bin, "bash"), WRAPPER], input=payload, capture_output=True,
                           text=True, check=False, env={"PATH": self.bin, "HOME": self.tmp.name})
        self.assertEqual(r.returncode, 2)
        self.assertIn("uv is not on PATH", r.stderr)

    def test_uv_missing_allows_other_commands(self) -> None:
        self.assertEqual(self.run_wrapper("ls -la").returncode, 0)

    def test_uv_failing_refuses_push_to_main(self) -> None:
        self.fake_uv("echo 'error: no interpreter found' >&2; exit 2")
        self.assertEqual(self.run_wrapper("git push origin main").returncode, 2)
        self.assertEqual(self.run_wrapper("ls").returncode, 0)

    def test_uv_exit_1_refuses_push_to_main(self) -> None:
        self.fake_uv("exit 1")
        self.assertEqual(self.run_wrapper("git push origin main").returncode, 2)

    @unittest.skipUnless(shutil.which("perl"), "perl not installed")
    def test_uv_hanging_is_cut_off_and_fails_closed(self) -> None:
        self.fake_uv("exec sleep 30")
        r = self.run_wrapper("git push origin main", BLOCK_MAIN_PUSH_UV_TIMEOUT="1")
        self.assertEqual(r.returncode, 2)
        self.assertIn("could not run the push guard", r.stderr)
        self.assertEqual(self.run_wrapper("ls", BLOCK_MAIN_PUSH_UV_TIMEOUT="1").returncode, 0)

    @unittest.skipUnless(shutil.which("perl") and shutil.which("pgrep"), "perl or pgrep not installed")
    def test_uv_hanging_with_a_child_closes_output_and_leaves_no_child(self) -> None:
        # The child is a sleep with a duration unique to this run (so parallel runs cannot match each other's);
        # it would hold the output open for that long if the cut-off missed it.
        marker = f"sleep {1000000 + int.from_bytes(os.urandom(3), 'big')}"
        self.fake_uv(f"{marker} &\nwait")
        start = time.monotonic()
        r = self.run_wrapper("git push origin main", BLOCK_MAIN_PUSH_UV_TIMEOUT="1")
        self.assertLess(time.monotonic() - start, 5)  # subprocess.run reads to EOF, so the output closed
        self.assertEqual(r.returncode, 2)
        self.assertIn("could not run the push guard", r.stderr)
        left = subprocess.run(["pgrep", "-f", marker], capture_output=True, text=True, check=False)
        self.assertEqual(left.stdout.strip(), "")
        start = time.monotonic()
        self.assertEqual(self.run_wrapper("ls", BLOCK_MAIN_PUSH_UV_TIMEOUT="1").returncode, 0)
        self.assertLess(time.monotonic() - start, 5)

    @unittest.skipUnless(shutil.which("uv"), "uv not installed")
    def test_real_uv_runs_the_hook(self) -> None:
        r = self.run_wrapper("git push origin main", ":" + os.environ["PATH"])
        self.assertEqual(r.returncode, 2)
        self.assertIn("Blocked by .claude/hooks/block-main-push.py", r.stderr)
        # the message cites the numbered rule in the engine's rules.md, not a file without numbered rules
        self.assertIn("rule 10 of the factory rules, factory/prompts/rules.md", r.stderr)
        self.assertNotIn("CLAUDE.md rule 10", r.stderr)
        self.assertEqual(self.run_wrapper("ls", ":" + os.environ["PATH"]).returncode, 0)


if __name__ == "__main__":
    unittest.main()
